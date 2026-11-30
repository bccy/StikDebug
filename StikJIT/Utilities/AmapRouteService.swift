//
//  AmapRouteService.swift
//  StikJIT
//
//  高德开放平台驾车路径规划(Web 服务,免费个人开发者配额)。
//  坐标系:GCJ-02,与地图坐标系一致,免转换。
//  返回逐段距离/耗时,可直接得到逐段真实行驶速度用于播放。
//

import Foundation
import CoreLocation
import CryptoKit
import MapKit

enum RouteTravelMode: String, CaseIterable, Identifiable {
    case walking
    case cycling
    case driving

    var id: String { rawValue }

    var title: String {
        switch self {
        case .walking: return "步行"
        case .cycling: return "骑行"
        case .driving: return "驾车"
        }
    }

    var icon: String {
        switch self {
        case .walking: return "figure.walk"
        case .cycling: return "bicycle"
        case .driving: return "car.fill"
        }
    }

    var descriptionText: String {
        switch self {
        case .walking: return "从当前位置规划步行路线，或自行绘制路径。"
        case .cycling: return "从当前位置规划骑行路线，或自行绘制路径。"
        case .driving: return "按真实道路限速规划驾车路线，或自行绘制路径。"
        }
    }

    /// 默认模拟速度（m/s）
    var defaultSpeedMetersPerSecond: CLLocationSpeed {
        switch self {
        case .walking: return 1.4      // ~5.0 km/h
        case .cycling: return 4.5      // ~16.2 km/h
        case .driving: return 13.4     // ~48.2 km/h
        }
    }

    var mkTransportType: MKDirectionsTransportType {
        switch self {
        case .walking, .cycling: return .walking
        case .driving: return .automobile
        }
    }
}

enum AmapRouteService {
    // 高德 Web 服务 Key 与数字签名私钥(用户自备,可在高德开放平台申请)
    private static let apiKey = "813fae382adc447ef9ee9f08d95950f4"
    private static let signingSecret = "8f5e6985e4e5998adeab39d42fe19af8"

    private static let drivingEndpoint = "https://restapi.amap.com/v3/direction/driving"
    private static let walkingEndpoint = "https://restapi.amap.com/v3/direction/walking"
    private static let cyclingEndpoint = "https://restapi.amap.com/v4/direction/bicycling"
    private static let regeoEndpoint = "https://restapi.amap.com/v3/geocode/regeo"

    struct PlaceInfo {
        let title: String
        let subtitle: String
    }

    /// 高德原生 GCJ-02 逆地理编码，与国内 Apple 地图底图坐标系 1:1 匹配（无 500 米偏移）
    static func reverseGeocode(coordinate: CLLocationCoordinate2D) async -> PlaceInfo? {
        var components = URLComponents(string: regeoEndpoint)!
        components.queryItems = signedQueryItems(from: [
            "location": formatCoordinate(coordinate),
            "extensions": "all",
            "radius": "200"
        ])
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(AmapRegeoResponse.self, from: data),
              decoded.status == "1",
              let regeo = decoded.regeocode else {
            return nil
        }

        let ac = regeo.addressComponent
        let province = ac?.province?.value
        let city = ac?.city?.value
        let district = ac?.district?.value
        let township = ac?.township?.value
        let street = ac?.streetNumber?.street?.value
        let number = ac?.streetNumber?.number?.value
        let streetFull = [street, number].compactMap { $0 }.joined()

        // 优先取 120 米内最近的真实 POI 名称，其次街道门牌 / 乡镇 / 格式化地址
        let nearestPOI = (regeo.pois ?? [])
            .compactMap { poi -> (name: String, distance: Double)? in
                guard let name = poi.name?.value, !name.isEmpty else { return nil }
                let dist = Double(poi.distance?.value ?? "") ?? Double.greatestFiniteMagnitude
                return (name, dist)
            }
            .sorted { $0.distance < $1.distance }
            .first

        let primaryTitle: String
        if let nearestPOI, nearestPOI.distance <= 120 {
            primaryTitle = nearestPOI.name
        } else if !streetFull.isEmpty {
            primaryTitle = streetFull
        } else if let nearestPOI {
            primaryTitle = nearestPOI.name
        } else if let township, !township.isEmpty {
            primaryTitle = township
        } else if let formatted = regeo.formattedAddress?.value, !formatted.isEmpty {
            primaryTitle = formatted
        } else {
            return nil
        }

        var subtitleParts: [String] = []
        let regionLead = (city?.isEmpty == false) ? city : province
        if let regionLead, !regionLead.isEmpty, regionLead != primaryTitle {
            subtitleParts.append(regionLead)
        }
        if let district, !district.isEmpty, district != primaryTitle, !subtitleParts.contains(district) {
            subtitleParts.append(district)
        }
        if !streetFull.isEmpty, streetFull != primaryTitle, !subtitleParts.contains(streetFull) {
            subtitleParts.append(streetFull)
        } else if let township, !township.isEmpty, township != primaryTitle, !subtitleParts.contains(township) {
            subtitleParts.append(township)
        }

        return PlaceInfo(
            title: primaryTitle,
            subtitle: subtitleParts.joined(separator: " ")
        )
    }

    private static func formatCoordinate(_ coordinate: CLLocationCoordinate2D) -> String {
        String(format: "%.6f,%.6f", coordinate.longitude, coordinate.latitude)
    }

    /// 按高德 Web 服务数字签名规范：参数按 key 升序拼接 + 私钥后取小写 MD5
    private static func signedQueryItems(from params: [String: String]) -> [URLQueryItem] {
        var allParams = params
        allParams["key"] = apiKey
        let sortedKeys = allParams.keys.sorted()
        let rawPayload = sortedKeys
            .map { "\($0)=\(allParams[$0] ?? "")" }
            .joined(separator: "&") + signingSecret
        let digest = Insecure.MD5.hash(data: Data(rawPayload.utf8))
        let signature = digest.map { String(format: "%02x", $0) }.joined()

        var items = sortedKeys.map { URLQueryItem(name: $0, value: allParams[$0]) }
        items.append(URLQueryItem(name: "sig", value: signature))
        return items
    }

    struct Step {
        let distance: CLLocationDistance
        let duration: TimeInterval

        var speed: CLLocationSpeed {
            distance / max(duration, 1)
        }
    }

    struct Route {
        let coordinates: [CLLocationCoordinate2D]
        let steps: [Step]
        let totalDistance: CLLocationDistance
        let totalDuration: TimeInterval
    }

    static func fetchRoute(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D,
        mode: RouteTravelMode
    ) async throws -> Route {
        switch mode {
        case .driving:
            return try await fetchV3Route(from: start, to: end, endpoint: drivingEndpoint, includeStrategy: true)
        case .walking:
            return try await fetchV3Route(from: start, to: end, endpoint: walkingEndpoint, includeStrategy: false)
        case .cycling:
            return try await fetchCyclingRoute(from: start, to: end)
        }
    }

    static func fetchDrivingRoute(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D
    ) async throws -> Route {
        try await fetchRoute(from: start, to: end, mode: .driving)
    }

    private static func fetchV3Route(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D,
        endpoint: String,
        includeStrategy: Bool
    ) async throws -> Route {
        var components = URLComponents(string: endpoint)!
        var params: [String: String] = [
            "origin": formatCoordinate(start),
            "destination": formatCoordinate(end)
        ]
        if includeStrategy {
            params["extensions"] = "all"
            params["strategy"] = "0"
        }
        components.queryItems = signedQueryItems(from: params)
        guard let url = components.url else {
            throw NSError(domain: "AmapRoute", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法构造高德请求。"])
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 4
        let (data, response) = try await URLSession.shared.data(for: request)

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "AmapRoute", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "高德接口 HTTP \(http.statusCode)。"])
        }

        let decoded = try JSONDecoder().decode(AmapResponse.self, from: data)
        guard decoded.status == "1", let path = decoded.route?.paths?.first else {
            throw NSError(domain: "AmapRoute", code: -2, userInfo: [NSLocalizedDescriptionKey: "高德未返回路线：\(decoded.info ?? "未知错误")"])
        }

        return try buildRoute(from: (path.steps ?? []).map {
            (
                distance: Double($0.distance ?? "0") ?? 0,
                duration: Double($0.duration ?? "0") ?? 0,
                polyline: $0.polyline
            )
        })
    }

    private static func fetchCyclingRoute(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D
    ) async throws -> Route {
        var components = URLComponents(string: cyclingEndpoint)!
        components.queryItems = signedQueryItems(from: [
            "origin": formatCoordinate(start),
            "destination": formatCoordinate(end)
        ])
        guard let url = components.url else {
            throw NSError(domain: "AmapRoute", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法构造高德骑行请求。"])
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 4
        let (data, response) = try await URLSession.shared.data(for: request)

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "AmapRoute", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "高德骑行接口 HTTP \(http.statusCode)。"])
        }

        let decoded = try JSONDecoder().decode(AmapCyclingResponse.self, from: data)
        guard decoded.errcode == 0, let path = decoded.data?.paths?.first else {
            throw NSError(domain: "AmapRoute", code: -2, userInfo: [NSLocalizedDescriptionKey: "高德未返回骑行路线：\(decoded.errmsg ?? "未知错误")"])
        }

        return try buildRoute(from: (path.steps ?? []).map {
            (
                distance: $0.distance ?? 0,
                duration: $0.duration ?? 0,
                polyline: $0.polyline
            )
        })
    }

    private static func buildRoute(
        from rawSteps: [(distance: Double, duration: Double, polyline: String?)]
    ) throws -> Route {
        var coordinates: [CLLocationCoordinate2D] = []
        var steps: [Step] = []
        var totalDistance: CLLocationDistance = 0
        var totalDuration: TimeInterval = 0

        for step in rawSteps {
            let stepCoords = parsePolyline(step.polyline)
            if stepCoords.isEmpty { continue }

            if coordinates.isEmpty {
                coordinates = stepCoords
            } else if let last = coordinates.last, let first = stepCoords.first,
                      abs(last.latitude - first.latitude) < 1e-6,
                      abs(last.longitude - first.longitude) < 1e-6 {
                // 相邻 step 首尾相连,去掉重复点
                coordinates.append(contentsOf: stepCoords.dropFirst())
            } else {
                coordinates.append(contentsOf: stepCoords)
            }

            totalDistance += step.distance
            totalDuration += step.duration
            steps.append(Step(distance: step.distance, duration: step.duration))
        }

        guard !coordinates.isEmpty else {
            throw NSError(domain: "AmapRoute", code: -3, userInfo: [NSLocalizedDescriptionKey: "路线坐标为空。"])
        }
        return Route(
            coordinates: coordinates,
            steps: steps,
            totalDistance: totalDistance,
            totalDuration: totalDuration
        )
    }

    /// 把采样点序列映射到高德各 step 的真实行驶速度
    static func segmentSpeeds(
        for sampled: [CLLocationCoordinate2D],
        rawPath: [CLLocationCoordinate2D],
        steps: [Step]
    ) -> [CLLocationSpeed] {
        guard sampled.count > 1, !rawPath.isEmpty, !steps.isEmpty else { return [] }

        // 原始路径各点的累计里程
        var cumDist: [CLLocationDistance] = [0]
        for i in 1..<rawPath.count {
            let d = CLLocation(latitude: rawPath[i - 1].latitude, longitude: rawPath[i - 1].longitude)
                .distance(from: CLLocation(latitude: rawPath[i].latitude, longitude: rawPath[i].longitude))
            cumDist.append(cumDist[i - 1] + d)
        }

        // 各 step 的累计里程边界
        var stepBounds: [CLLocationDistance] = []
        var accumulated: CLLocationDistance = 0
        for step in steps {
            accumulated += step.distance
            stepBounds.append(accumulated)
        }

        // 采样段中点 → 原始路径最近点 → 里程 → 所在 step 的速度
        var speeds: [CLLocationSpeed] = []
        for (a, b) in zip(sampled, sampled.dropFirst()) {
            let mid = CLLocationCoordinate2D(
                latitude: (a.latitude + b.latitude) / 2,
                longitude: (a.longitude + b.longitude) / 2
            )
            let idx = nearestIndex(to: mid, in: rawPath)
            let distanceAlong = cumDist[min(idx, cumDist.count - 1)]
            speeds.append(speedFor(distanceAlong: distanceAlong, steps: steps, stepBounds: stepBounds))
        }
        return speeds
    }

    private static func speedFor(
        distanceAlong: CLLocationDistance,
        steps: [Step],
        stepBounds: [CLLocationDistance]
    ) -> CLLocationSpeed {
        for (i, bound) in stepBounds.enumerated() where distanceAlong <= bound {
            return steps[i].speed
        }
        return steps.last?.speed ?? 13.4
    }

    private static func nearestIndex(
        to coordinate: CLLocationCoordinate2D,
        in points: [CLLocationCoordinate2D]
    ) -> Int {
        var best = 0
        var bestDistance = Double.greatestFiniteMagnitude
        for (i, point) in points.enumerated() {
            let dLat = point.latitude - coordinate.latitude
            let dLng = point.longitude - coordinate.longitude
            let d = dLat * dLat + dLng * dLng
            if d < bestDistance {
                bestDistance = d
                best = i
            }
        }
        return best
    }

    private static func parsePolyline(_ polyline: String?) -> [CLLocationCoordinate2D] {
        guard let polyline else { return [] }
        return polyline.split(separator: ";").compactMap { token in
            let parts = token.split(separator: ",")
            guard parts.count >= 2,
                  let lng = Double(parts[0]),
                  let lat = Double(parts[1]) else { return nil }
            return CLLocationCoordinate2D(latitude: lat, longitude: lng)
        }
    }
}

// MARK: - 高德响应模型

private struct AmapResponse: Decodable {
    let status: String
    let info: String?
    let route: Route?

    struct Route: Decodable {
        let paths: [Path]?
    }

    struct Path: Decodable {
        let steps: [Step]?
    }

    struct Step: Decodable {
        let distance: String?
        let duration: String?
        let polyline: String?
    }
}

private struct AmapCyclingResponse: Decodable {
    let errcode: Int?
    let errmsg: String?
    let data: CyclingData?

    struct CyclingData: Decodable {
        let paths: [CyclingPath]?
    }

    struct CyclingPath: Decodable {
        let steps: [CyclingStep]?
    }

    struct CyclingStep: Decodable {
        let distance: Double?
        let duration: Double?
        let polyline: String?
    }
}

/// 高德接口中直辖市 `city` 或空字段常返回空数组 `[]` 而非字符串，兼容解码
private struct AmapFlexString: Decodable {
    let value: String?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            self.value = trimmed.isEmpty ? nil : trimmed
        } else {
            self.value = nil
        }
    }
}

private struct AmapRegeoResponse: Decodable {
    let status: String
    let regeocode: Regeocode?

    struct Regeocode: Decodable {
        let formattedAddress: AmapFlexString?
        let addressComponent: AddressComponent?
        let pois: [POI]?

        enum CodingKeys: String, CodingKey {
            case formattedAddress = "formatted_address"
            case addressComponent
            case pois
        }
    }

    struct AddressComponent: Decodable {
        let province: AmapFlexString?
        let city: AmapFlexString?
        let district: AmapFlexString?
        let township: AmapFlexString?
        let streetNumber: StreetNumber?
    }

    struct StreetNumber: Decodable {
        let street: AmapFlexString?
        let number: AmapFlexString?
    }

    struct POI: Decodable {
        let name: AmapFlexString?
        let distance: AmapFlexString?
    }
}
