//
//  MapSelectionView.swift
//  StikJIT
//
//  Created by Stephen on 11/3/25.
//

import Combine
import SwiftUI
import MapKit
import Network
import UIKit
import CoreLocation

private struct CoordinateSnapshot: Equatable {
    let latitude: Double
    let longitude: Double

    init(_ coordinate: CLLocationCoordinate2D) {
        latitude = coordinate.latitude
        longitude = coordinate.longitude
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

private struct RouteSearchSelection {
    let title: String
    let coordinate: CLLocationCoordinate2D
    var address: String? = nil
}

private enum RouteSearchField {
    case start
    case end
}

private struct RouteSimulationPlan {
    let displayCoordinates: [CLLocationCoordinate2D]
    let distance: CLLocationDistance
    let expectedTravelTime: TimeInterval
}

private enum RouteSimulationDefaults {
    static let pathSamplingDistance: CLLocationDistance = 10
    static let playbackTickInterval: TimeInterval = 0.5
    static let minimumSpeedMetersPerSecond: CLLocationSpeed = 1.0
}

private struct NavigationSearchPin {
    let title: String
    let coordinate: CLLocationCoordinate2D
}

/// 导航栏原生 UITextField 搜索框：
/// 1. 使用 UIKit 原生 `clearButtonMode = .whileEditing` 与稳定宽度，输入首个字符时不增删 SwiftUI 视图、不重排 ToolbarItem；
/// 2. 在中文输入法组字期间（`markedTextRange != nil`）不回写 `text`，彻底避免首个按键被自动确认。
private struct SearchToolbarTextField: UIViewRepresentable {
    let placeholder: String
    @Binding var text: String
    @Binding var isFocused: Bool
    let onSubmit: () -> Void
    let onClear: () -> Void

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: SearchToolbarTextField
        var isUpdatingFromUIKit = false
        var lastSyncedFocused = false

        init(parent: SearchToolbarTextField) {
            self.parent = parent
        }

        @objc func textDidChange(_ textField: UITextField) {
            let current = textField.text ?? ""
            guard parent.text != current else { return }
            isUpdatingFromUIKit = true
            parent.text = current
            isUpdatingFromUIKit = false
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            lastSyncedFocused = true
            if !parent.isFocused {
                DispatchQueue.main.async {
                    self.parent.isFocused = true
                }
            }
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            lastSyncedFocused = false
            if parent.isFocused {
                DispatchQueue.main.async {
                    self.parent.isFocused = false
                }
            }
        }

        func textFieldShouldClear(_ textField: UITextField) -> Bool {
            isUpdatingFromUIKit = true
            parent.text = ""
            isUpdatingFromUIKit = false
            parent.onClear()
            return true
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            parent.onSubmit()
            textField.resignFirstResponder()
            return true
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITextField {
        let textField = UITextField(frame: .zero)
        textField.placeholder = placeholder
        textField.borderStyle = .none
        textField.backgroundColor = .clear
        textField.font = .preferredFont(forTextStyle: .body)
        textField.textColor = .label
        textField.clearButtonMode = .whileEditing
        textField.autocorrectionType = .no
        textField.spellCheckingType = .no
        textField.smartQuotesType = .no
        textField.smartDashesType = .no
        textField.returnKeyType = .search
        textField.enablesReturnKeyAutomatically = false
        textField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textField.delegate = context.coordinator
        textField.addTarget(
            context.coordinator,
            action: #selector(Coordinator.textDidChange(_:)),
            for: .editingChanged
        )
        return textField
    }

    func updateUIView(_ uiView: UITextField, context: Context) {
        context.coordinator.parent = self
        if !context.coordinator.isUpdatingFromUIKit,
           uiView.markedTextRange == nil,
           uiView.text != text {
            uiView.text = text
        }

        if isFocused != context.coordinator.lastSyncedFocused {
            context.coordinator.lastSyncedFocused = isFocused
            if isFocused, !uiView.isFirstResponder {
                DispatchQueue.main.async {
                    if self.isFocused, !uiView.isFirstResponder {
                        uiView.becomeFirstResponder()
                    }
                }
            } else if !isFocused, uiView.isFirstResponder {
                DispatchQueue.main.async {
                    if !self.isFocused, uiView.isFirstResponder {
                        uiView.resignFirstResponder()
                    }
                }
            }
        }
    }
}

private extension MKPolyline {
    var coordinateArray: [CLLocationCoordinate2D] {
        var coordinates = [CLLocationCoordinate2D](
            repeating: CLLocationCoordinate2D(latitude: 0, longitude: 0),
            count: pointCount
        )
        getCoordinates(&coordinates, range: NSRange(location: 0, length: pointCount))
        return coordinates
    }
}

private func interpolateCoordinate(
    from start: CLLocationCoordinate2D,
    to end: CLLocationCoordinate2D,
    fraction: Double
) -> CLLocationCoordinate2D {
    CLLocationCoordinate2D(
        latitude: start.latitude + ((end.latitude - start.latitude) * fraction),
        longitude: start.longitude + ((end.longitude - start.longitude) * fraction)
    )
}

private func sampledRouteCoordinates(
    from coordinates: [CLLocationCoordinate2D],
    targetDistance: CLLocationDistance
) -> [CLLocationCoordinate2D] {
    guard coordinates.count > 1 else { return coordinates }

    var sampled = [coordinates[0]]
    for (start, end) in zip(coordinates, coordinates.dropFirst()) {
        let distance = CLLocation(latitude: start.latitude, longitude: start.longitude)
            .distance(from: CLLocation(latitude: end.latitude, longitude: end.longitude))
        let segmentCount = max(1, Int(ceil(distance / targetDistance)))
        for index in 1...segmentCount {
            let point = interpolateCoordinate(
                from: start,
                to: end,
                fraction: Double(index) / Double(segmentCount)
            )
            if sampled.last.map(CoordinateSnapshot.init) != CoordinateSnapshot(point) {
                sampled.append(point)
            }
        }
    }

    return sampled
}

// 按逐段真实速度构建播放采样
private func buildPlaybackSamples(
    from displayCoordinates: [CLLocationCoordinate2D],
    segmentSpeeds: [CLLocationSpeed],
    fallbackSpeedMetersPerSecond: CLLocationSpeed
) -> [RoutePlaybackSample] {
    guard let firstCoordinate = displayCoordinates.first else { return [] }

    var samples = [RoutePlaybackSample(coordinate: firstCoordinate, delayFromPrevious: 0)]

    for (index, pair) in zip(displayCoordinates, displayCoordinates.dropFirst()).enumerated() {
        let start = pair.0
        let end = pair.1
        let segmentDistance = CLLocation(latitude: start.latitude, longitude: start.longitude)
            .distance(from: CLLocation(latitude: end.latitude, longitude: end.longitude))
        guard segmentDistance > 0 else { continue }

        let rawSpeed = segmentSpeeds.indices.contains(index)
            ? segmentSpeeds[index]
            : fallbackSpeedMetersPerSecond
        let clampedSpeed = max(rawSpeed, RouteSimulationDefaults.minimumSpeedMetersPerSecond)
        let segmentTravelTime = segmentDistance / clampedSpeed
        let segmentStepCount = max(1, Int(ceil(segmentTravelTime / RouteSimulationDefaults.playbackTickInterval)))
        let stepDelay = segmentTravelTime / Double(segmentStepCount)

        for stepIndex in 1...segmentStepCount {
            let coordinate = interpolateCoordinate(
                from: start,
                to: end,
                fraction: Double(stepIndex) / Double(segmentStepCount)
            )
            if samples.last.map({ CoordinateSnapshot($0.coordinate) }) != CoordinateSnapshot(coordinate) {
                samples.append(RoutePlaybackSample(coordinate: coordinate, delayFromPrevious: stepDelay))
            }
        }
    }

    return samples
}

// MARK: - Bookmark Model

struct LocationBookmark: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var latitude: Double
    var longitude: Double
    var address: String? = nil

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

/// 统一反查地图坐标（GCJ-02）对应的中文地址文本（高德优先，离线/海外回退 CLGeocoder）
private func resolveHumanReadableAddress(for coordinate: CLLocationCoordinate2D) async -> String? {
    if let amapPlace = await AmapRouteService.reverseGeocode(coordinate: coordinate) {
        let title = amapPlace.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let subtitle = amapPlace.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !subtitle.isEmpty && !title.isEmpty && !subtitle.contains(title) && !title.contains(subtitle) {
            return "\(subtitle) · \(title)"
        }
        if !subtitle.isEmpty { return subtitle }
        if !title.isEmpty { return title }
    }

    return await withCheckedContinuation { continuation in
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        CLGeocoder().reverseGeocodeLocation(location) { placemarks, _ in
            guard let placemark = placemarks?.first else {
                continuation.resume(returning: nil)
                return
            }
            let parts = [
                placemark.locality,
                placemark.subLocality,
                placemark.thoroughfare,
                placemark.name
            ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            var unique: [String] = []
            for part in parts where !unique.contains(part) {
                unique.append(part)
            }
            continuation.resume(returning: unique.isEmpty ? nil : unique.joined(separator: " "))
        }
    }
}

// MARK: - Search Completer

@MainActor
final class LocationSearchCompleter: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var results: [MKLocalSearchCompletion] = []
    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func update(query: String) {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            results = []
            completer.queryFragment = ""
            return
        }
        completer.queryFragment = query
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let results = completer.results
        Task { @MainActor in self.results = results }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        Task { @MainActor in self.results = [] }
    }
}

@MainActor
final class CurrentLocationProvider: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var completion: ((CLLocation?) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
    }

    func requestCurrentLocation(
        desiredAccuracy: CLLocationAccuracy = kCLLocationAccuracyBest,
        completion: @escaping (CLLocation?) -> Void
    ) {
        self.completion?(nil)
        self.completion = completion
        manager.desiredAccuracy = desiredAccuracy

        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            manager.requestLocation()
        default:
            completion(nil)
            self.completion = nil
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            let status = self.manager.authorizationStatus
            if status == .authorizedAlways || status == .authorizedWhenInUse {
                self.manager.requestLocation()
            } else if status != .notDetermined {
                completion?(nil)
                completion = nil
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let location = locations.last
        Task { @MainActor in
            completion?(location)
            completion = nil
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            completion?(nil)
            completion = nil
        }
    }
}

@MainActor
final class NetworkPathObserver: ObservableObject {
    @Published private(set) var usesCellular = false
    @Published private(set) var usesWiFi = false

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.stik.network-path")

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let cellular = path.usesInterfaceType(.cellular)
            let wifi = path.usesInterfaceType(.wifi)
            Task { @MainActor in
                self?.usesCellular = cellular
                self?.usesWiFi = wifi
                PendingCellularSimulationCoordinator.shared.updateNetworkState(
                    usesCellular: cellular,
                    usesWiFi: wifi
                )
            }
        }
        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
    }
}

private final class MapHeadingProvider: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var heading: CLLocationDirection = 0
    @Published var userLocation: CLLocationCoordinate2D?
    private let manager = CLLocationManager()
    private var restoreBestAccuracyWorkItem: DispatchWorkItem?

    override init() {
        super.init()
        manager.delegate = self
        manager.headingOrientation = .portrait
        manager.desiredAccuracy = kCLLocationAccuracyBest
    }

    func start() {
        manager.startUpdatingHeading()
        manager.startUpdatingLocation()
    }

    func stop() {
        restoreBestAccuracyWorkItem?.cancel()
        restoreBestAccuracyWorkItem = nil
        manager.stopUpdatingHeading()
        manager.stopUpdatingLocation()
    }

    /// 停止模拟瞬间先降档为百米级并重启连续定位，迫使 iOS 通过 Wi-Fi/基站 0.5–1.5s 极速吐出当前真实位置；
    /// 收到首帧真实位置（或最晚 3 秒后）再升回最高精度精修。
    func kickstartFastRealLocationWakeup() {
        restoreBestAccuracyWorkItem?.cancel()
        manager.stopUpdatingLocation()
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.startUpdatingLocation()

        let workItem = DispatchWorkItem { [weak self] in
            self?.restoreBestAccuracy()
        }
        restoreBestAccuracyWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: workItem)
    }

    func restoreBestAccuracy() {
        restoreBestAccuracyWorkItem?.cancel()
        restoreBestAccuracyWorkItem = nil
        if manager.desiredAccuracy != kCLLocationAccuracyBest {
            manager.desiredAccuracy = kCLLocationAccuracyBest
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let value = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        heading = value
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        userLocation = locations.last?.coordinate
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}

private func availableScreenHeight() -> CGFloat {
    let insets = UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }
        .first?
        .keyWindow?
        .safeAreaInsets ?? .zero
    return UIScreen.main.bounds.height - insets.top - insets.bottom
}

private enum MapLayer: String, CaseIterable, Identifiable {
    case standard
    case satellite

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "标准"
        case .satellite: return "卫星"
        }
    }

    var icon: String {
        switch self {
        case .standard: return "map"
        case .satellite: return "globe.americas"
        }
    }
}

private enum RecenterState {
    case idle
    case centered
    case heading
}

private struct GlassCapsuleModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.glassEffect(in: Capsule())
        } else {
            content.background(.regularMaterial, in: Capsule())
        }
    }
}

// 系统原生指南针(MKCompassButton),可放在任意位置;
// 自动从窗口视图树中找到 SwiftUI Map 底层的 MKMapView
private struct SystemCompassView: UIViewRepresentable {
    var mapView: MKMapView?

    func makeUIView(context: Context) -> MKCompassButton {
        let compass = MKCompassButton(mapView: mapView ?? MKMapView())
        compass.compassVisibility = .visible
        findAndAssignMapView(to: compass)
        return compass
    }

    func updateUIView(_ uiView: MKCompassButton, context: Context) {
        if mapView != nil {
            uiView.mapView = mapView
        } else {
            findAndAssignMapView(to: uiView)
        }
    }

    private func findAndAssignMapView(to compass: MKCompassButton) {
        let currentMap = Self.findMapViewInApp()
        guard compass.mapView == nil || compass.mapView !== currentMap else { return }
        if let found = currentMap {
            compass.mapView = found
        } else {
            // 地图尚未渲染完成,稍后重试
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                self.findAndAssignMapView(to: compass)
            }
        }
    }

    // 按模式设置内部 MKMapView 的跟踪模式:
    // followWithHeading 时系统自动绘制蓝色朝向扇形，默认启用原生平滑动画避免硬切闪现
    static func applyUserTrackingMode(_ mode: MKUserTrackingMode, animated: Bool = true) {
        guard let mapView = findMapViewInApp() else { return }
        if mapView.userTrackingMode != mode {
            mapView.setUserTrackingMode(mode, animated: animated)
        }
    }

    private static func findMapViewInApp() -> MKMapView? {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return nil }
        for window in scene.windows {
            if let map = findMapView(in: window) {
                return map
            }
        }
        return nil
    }

    private static func findMapView(in view: UIView) -> MKMapView? {
        if let mapView = view as? MKMapView {
            return mapView
        }
        for subview in view.subviews {
            if let mapView = findMapView(in: subview) {
                return mapView
            }
        }
        return nil
    }
}

struct LocationSimulationView: View {
    @Binding var showBookmarks: Bool
    @Binding var showRouteSearch: Bool
    @Binding var searchRequested: Bool
    @Binding var showSettings: Bool

    init(
        showBookmarks: Binding<Bool>,
        showRouteSearch: Binding<Bool>,
        searchRequested: Binding<Bool> = .constant(false),
        showSettings: Binding<Bool> = .constant(false)
    ) {
        _showBookmarks = showBookmarks
        _showRouteSearch = showRouteSearch
        _searchRequested = searchRequested
        _showSettings = showSettings
    }

    @Environment(\.scenePhase) private var scenePhase
    @State private var coordinate: CLLocationCoordinate2D?
    @State private var searchFieldFocused = false
    @State private var position: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var mapReloadID = UUID()
    @State private var isMapVisible = true
    @State private var selectedMapLayer: MapLayer = .standard
    @State private var recenterState: RecenterState = .idle
    @State private var lastRealLocation: CLLocationCoordinate2D?
    @State private var isPendingRealLocationRecenter = false
    @StateObject private var headingProvider = MapHeadingProvider()

    @StateObject private var simSession = LocationSimulationSession.shared
    @State private var routeLoadTask: Task<Void, Never>?
    @State private var isBusy = false
    @State private var isLoadingRoute = false
    @State private var showAlert = false
    @AppStorage("cellularShortcutInstalled") private var hasInstalledCellularShortcut = false
    @State private var showCellularGuide = false
    @State private var cellularGuidePhase: CellularGuidePhase = .waitingForOffline
    @State private var cellularAutoResumeTask: Task<Void, Never>?
    @State private var awaitingShortcutReturn = false
    @State private var alertTitle = ""
    @State private var alertMessage = ""
    @State private var alertSuggestsRepairing = false

    @State private var searchText = ""
    @StateObject private var searchCompleter = LocationSearchCompleter()
    @StateObject private var currentLocationProvider = CurrentLocationProvider()
    @StateObject private var networkPathObserver = NetworkPathObserver()
    @StateObject private var builtInVPN = BuiltInVPNManager.shared
    @State private var routeStartSelection: RouteSearchSelection?
    @State private var routeEndSelection: RouteSearchSelection?
    @State private var routePlan: RouteSimulationPlan?
    @State private var routePlaybackSamples: [RoutePlaybackSample] = []
    @State private var routeRequestID = UUID()

    // Roam 风格选点卡片、多模式路线、手绘路线与就绪状态
    @State private var selectedPlaceTitle = ""
    @State private var selectedPlaceSubtitle = ""
    @State private var isResolvingPlaceName = false
    @State private var geocodeRequestID = UUID()
    @State private var isSelectedCardCollapsed = false
    @State private var isRouteSectionExpanded = false
    @State private var clearedSimulatedCoordinateForFilter: CLLocationCoordinate2D?
    @State private var selectedTravelMode: RouteTravelMode = .driving
    @State private var isDrawingManualRoute = false
    @State private var manualRoutePoints: [CLLocationCoordinate2D] = []
    @State private var isManualRoute = false
    @State private var showReadinessSheet = false
    @State private var isRefreshingReadiness = false
    @State private var settingsPendingAction: SettingsPendingAction?
    @State private var pairingRefreshToken = UUID()
    @State private var mapKeyboardHeight: CGFloat = 0
    @State private var navigationSearchPin: NavigationSearchPin?

    // Bookmarks
    @State private var bookmarks: [LocationBookmark] = []
    @State private var showSaveBookmark = false
    @State private var newBookmarkName = ""

    private var pairingFilePath: String {
        PairingFileStore.prepareURL().path()
    }

    private var pairingExists: Bool {
        _ = pairingRefreshToken
        return FileManager.default.fileExists(atPath: pairingFilePath)
    }

    private var deviceIP: String {
        DeviceConnectionContext.targetIPAddress
    }

    private var routePolyline: MKPolyline? {
        guard let routePlan, routePlan.displayCoordinates.count > 1 else { return nil }
        return routePlan.displayCoordinates.withUnsafeBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return nil }
            return MKPolyline(coordinates: baseAddress, count: buffer.count)
        }
    }

    private var manualRoutePolyline: MKPolyline? {
        guard manualRoutePoints.count > 1 else { return nil }
        return manualRoutePoints.withUnsafeBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return nil }
            return MKPolyline(coordinates: baseAddress, count: buffer.count)
        }
    }

    private var manualRouteDistanceMeters: CLLocationDistance {
        guard manualRoutePoints.count > 1 else { return 0 }
        var total: CLLocationDistance = 0
        for (a, b) in zip(manualRoutePoints, manualRoutePoints.dropFirst()) {
            total += CLLocation(latitude: a.latitude, longitude: a.longitude)
                .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
        }
        return total
    }

    private var manualRouteDistanceText: String? {
        let distance = manualRouteDistanceMeters
        guard distance > 0 else { return nil }
        let distanceText = Measurement(value: distance / 1000, unit: UnitLength.kilometers)
            .formatted(.measurement(width: .abbreviated, usage: .road))
        let duration = distance / max(selectedTravelMode.defaultSpeedMetersPerSecond, 0.5)
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute]
        formatter.unitsStyle = .abbreviated
        formatter.zeroFormattingBehavior = .dropAll
        if let durationText = formatter.string(from: duration), !durationText.isEmpty {
            return "\(distanceText) • 预计 \(durationText)"
        }
        return distanceText
    }

    private var readinessState: LocationReadinessState {
        if isRouteRunning {
            return .navigating
        }
        if hasActiveSimulation {
            return .simulating
        }
        if !pairingExists {
            return .needsPairing
        }
        if isCellularBlockingSimulation {
            return .cellularBlocked
        }
        if builtInVPN.isServiceConnected {
            return .ready
        }
        if builtInVPN.isStartingConnection || builtInVPN.status == .connecting || builtInVPN.status == .reasserting {
            return .connecting
        }
        if isRefreshingReadiness {
            return .checking
        }
        return .disconnected
    }

    private var parsedSearchCoordinate: CLLocationCoordinate2D? {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed
            .replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: " ", with: ",")
        let parts = normalized.split(separator: ",").filter { !$0.isEmpty }
        guard parts.count == 2,
              let lat = Double(parts[0]),
              let lon = Double(parts[1]),
              (-90.0...90.0).contains(lat),
              (-180.0...180.0).contains(lon) else {
            return nil
        }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    private var matchingBookmarkIndex: Int? {
        guard let coord = coordinate else { return nil }
        let target = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
        return bookmarks.firstIndex { bookmark in
            CLLocation(latitude: bookmark.latitude, longitude: bookmark.longitude)
                .distance(from: target) < 15
        }
    }

    private var isSelectedPointCurrentlySimulated: Bool {
        guard let coord = coordinate, let simulated = simulatedCoordinate else { return false }
        let d = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
            .distance(from: CLLocation(latitude: simulated.latitude, longitude: simulated.longitude))
        return d < 10
    }

    private var selectedCoordinateText: String {
        guard let coord = coordinate else { return "" }
        return String(format: "%.6f, %.6f", coord.latitude, coord.longitude)
    }

    private var effectiveSelectedPlaceTitle: String {
        if !selectedPlaceTitle.isEmpty {
            return selectedPlaceTitle
        }
        return isResolvingPlaceName ? "正在获取位置…" : "已选位置"
    }

    private var mapStyle: MapStyle {
        switch selectedMapLayer {
        case .standard:
            return .standard(elevation: .realistic)
        case .satellite:
            // 卫星图层带文字标注,与系统地图 App 一致
            return .hybrid(elevation: .realistic)
        }
    }

    private var compassView: some View {
        SystemCompassView()
            .frame(width: 40, height: 40)
    }

    private var mapControlsCapsule: some View {
        VStack(spacing: 0) {
            Button {
                selectedMapLayer = selectedMapLayer == .standard ? .satellite : .standard
            } label: {
                Image(systemName: selectedMapLayer.icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                handleRecenter()
            } label: {
                Image(systemName: recenterIcon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(recenterState == .heading ? Color.accentColor : .primary)
                    .frame(width: 44, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .modifier(GlassCapsuleModifier())
        .shadow(color: .black.opacity(0.15), radius: 6, x: 0, y: 3)
    }

    private var recenterIcon: String {
        switch recenterState {
        case .idle: return "location"
        case .centered: return "location.fill"
        case .heading: return "location.north.line.fill"
        }
    }

    private func handleCameraChange(region: MKCoordinateRegion, heading: CLLocationDirection) {
        // 系统指南针点击会退出朝向跟随(heading 归零),同步图标状态
        if recenterState == .heading && heading < 2 {
            recenterState = .centered
        }
    }

    private func handleRecenter() {
        switch recenterState {
        case .idle:
            withAnimation(.easeInOut(duration: 0.5)) {
                position = .userLocation(fallback: .automatic)
            }
            SystemCompassView.applyUserTrackingMode(.follow)
            recenterState = .centered
        case .centered:
            // 系统原生朝向跟随:地图随设备朝向旋转
            position = .userLocation(followsHeading: true, fallback: .automatic)
            // followWithHeading 模式:显示蓝色朝向扇形
            SystemCompassView.applyUserTrackingMode(.followWithHeading)
            recenterState = .heading
        case .heading:
            withAnimation(.easeInOut(duration: 0.5)) {
                position = .userLocation(fallback: .automatic)
            }
            SystemCompassView.applyUserTrackingMode(.follow)
            recenterState = .centered
        }
    }

    private var routeStartCoordinate: CLLocationCoordinate2D? {
        routeStartSelection?.coordinate
    }

    private var routeEndCoordinate: CLLocationCoordinate2D? {
        routeEndSelection?.coordinate
    }

    private var simulatedCoordinate: CLLocationCoordinate2D? {
        simSession.simulatedCoordinate
    }

    private var routePlaybackCoordinate: CLLocationCoordinate2D? {
        simSession.routePlaybackCoordinate
    }

    private var isRoutePaused: Bool {
        simSession.isRoutePaused
    }

    private var hasActiveSimulation: Bool {
        simSession.hasActiveSimulation
    }

    private var isRouteRunning: Bool {
        simSession.isRouteRunning
    }

    private var isCellularBlockingSimulation: Bool {
        networkPathObserver.usesCellular && !networkPathObserver.usesWiFi
    }

    private var isLikelyAirplaneMode: Bool {
        !networkPathObserver.usesCellular && !networkPathObserver.usesWiFi
    }

    private var hasRouteContext: Bool {
        routeStartSelection != nil ||
        routeEndSelection != nil ||
        routePlan != nil ||
        isLoadingRoute ||
        routePlaybackCoordinate != nil
    }

    private var routeSummaryText: String? {
        guard let routePlan else { return nil }
        let distanceText = Measurement(
            value: routePlan.distance / 1000,
            unit: UnitLength.kilometers
        ).formatted(.measurement(width: .abbreviated, usage: .road))
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute]
        formatter.unitsStyle = .abbreviated
        formatter.zeroFormattingBehavior = .dropAll
        let durationText = formatter.string(from: routePlan.expectedTravelTime)
        if let durationText, !durationText.isEmpty {
            return "\(distanceText) • 预计 \(durationText)"
        }
        return distanceText
    }

    private var routeStatusText: String {
        if isLoadingRoute {
            return "正在计算路线…"
        }
        if routePlan != nil {
            return "路线已就绪。"
        }
        if routeStartSelection != nil || routeEndSelection != nil {
            return "请选择起点和终点来生成路线。"
        }
        return "可从工具栏规划路线。"
    }

    private var isSearchOverlayVisible: Bool {
        !searchCompleter.results.isEmpty || parsedSearchCoordinate != nil
    }

    @ViewBuilder
    private func searchResultsOverlay(maxAvailableHeight: CGFloat) -> some View {
        let items = Array(searchCompleter.results.prefix(12))
        let totalRows = items.count + (parsedSearchCoordinate != nil ? 1 : 0)
        let maxHeight = max(min(maxAvailableHeight - 20, 420), 180)
        let containerHeight = min(CGFloat(totalRows) * 64 + 8, maxHeight)

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let parsedCoord = parsedSearchCoordinate {
                    Button {
                        let coordText = String(format: "%.6f, %.6f", parsedCoord.latitude, parsedCoord.longitude)
                        searchText = ""
                        searchCompleter.results = []
                        searchFieldFocused = false
                        applySelection(
                            parsedCoord,
                            title: "坐标位置",
                            subtitle: coordText,
                            jumpCameraWhileNavigating: true
                        )
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "scope")
                                .foregroundStyle(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("跳转到坐标")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(String(format: "%.6f, %.6f", parsedCoord.latitude, parsedCoord.longitude))
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if !items.isEmpty {
                        Divider().padding(.leading, 16)
                    }
                }

                ForEach(Array(items.enumerated()), id: \.offset) { index, result in
                    Button {
                        selectSearchResult(result)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(result.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if !result.subtitle.isEmpty {
                                Text(result.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if index < items.count - 1 {
                        Divider().padding(.leading, 16)
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .frame(height: containerHeight)
        .modifier(GlassCardModifier(cornerRadius: 20))
        .padding(.horizontal, 16)
    }

    /// 状态栏顶部安全区高度（用于悬浮搜索框与搜索结果浮层锚定，不受键盘影响）
    private var statusBarTopInset: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let keyWindow = activeScene?.windows.first(where: \.isKeyWindow) ?? activeScene?.windows.first
        return keyWindow?.safeAreaInsets.top ?? 59
    }

    private var floatingSearchBarTopOffset: CGFloat {
        statusBarTopInset + 4
    }

    private var topToolbarBottomOffset: CGFloat {
        floatingSearchBarTopOffset + 44
    }

    var body: some View {
        mapStack
            .toolbar(.hidden, for: .navigationBar)
            .alert(alertTitle, isPresented: $showAlert) {
                if alertSuggestsRepairing {
                    Button(DeviceConnectionContext.isOnDevicePairingSupported ? "本机重新配对" : "重新导入文件") {
                        alertSuggestsRepairing = false
                        if DeviceConnectionContext.isOnDevicePairingSupported {
                            NotificationCenter.default.post(name: .showOnDevicePairing, object: nil)
                        } else {
                            NotificationCenter.default.post(name: .showPairingFilePicker, object: nil)
                        }
                    }
                    Button("取消", role: .cancel) {
                        alertSuggestsRepairing = false
                    }
                } else {
                    Button("确定", role: .cancel) { }
                }
            } message: {
                Text(alertMessage)
            }
            .alert("保存书签", isPresented: $showSaveBookmark) {
                TextField("名称", text: $newBookmarkName)
                Button("保存") { addBookmark() }
                Button("取消", role: .cancel) { newBookmarkName = "" }
            } message: {
                Text("为这个位置输入一个名称。")
            }
            .sheet(isPresented: $showBookmarks) {
                bookmarksSheet
            }
            .onChange(of: bookmarks) { _, _ in
                saveBookmarks()
            }
            .sheet(isPresented: $showRouteSearch) {
                routeSearchSheet
            }
            .sheet(isPresented: $showReadinessSheet) {
                readinessSheet
            }
            .sheet(isPresented: $showSettings) {
                settingsSheet
            }
            .onReceive(NotificationCenter.default.publisher(for: .showPairingFilePicker)) { _ in
                presentSettings(for: .importPairingFile)
            }
            .onReceive(NotificationCenter.default.publisher(for: .showOnDevicePairing)) { _ in
                presentSettings(for: .openOnDevicePairing)
            }
            .onReceive(NotificationCenter.default.publisher(for: .pairingFileImported)) { _ in
                pairingRefreshToken = UUID()
                refreshReadinessStatus()
            }
            .onReceive(NotificationCenter.default.publisher(for: .pairingFileRemoved)) { _ in
                pairingRefreshToken = UUID()
                refreshReadinessStatus()
            }
            .onAppear {
                loadBookmarks()
                restoreActiveSimulationState()
                headingProvider.start()
                refreshReadinessStatus()
                PendingCellularSimulationCoordinator.shared.onExecutionBegan = {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        cellularGuidePhase = .applying
                    }
                }
                PendingCellularSimulationCoordinator.shared.onExecutionFinished = { succeeded in
                    handleCellularExecutionFinished(success: succeeded)
                }
                // 预热真实定位缓存:主动请求一次定位,确保停止模拟后能立即回位
                if simulatedCoordinate == nil {
                    currentLocationProvider.requestCurrentLocation { location in
                        if let location {
                            lastRealLocation = location.coordinate
                        }
                    }
                }
#if targetEnvironment(simulator)
                applySimulatorScenarioIfNeeded()
#endif
            }
            .onChange(of: isCellularBlockingSimulation) { _, blocked in
                guard showCellularGuide, cellularGuidePhase == .waitingForOffline, !blocked else { return }
                scheduleCellularAutoResume(delayNanoseconds: 250_000_000)
            }
            .onChange(of: isLikelyAirplaneMode) { _, offline in
                if !offline, simSession.hasActiveSimulation {
                    // 蜂窝/Wi-Fi 刚恢复瞬间补发一次热通道坐标，防止 locationd 回弹到基站位置
                    simSession.reinforceCurrentPointSimulation(delay: 0.35)
                }
                guard showCellularGuide, cellularGuidePhase == .waitingForRestore, !offline else { return }
                dismissCellularGuide()
            }
            .onOpenURL { url in
                guard url.scheme?.lowercased() == "stikdebug" else { return }
                awaitingShortcutReturn = false
                if showCellularGuide {
                    hasInstalledCellularShortcut = true
                }
                handleReturnFromCellularShortcut()
            }
            .onChange(of: searchRequested) { _, requested in
                if requested {
                    searchFieldFocused = true
                    searchRequested = false
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    // The resend timer is suspended in background; rebuild it on return.
                    restoreActiveSimulationState()
                    refreshReadinessStatus()
                    if awaitingShortcutReturn {
                        // 若点「一键切网」后未通过 stikdebug://return 回来（如快捷指令已被删除），自动恢复显示「导入指令」
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 600_000_000)
                            guard awaitingShortcutReturn else { return }
                            awaitingShortcutReturn = false
                            if showCellularGuide && cellularGuidePhase == .waitingForOffline && isCellularBlockingSimulation {
                                hasInstalledCellularShortcut = false
                            }
                        }
                    }
                }
            }
            .onDisappear {
                // 切往「设置」等其他 Tab 时仅停止本页指南针与未完成的路线搜索，
                // 不再中断全局会话中正在运行的路线导航与后台保活。
                headingProvider.stop()
                routeLoadTask?.cancel()
                routeLoadTask = nil
            }
            .onReceive(simSession.$lastStoppedCoordinateForRecenter.compactMap { $0 }) { clearedCoord in
                simSession.lastStoppedCoordinateForRecenter = nil
                centerOnActualLocationAfterClearing(clearedSimulated: clearedCoord)
            }
            .onReceive(simSession.$lastAsyncError.compactMap { $0 }) { err in
                simSession.lastAsyncError = nil
                alertSuggestsRepairing = false
                alertTitle = err.title
                alertMessage = err.message
                showAlert = true
            }
    }

    private var mapStack: some View {
        ZStack(alignment: .top) {
            mapLayer
                .ignoresSafeArea()
                .onChange(of: coordinate.map(CoordinateSnapshot.init)) { _, new in
                    if let new {
                        position = .region(
                            MKCoordinateRegion(
                                center: new.coordinate,
                                latitudinalMeters: 1000,
                                longitudinalMeters: 1000
                            )
                        )
                    }
                }
                .onChange(of: headingProvider.userLocation.map(CoordinateSnapshot.init)) { _, newSnapshot in
                    guard let newSnapshot else { return }
                    // 非模拟状态下的定位更新 = 真实定位,持续缓存;
                    // 模拟状态下不更新(此时系统定位是假位置)
                    if simulatedCoordinate == nil {
                        let gcjLocation = ChinaCoordinateConverter.wgs84ToGCJ02(newSnapshot.coordinate)
                        // 刚停止模拟时，过滤掉 iOS 偶尔残留吐出的旧模拟坐标
                        if isPendingRealLocationRecenter,
                           isStaleClearedSimulationLocation(gcjLocation) {
                            return
                        }
                        lastRealLocation = newSnapshot.coordinate
                        // 刚停止模拟:真实定位到达后立即升回高精度，交由 MapKit 原生动画跟随蓝点并自然收缩系统精度圈
                        if isPendingRealLocationRecenter {
                            isPendingRealLocationRecenter = false
                            clearedSimulatedCoordinateForFilter = nil
                            headingProvider.restoreBestAccuracy()
                            followUserLocationNatively()
                        }
                    }
                }

            // 底部控件层：指南针 + 图层/定位胶囊 + 底部操作卡片（忽略键盘避免上顶，保留 TabBar 安全区）
            VStack(spacing: 0) {
                Spacer(minLength: 0)

                VStack(spacing: 12) {
                    HStack {
                        Spacer()
                        VStack(spacing: 8) {
                            compassView
                            mapControlsCapsule
                        }
                    }

                    if isDrawingManualRoute {
                        manualRouteDrawingCard
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else if hasRouteContext {
                        routeControls
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else if coordinate != nil {
                        pinControls
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else {
                        idleFooterBar
                    }
                }
                .padding(.bottom, 12)
                .padding(.horizontal, 16)
                .animation(.spring(response: 0.34, dampingFraction: 0.86), value: coordinate.map(CoordinateSnapshot.init))
                .animation(.spring(response: 0.34, dampingFraction: 0.86), value: hasRouteContext)
                .animation(.spring(response: 0.34, dampingFraction: 0.86), value: isDrawingManualRoute)
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .zIndex(1)

            // 顶部悬浮液态玻璃搜索框（直接盖在地图上，彻底去除系统导航栏顶部半透明模糊遮罩）
            floatingSearchBar
                .padding(.horizontal, 16)
                .padding(.top, floatingSearchBarTopOffset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .ignoresSafeArea()
                .zIndex(15)

            // 顶部就绪/模拟中胶囊（全屏层锚定在搜索框底边下方 14pt，键盘弹出 0px 位移）
            ReadinessStatusPill(state: readinessState) {
                playButtonHaptic()
                showReadinessSheet = true
            }
            .padding(.leading, 16)
            .padding(.top, topToolbarBottomOffset + 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .ignoresSafeArea()
            .opacity(isSearchOverlayVisible ? 0.15 : 1)
            .allowsHitTesting(!isSearchOverlayVisible)
            .zIndex(2)

            // 顶层：搜索结果浮层（锚定搜索框底边下方 10pt，压在胶囊上方并避让键盘）
            if isSearchOverlayVisible {
                GeometryReader { geo in
                    let topOffset = topToolbarBottomOffset + 10
                    let usableHeight = max(geo.size.height - topOffset - mapKeyboardHeight - 16, 180)
                    searchResultsOverlay(maxAvailableHeight: usableHeight)
                        .padding(.top, topOffset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .ignoresSafeArea()
                .zIndex(20)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            // 居中悬浮液态玻璃蜂窝引导卡（无黑底遮罩感，与主界面卡片同源）
            if showCellularGuide {
                ZStack {
                    Color.black.opacity(0.08)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if cellularGuidePhase != .applying {
                                dismissCellularGuide()
                            }
                        }

                    CellularSimulationGuideCard(
                        phase: cellularGuidePhase,
                        isVPNReady: builtInVPN.isServiceConnected,
                        isVPNConnecting: builtInVPN.isStartingConnection || builtInVPN.status == .connecting || builtInVPN.status == .reasserting,
                        hasInstalledShortcut: hasInstalledCellularShortcut,
                        onInstallShortcut: {
                            playButtonHaptic()
                            hasInstalledCellularShortcut = true
                            if let url = PendingCellularSimulationCoordinator.shortcutInstallURL {
                                UIApplication.shared.open(url)
                            }
                        },
                        onRunShortcut: {
                            playButtonHaptic()
                            awaitingShortcutReturn = true
                            if let url = PendingCellularSimulationCoordinator.runShortcutURL {
                                UIApplication.shared.open(url)
                            }
                        },
                        onDismiss: {
                            playButtonHaptic()
                            dismissCellularGuide()
                        }
                    )
                    .padding(.horizontal, 24)
                }
                .zIndex(30)
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }
        }
        .animation(.spring(response: 0.30, dampingFraction: 0.86), value: showCellularGuide)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { notification in
            if let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
               abs(mapKeyboardHeight - frame.height) > 1 {
                mapKeyboardHeight = frame.height
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            if mapKeyboardHeight != 0 {
                mapKeyboardHeight = 0
            }
        }
    }

    @ViewBuilder
    private var mapLayer: some View {
        if isMapVisible {
            MapReader { proxy in
                Map(position: $position) {
                    UserAnnotation()

                    if isDrawingManualRoute {
                        if let manualRoutePolyline {
                            MapPolyline(manualRoutePolyline)
                                .stroke(.blue.opacity(0.85), lineWidth: 5)
                        }
                        ForEach(Array(manualRoutePoints.enumerated()), id: \.offset) { index, point in
                            Marker(
                                index == 0 ? "起点" : (index == manualRoutePoints.count - 1 ? "终点" : "点 \(index + 1)"),
                                coordinate: point
                            )
                            .tint(index == 0 ? .green : (index == manualRoutePoints.count - 1 ? .red : .blue))
                        }
                    } else if hasRouteContext {
                        if let routePolyline {
                            MapPolyline(routePolyline)
                                .stroke(.blue.opacity(0.8), lineWidth: 5)
                        }
                        if let routeStartCoordinate {
                            Marker("起点", coordinate: routeStartCoordinate)
                                .tint(.green)
                        }
                        if let routeEndCoordinate {
                            Marker("终点", coordinate: routeEndCoordinate)
                                .tint(.red)
                        }
                        if let routePlaybackCoordinate {
                            Marker("当前位置", coordinate: routePlaybackCoordinate)
                                .tint(.blue)
                        }
                        if let navigationSearchPin {
                            Marker(navigationSearchPin.title, systemImage: "magnifyingglass", coordinate: navigationSearchPin.coordinate)
                                .tint(.orange)
                        }
                    } else if let coordinate {
                        Marker(effectiveSelectedPlaceTitle, systemImage: "mappin", coordinate: coordinate)
                            .tint(.blue)
                    }
                }
                .mapStyle(mapStyle)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 20)
                        .onEnded { _ in
                            // 用户手动拖动地图后退出跟随/朝向（导航期间也不强制拉回居中）
                            if recenterState != .idle {
                                recenterState = .idle
                            }
                        }
                )
                .onMapCameraChange(frequency: .onEnd) { context in
                    handleCameraChange(region: context.region, heading: context.camera.heading)
                }
                .onTapGesture { point in
                    searchFieldFocused = false
                    if let loc = proxy.convert(point, from: .local) {
                        if isDrawingManualRoute {
                            playButtonHaptic()
                            manualRoutePoints.append(loc)
                        } else {
                            applySelection(loc)
                        }
                    }
                }
                .mapControls {
                    MapScaleView()
                }
            }
            .id(mapReloadID)
        } else {
            Color.clear
        }
    }

    // MARK: - Bookmarks

    private var floatingSearchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)

            SearchToolbarTextField(
                placeholder: "搜索地点或坐标…",
                text: $searchText,
                isFocused: $searchFieldFocused,
                onSubmit: {
                    submitSearchQuery()
                },
                onClear: {
                    searchCompleter.results = []
                }
            )
            .frame(height: 36)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity)
        .frame(height: 44)
        .modifier(GlassPillButtonModifier())
        .onChange(of: searchText) { _, newValue in
            searchCompleter.update(query: newValue)
        }
    }

    private func submitSearchQuery() {
        if let parsedCoord = parsedSearchCoordinate {
            let coordText = String(format: "%.6f, %.6f", parsedCoord.latitude, parsedCoord.longitude)
            searchText = ""
            searchCompleter.results = []
            searchFieldFocused = false
            applySelection(
                parsedCoord,
                title: "坐标位置",
                subtitle: coordText,
                jumpCameraWhileNavigating: true
            )
            return
        }
        if let firstResult = searchCompleter.results.first {
            selectSearchResult(firstResult)
            return
        }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        searchText = ""
        searchCompleter.results = []
        searchFieldFocused = false
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        MKLocalSearch(request: request).start { response, _ in
            guard let item = response?.mapItems.first else { return }
            DispatchQueue.main.async {
                applySelection(
                    item.placemark.coordinate,
                    title: item.name ?? query,
                    subtitle: item.placemark.title,
                    jumpCameraWhileNavigating: true
                )
            }
        }
    }

    private var bookmarksSheet: some View {
        BookmarksView(bookmarks: $bookmarks) { bookmark in
            let cachedAddress = bookmark.address?.trimmingCharacters(in: .whitespacesAndNewlines)
            applySelection(
                bookmark.coordinate,
                title: bookmark.name,
                subtitle: (cachedAddress?.isEmpty == false) ? cachedAddress : nil,
                jumpCameraWhileNavigating: true
            )
            if !isRouteRunning && (cachedAddress?.isEmpty ?? true) {
                resolvePlaceName(for: bookmark.coordinate, preserveTitle: true)
            }
            showBookmarks = false
        } onDelete: { offsets in
            bookmarks.remove(atOffsets: offsets)
            saveBookmarks()
        }
        .presentationDetents([.height(bookmarksSheetHeight)])
        .presentationDragIndicator(.visible)
    }

    private var readinessSheet: some View {
        ReadinessDetailSheet(
            state: readinessState,
            pairingExists: pairingExists,
            vpnStatus: builtInVPN.status,
            isLoopbackReachable: builtInVPN.isLoopbackReachable,
            usesWiFi: networkPathObserver.usesWiFi,
            usesCellular: networkPathObserver.usesCellular,
            isSimulating: hasActiveSimulation,
            isNavigating: isRouteRunning,
            isRefreshing: isRefreshingReadiness,
            onRefresh: {
                refreshReadinessStatus()
            },
            onConnectVPN: {
                isRefreshingReadiness = true
                Task { @MainActor in
                    _ = await builtInVPN.ensureConnected()
                    isRefreshingReadiness = false
                }
            },
            onImportPairing: {
                presentSettings(for: .importPairingFile, delayForSheetDismissal: true)
            }
        )
        .presentationDetents([.height(readinessSheetHeight)])
        .presentationDragIndicator(.visible)
    }

    private var settingsSheet: some View {
        SettingsView(pendingAction: $settingsPendingAction)
            .presentationDetents([.height(settingsSheetHeight)])
            .presentationDragIndicator(.visible)
    }

    private var settingsSheetHeight: CGFloat {
        // 单一固定液态玻璃高度（不放 .large），紧凑贴合卡片内容并保持半透明玻璃不转实心背景
        min(580, availableScreenHeight() * 0.74)
    }

    private func presentSettings(
        for action: SettingsPendingAction,
        delayForSheetDismissal: Bool = false
    ) {
        let hadOtherSheet = showBookmarks || showRouteSearch || showReadinessSheet
        if showBookmarks { showBookmarks = false }
        if showRouteSearch { showRouteSearch = false }
        if showReadinessSheet { showReadinessSheet = false }

        settingsPendingAction = action
        guard !showSettings else { return }

        if hadOtherSheet || delayForSheetDismissal {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                showSettings = true
            }
        } else {
            showSettings = true
        }
    }

    private var readinessSheetHeight: CGFloat {
        let loopbackOK = builtInVPN.status == .connected || builtInVPN.isLoopbackReachable
        var actionCount = 1 // 重新检测状态
        if !pairingExists { actionCount += 1 }
        if !loopbackOK { actionCount += 1 }
        // 单一固定玻璃高度（不放 .large），确保一屏展示全部信息且始终维持液态玻璃不转实心背景
        let desiredHeight: CGFloat = 456 + CGFloat(actionCount) * 48
        let maxGlassHeight = availableScreenHeight() * 0.72
        return min(desiredHeight, maxGlassHeight)
    }

    private func refreshReadinessStatus() {
        guard !isRefreshingReadiness else { return }
        isRefreshingReadiness = true
        Task { @MainActor in
            _ = await builtInVPN.refreshStatus()
            isRefreshingReadiness = false
        }
    }

    private var bookmarksSheetHeight: CGFloat {
        let rowHeight: CGFloat = 60
        let headerHeight: CGFloat = 84
        let maxHeight = availableScreenHeight() * 0.92
        let contentHeight = bookmarks.isEmpty
            ? 220
            : CGFloat(bookmarks.count) * rowHeight + headerHeight
        return min(contentHeight, maxHeight)
    }

    private var routeSearchSheet: some View {
        RouteSearchSheet(
            initialStart: routeStartSelection,
            initialEnd: routeEndSelection,
            currentUserLocation: currentUserLocationForRoute,
            bookmarks: bookmarks
        ) { startSelection, endSelection in
            isDrawingManualRoute = false
            isManualRoute = false
            routeStartSelection = startSelection
            routeEndSelection = endSelection
            refreshRoute()
        }
    }

    // 导航起点"使用当前定位"的坐标:统一到地图坐标系(GCJ-02)。
    // 模拟定位的 simulatedCoordinate 已是地图坐标系;真实 GPS 是 WGS-84,需转换。
    private var currentUserLocationForRoute: CLLocationCoordinate2D? {
        if let simulated = simulatedCoordinate {
            return simulated
        }
        if let real = headingProvider.userLocation {
            return ChinaCoordinateConverter.wgs84ToGCJ02(real)
        }
        return nil
    }

    private func loadBookmarks() {
        guard let data = UserDefaults.standard.data(forKey: "locationBookmarks"),
              let decoded = try? JSONDecoder().decode([LocationBookmark].self, from: data) else { return }
        bookmarks = decoded
        backfillMissingBookmarkAddresses()
    }

    private func backfillMissingBookmarkAddresses() {
        let missing = bookmarks.filter { ($0.address?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
        guard !missing.isEmpty else { return }
        Task {
            for item in missing {
                guard let resolved = await resolveHumanReadableAddress(for: item.coordinate),
                      !resolved.isEmpty else { continue }
                await MainActor.run {
                    if let idx = bookmarks.firstIndex(where: { $0.id == item.id }),
                       (bookmarks[idx].address?.isEmpty ?? true) {
                        bookmarks[idx].address = resolved
                        saveBookmarks()
                    }
                }
            }
        }
    }

    private func saveBookmarks() {
        if let data = try? JSONEncoder().encode(bookmarks) {
            UserDefaults.standard.set(data, forKey: "locationBookmarks")
        }
    }

    private func addBookmark() {
        guard let coord = coordinate else { return }
        let name = newBookmarkName.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = selectedPlaceTitle.isEmpty ? "已选位置" : selectedPlaceTitle
        let initialAddress: String?
        if !selectedPlaceSubtitle.isEmpty && !selectedPlaceTitle.isEmpty && selectedPlaceTitle != name {
            initialAddress = "\(selectedPlaceSubtitle) · \(selectedPlaceTitle)"
        } else if !selectedPlaceSubtitle.isEmpty {
            initialAddress = selectedPlaceSubtitle
        } else if !selectedPlaceTitle.isEmpty && selectedPlaceTitle != name {
            initialAddress = selectedPlaceTitle
        } else {
            initialAddress = nil
        }

        let bookmark = LocationBookmark(
            name: name.isEmpty ? fallbackName : name,
            latitude: coord.latitude,
            longitude: coord.longitude,
            address: initialAddress
        )
        bookmarks.append(bookmark)
        saveBookmarks()
        newBookmarkName = ""

        if initialAddress == nil {
            backfillMissingBookmarkAddresses()
        }
    }

    // MARK: - Location

    private func selectSearchResult(_ result: MKLocalSearchCompletion) {
        let title = result.title
        let subtitle = result.subtitle
        searchText = ""
        searchCompleter.results = []
        searchFieldFocused = false

        let request = MKLocalSearch.Request(completion: result)
        MKLocalSearch(request: request).start { response, _ in
            if let item = response?.mapItems.first {
                DispatchQueue.main.async {
                    applySelection(
                        item.placemark.coordinate,
                        title: title.isEmpty ? item.name : title,
                        subtitle: subtitle.isEmpty ? nil : subtitle,
                        jumpCameraWhileNavigating: true
                    )
                }
                return
            }

            // 部分泛匹配补全项用 completion 查不到时，降级按地名文本检索
            let query = [title, subtitle].filter { !$0.isEmpty }.joined(separator: " ")
            guard !query.isEmpty else { return }
            let fallbackRequest = MKLocalSearch.Request()
            fallbackRequest.naturalLanguageQuery = query
            MKLocalSearch(request: fallbackRequest).start { fallbackResponse, _ in
                guard let item = fallbackResponse?.mapItems.first else { return }
                DispatchQueue.main.async {
                    applySelection(
                        item.placemark.coordinate,
                        title: title.isEmpty ? item.name : title,
                        subtitle: subtitle.isEmpty ? item.placemark.title : subtitle,
                        jumpCameraWhileNavigating: true
                    )
                }
            }
        }
    }

    private func centerOnCurrentLocation() {
        currentLocationProvider.requestCurrentLocation { location in
            if let location {
                // GPS 是 WGS-84,地图坐标系为 GCJ-02,居中前转换
                centerMap(on: ChinaCoordinateConverter.wgs84ToGCJ02(location.coordinate), duration: 0.35)
            } else {
                position = .userLocation(fallback: .automatic)
                alertTitle = "无法获取当前位置"
                alertMessage = "请确认已允许 StikDebug 访问定位，并在系统设置中开启定位服务。"
                showAlert = true
            }
        }
    }

    private func centerOnActualLocationAfterClearing(clearedSimulated: CLLocationCoordinate2D?) {
        reloadMapForActualLocation(clearedSimulated: clearedSimulated)
    }

    private func isStaleClearedSimulationLocation(_ gcjCoordinate: CLLocationCoordinate2D) -> Bool {
        guard let cleared = clearedSimulatedCoordinateForFilter else { return false }
        let distance = CLLocation(latitude: gcjCoordinate.latitude, longitude: gcjCoordinate.longitude)
            .distance(from: CLLocation(latitude: cleared.latitude, longitude: cleared.longitude))
        return distance < 30
    }

    /// 交由 MapKit 原生动画切换到系统蓝点跟随（带原生飞越动画与 MKUserLocationView 系统精度圈收缩）
    private func followUserLocationNatively() {
        guard simulatedCoordinate == nil, coordinate == nil, !hasRouteContext else { return }
        withAnimation {
            position = .userLocation(fallback: .automatic)
        }
        SystemCompassView.applyUserTrackingMode(.follow, animated: true)
        recenterState = .centered
    }

    private func reloadMapForActualLocation(clearedSimulated: CLLocationCoordinate2D? = nil) {
        coordinate = nil
        selectedPlaceTitle = ""
        selectedPlaceSubtitle = ""
        isResolvingPlaceName = false
        isSelectedCardCollapsed = false
        isRouteSectionExpanded = false
        isManualRoute = false
        isDrawingManualRoute = false
        manualRoutePoints.removeAll()
        routePlan = nil
        routeStartSelection = nil
        routeEndSelection = nil
        routePlaybackSamples = []
        clearedSimulatedCoordinateForFilter = clearedSimulated

        // 等待真实定位到达后再交由 MapKit 原生动画平滑飞越回蓝点
        isPendingRealLocationRecenter = true

        // 两段式极速踢醒：先百米级重启定位迫使 iOS 快速吐出真实位置与原生精度圈，再自动升回最高精度自然收拢
        headingProvider.kickstartFastRealLocationWakeup()
        requestRealLocationWithRetry()
    }

    private func requestRealLocationWithRetry(attempt: Int = 0) {
        let accuracy: CLLocationAccuracy = attempt < 2
            ? kCLLocationAccuracyHundredMeters
            : kCLLocationAccuracyBest

        currentLocationProvider.requestCurrentLocation(desiredAccuracy: accuracy) { location in
            guard let location else {
                if attempt < 5 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        self.requestRealLocationWithRetry(attempt: attempt + 1)
                    }
                }
                return
            }

            let gcjCoord = ChinaCoordinateConverter.wgs84ToGCJ02(location.coordinate)
            // 如果刚停止模拟且系统仍吐出旧的模拟坐标缓存，延后重试等待真实定位刷新
            if self.isPendingRealLocationRecenter,
               self.isStaleClearedSimulationLocation(gcjCoord),
               attempt < 5 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    self.requestRealLocationWithRetry(attempt: attempt + 1)
                }
                return
            }

            lastRealLocation = location.coordinate
            guard isPendingRealLocationRecenter else { return }
            isPendingRealLocationRecenter = false
            clearedSimulatedCoordinateForFilter = nil
            headingProvider.restoreBestAccuracy()
            followUserLocationNatively()
        }
    }

    private func centerMap(on coordinate: CLLocationCoordinate2D, duration: TimeInterval) {
        withAnimation(.easeInOut(duration: duration)) {
            position = .region(
                MKCoordinateRegion(
                    center: coordinate,
                    latitudinalMeters: 1000,
                    longitudinalMeters: 1000
                )
            )
        }
    }

    private func playButtonHaptic() {
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.prepare()
        generator.impactOccurred(intensity: 0.85)
    }

    @ViewBuilder
    private var idleFooterBar: some View {
        if hasActiveSimulation {
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(Color.blue)
                        .frame(width: 8, height: 8)
                    Text("正在模拟固定位置")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                Spacer()
                Button(role: .destructive) {
                    playButtonHaptic()
                    clear()
                } label: {
                    Text("停止并恢复")
                        .font(.subheadline.weight(.semibold))
                }
                .nativePrimaryButton(tint: .red, controlSize: .small)
                .disabled(!pairingExists || isBusy)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .modifier(GlassCardModifier(cornerRadius: 22))
        } else {
            Text("点击地图选择位置或开启模拟导航")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .modifier(GlassPillButtonModifier())
        }
    }

    @ViewBuilder
    private var pinControls: some View {
        if let coord = coordinate {
            SelectedLocationCard(
                title: effectiveSelectedPlaceTitle,
                subtitle: selectedPlaceSubtitle,
                coordinateText: selectedCoordinateText,
                isResolvingAddress: isResolvingPlaceName,
                isBookmarked: matchingBookmarkIndex != nil,
                hasActiveSimulation: hasActiveSimulation,
                isSelectedPointSimulated: isSelectedPointCurrentlySimulated,
                canSimulate: pairingExists && !isLoadingRoute,
                isBusy: isBusy,
                travelMode: $selectedTravelMode,
                isCollapsed: $isSelectedCardCollapsed,
                isRouteSectionExpanded: $isRouteSectionExpanded,
                onCopy: {
                    playButtonHaptic()
                    let copyText: String
                    if !selectedPlaceTitle.isEmpty && !selectedPlaceSubtitle.isEmpty {
                        copyText = "\(selectedPlaceTitle)（\(selectedPlaceSubtitle)）"
                    } else if !selectedPlaceTitle.isEmpty {
                        copyText = selectedPlaceTitle
                    } else if !selectedPlaceSubtitle.isEmpty {
                        copyText = selectedPlaceSubtitle
                    } else {
                        copyText = selectedCoordinateText
                    }
                    UIPasteboard.general.string = copyText
                },
                onToggleBookmark: {
                    playButtonHaptic()
                    if let idx = matchingBookmarkIndex {
                        bookmarks.remove(at: idx)
                        saveBookmarks()
                    } else {
                        newBookmarkName = selectedPlaceTitle
                        showSaveBookmark = true
                    }
                },
                onClose: {
                    playButtonHaptic()
                    coordinate = nil
                    selectedPlaceTitle = ""
                    selectedPlaceSubtitle = ""
                    isResolvingPlaceName = false
                    isSelectedCardCollapsed = false
                    isRouteSectionExpanded = false
                },
                onStartSimulation: {
                    playButtonHaptic()
                    simulate()
                },
                onStopSimulation: {
                    playButtonHaptic()
                    clear()
                },
                onPreviewRoute: {
                    playButtonHaptic()
                    previewRouteToSelectedLocation(coord)
                },
                onDrawRoute: {
                    playButtonHaptic()
                    beginManualRouteDrawing(startingAt: coord)
                }
            )
        }
    }

    private var manualRouteDrawingCard: some View {
        ManualRouteDrawingCard(
            pointCount: manualRoutePoints.count,
            distanceText: manualRouteDistanceText,
            travelMode: $selectedTravelMode,
            onUndo: {
                playButtonHaptic()
                if !manualRoutePoints.isEmpty {
                    manualRoutePoints.removeLast()
                }
            },
            onClear: {
                playButtonHaptic()
                manualRoutePoints.removeAll()
            },
            onFinish: {
                playButtonHaptic()
                finishManualRouteDrawing()
            },
            onCancel: {
                playButtonHaptic()
                isDrawingManualRoute = false
                manualRoutePoints.removeAll()
            }
        )
    }

    private var routeControls: some View {
        RouteControlCard(
            isManualRoute: isManualRoute,
            travelMode: $selectedTravelMode,
            statusText: routeStatusText,
            summaryText: routeSummaryText,
            isLoadingRoute: isLoadingRoute,
            hasActiveSimulation: hasActiveSimulation,
            isRouteRunning: isRouteRunning,
            isRoutePaused: isRoutePaused,
            canStartRoute: pairingExists && !isBusy && !isLoadingRoute && routePlan != nil && !routePlaybackSamples.isEmpty,
            isBusy: isBusy,
            onModeChange: { _ in
                if isManualRoute {
                    rebuildManualRouteSamplesForCurrentMode()
                } else {
                    refreshRoute()
                }
            },
            onStartRoute: {
                playButtonHaptic()
                simulateRoute()
            },
            onTogglePause: {
                playButtonHaptic()
                simSession.toggleRoutePaused()
            },
            onStop: {
                playButtonHaptic()
                clear()
            },
            onCancel: {
                playButtonHaptic()
                resetRouteSelection()
            }
        )
    }

    private func simulate() {
        guard pairingExists, let coord = coordinate, !isBusy else { return }

        // 注入模拟位置前,快照当前真实定位(供停止模拟后快速回位)
        if simulatedCoordinate == nil {
            lastRealLocation = headingProvider.userLocation ?? lastRealLocation
        }

        let placeTitle = effectiveSelectedPlaceTitle
        let placeSubtitle = selectedPlaceSubtitle

        let performPointSimulation: @MainActor () async -> Bool = {
            guard await ensureLocationServiceConnected() else { return false }
            let code = await executeLocationCommand(
                operation: { locationUpdateCode(for: coord) },
                showErrorAlertOnFailure: true
            )
            guard code == 0 else { return false }
            simSession.startPointSimulation(
                at: coord,
                title: placeTitle,
                subtitle: placeSubtitle
            )
            return true
        }

        if isCellularBlockingSimulation {
            if hasActiveSimulation {
                // 已在模拟中且处于纯蜂窝：优先复用现有活跃隧道直接更新，仅失败时回退至蜂窝引导
                Task { @MainActor in
                    let code = await executeLocationCommand(
                        operation: { locationUpdateCode(for: coord) },
                        showErrorAlertOnFailure: false
                    )
                    if code == 0 {
                        simSession.startPointSimulation(
                            at: coord,
                            title: placeTitle,
                            subtitle: placeSubtitle
                        )
                    } else {
                        beginCellularGuide(executor: performPointSimulation)
                    }
                }
            } else {
                beginCellularGuide(executor: performPointSimulation)
            }
            return
        }

        Task { @MainActor in
            if await performPointSimulation() {
                presentRestoreGuideIfOffline()
            }
        }
    }

    private func simulateRoute() {
        guard pairingExists,
              let plan = routePlan,
              let firstCoordinate = routePlaybackSamples.first?.coordinate,
              !isBusy,
              !isRouteRunning else {
            return
        }

        // 注入导航模拟前,快照当前真实定位(供停止模拟后快速回位)
        if simulatedCoordinate == nil {
            lastRealLocation = headingProvider.userLocation ?? lastRealLocation
        }

        let samples = routePlaybackSamples
        let destinationTitle = routeEndSelection?.title ?? effectiveSelectedPlaceTitle

        let performRouteSimulation: @MainActor () async -> Bool = {
            guard await ensureLocationServiceConnected() else { return false }
            navigationSearchPin = nil
            let code = await executeLocationCommand(
                operation: { locationUpdateCode(for: firstCoordinate) },
                showErrorAlertOnFailure: true
            )
            guard code == 0 else { return false }
            simSession.startRouteSimulation(
                samples: samples,
                distance: plan.distance,
                duration: plan.expectedTravelTime,
                destinationTitle: destinationTitle
            )
            return true
        }

        if isCellularBlockingSimulation {
            if hasActiveSimulation {
                Task { @MainActor in
                    let code = await executeLocationCommand(
                        operation: { locationUpdateCode(for: firstCoordinate) },
                        showErrorAlertOnFailure: false
                    )
                    if code == 0 {
                        navigationSearchPin = nil
                        simSession.startRouteSimulation(
                            samples: samples,
                            distance: plan.distance,
                            duration: plan.expectedTravelTime,
                            destinationTitle: destinationTitle
                        )
                    } else {
                        beginCellularGuide(executor: performRouteSimulation)
                    }
                }
            } else {
                beginCellularGuide(executor: performRouteSimulation)
            }
            return
        }

        Task { @MainActor in
            if await performRouteSimulation() {
                presentRestoreGuideIfOffline()
            }
        }
    }

    private func beginCellularGuide(executor: @escaping @MainActor () async -> Bool) {
        cellularAutoResumeTask?.cancel()
        cellularAutoResumeTask = nil
        PendingCellularSimulationCoordinator.shared.registerPending(executor: executor)
        cellularGuidePhase = .waitingForOffline
        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
            showCellularGuide = true
        }
        // 趁蜂窝仍在连接时先预热回环 VPN，避免离线后无法启动隧道
        Task { @MainActor in
            _ = await builtInVPN.ensureConnected()
        }
    }

    private func scheduleCellularAutoResume(delayNanoseconds: UInt64 = 250_000_000) {
        cellularAutoResumeTask?.cancel()
        cellularAutoResumeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard !Task.isCancelled,
                  showCellularGuide,
                  cellularGuidePhase == .waitingForOffline,
                  !isCellularBlockingSimulation else {
                return
            }
            _ = await PendingCellularSimulationCoordinator.shared.executePendingIfNeeded()
        }
    }

    private func handleReturnFromCellularShortcut() {
        guard showCellularGuide, cellularGuidePhase == .waitingForOffline else { return }
        cellularAutoResumeTask?.cancel()
        cellularAutoResumeTask = Task { @MainActor in
            // 快捷指令已先关闭蜂窝并切回本 App，极速等待网络状态同步后立即写入（抢在 2 秒恢复前完成）
            for _ in 0..<16 where isCellularBlockingSimulation {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard !Task.isCancelled,
                  showCellularGuide,
                  cellularGuidePhase == .waitingForOffline,
                  !isCellularBlockingSimulation else {
                return
            }
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            _ = await PendingCellularSimulationCoordinator.shared.executePendingIfNeeded()
        }
    }

    private func handleCellularExecutionFinished(success: Bool) {
        if success {
            if isLikelyAirplaneMode {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                    cellularGuidePhase = .waitingForRestore
                    showCellularGuide = true
                }
            } else {
                simSession.reinforceCurrentPointSimulation(delay: 0.35)
                dismissCellularGuide()
            }
        } else {
            dismissCellularGuide()
        }
    }

    private func presentRestoreGuideIfOffline() {
        guard isLikelyAirplaneMode else { return }
        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
            cellularGuidePhase = .waitingForRestore
            showCellularGuide = true
        }
    }

    private func dismissCellularGuide() {
        cellularAutoResumeTask?.cancel()
        cellularAutoResumeTask = nil
        awaitingShortcutReturn = false
        PendingCellularSimulationCoordinator.shared.clearPending()
        withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
            showCellularGuide = false
        }
    }

    private func executeLocationCommand(
        operation: @escaping () -> Int32,
        showErrorAlertOnFailure: Bool
    ) async -> Int32 {
        isBusy = true
        let result: (code: Int32, lastError: NSError?) = await withCheckedContinuation { continuation in
            LocationSimulationCommandQueue.shared.async {
                let code = operation()
                let lastError = LocationSimulationDiagnosticsStore.lastError
                continuation.resume(returning: (code, lastError))
            }
        }
        isBusy = false

        if result.code != 0 && showErrorAlertOnFailure {
            let diagnosis = ConnectionDiagnostics.diagnoseLocationError(
                code: result.code,
                lastError: result.lastError
            )
            if diagnosis.suggestsMountDDI {
                MountingProgress.shared.mountIfNeeded(silentOnError: true)
            }
            alertSuggestsRepairing = diagnosis.suggestsRepairing
            alertTitle = diagnosis.title
            alertMessage = "\(diagnosis.message)\n（错误码：\(result.code)）"
            showAlert = true
        }
        return result.code
    }

    private func ensureLocationServiceConnected() async -> Bool {
        if BuiltInVPNManager.shared.isConnected {
            return true
        }

        if await BuiltInVPNManager.shared.checkLoopbackReachable() {
            return true
        }

        let status = await BuiltInVPNManager.shared.refreshStatus(probeLoopback: false)
        if status == .connected {
            return true
        }

        alertSuggestsRepairing = false
        alertTitle = "定位服务未连接"
        alertMessage = "虚拟定位服务当前未连接且回环不可达，请先在设置中连接定位服务或开启外部回环后再开始模拟。"
        showAlert = true
        return false
    }

    private func clear() {
        guard pairingExists, !isBusy else { return }
        routeLoadTask?.cancel()
        routeLoadTask = nil
        isLoadingRoute = false
        isManualRoute = false
        isDrawingManualRoute = false
        manualRoutePoints.removeAll()
        navigationSearchPin = nil
        isBusy = true

        Task { @MainActor in
            let result = await simSession.stopSimulation()
            isBusy = false
            if result.code == 0 {
                // lastStoppedCoordinateForRecenter 回调会在存在模拟点时触发回位；
                // 若此前无坐标，也确保回到蓝点。
                if result.clearedCoordinate == nil {
                    centerOnActualLocationAfterClearing(clearedSimulated: nil)
                }
            } else {
                alertSuggestsRepairing = false
                alertTitle = "清除失败"
                alertMessage = "无法清除模拟位置（错误 \(result.code)）。"
                showAlert = true
            }
        }
    }

    private func restoreActiveSimulationState() {
        guard let restored = simSession.restorePersistedStateIfNeeded(
            isCellularBlocking: isCellularBlockingSimulation
        ) else {
            return
        }

        let hadCoordinate = (coordinate != nil)
        coordinate = coordinate ?? restored.coordinate
        if !hadCoordinate || selectedPlaceTitle.isEmpty {
            if !restored.title.isEmpty {
                selectedPlaceTitle = restored.title
                selectedPlaceSubtitle = restored.subtitle
            } else {
                resolvePlaceName(for: restored.coordinate)
            }
        }
    }

    private func cancelRoutePlayback(resetMarker: Bool) {
        navigationSearchPin = nil
        simSession.cancelRouteOnly(resetMarker: resetMarker)
    }

    private func applySelection(
        _ coordinate: CLLocationCoordinate2D,
        title: String? = nil,
        subtitle: String? = nil,
        jumpCameraWhileNavigating: Bool = false
    ) {
        if isRouteRunning {
            guard jumpCameraWhileNavigating else { return }
            recenterState = .idle
            SystemCompassView.applyUserTrackingMode(.none)
            let pinTitle = (title?.isEmpty == false ? title! : String(format: "%.6f, %.6f", coordinate.latitude, coordinate.longitude))
            navigationSearchPin = NavigationSearchPin(title: pinTitle, coordinate: coordinate)
            centerMap(on: coordinate, duration: 0.45)
            return
        }
        navigationSearchPin = nil
        if hasRouteContext {
            resetRouteSelection()
        }
        isDrawingManualRoute = false
        manualRoutePoints.removeAll()
        self.coordinate = coordinate
        isSelectedCardCollapsed = false
        isRouteSectionExpanded = false

        if let title, !title.isEmpty {
            geocodeRequestID = UUID()
            selectedPlaceTitle = title
            selectedPlaceSubtitle = subtitle ?? ""
            isResolvingPlaceName = false
        } else {
            selectedPlaceTitle = ""
            selectedPlaceSubtitle = ""
            resolvePlaceName(for: coordinate)
        }
    }

    private func resolvePlaceName(for mapCoordinate: CLLocationCoordinate2D, preserveTitle: Bool = false) {
        let requestID = UUID()
        geocodeRequestID = requestID
        isResolvingPlaceName = true

        Task {
            // 优先使用高德原生 GCJ-02 逆地理编码，与国内 Apple 地图底图坐标系完全一致，避免 500 米偏差
            if let amapPlace = await AmapRouteService.reverseGeocode(coordinate: mapCoordinate) {
                await MainActor.run {
                    guard self.geocodeRequestID == requestID else { return }
                    self.isResolvingPlaceName = false
                    if !preserveTitle {
                        self.selectedPlaceTitle = amapPlace.title
                    }
                    self.selectedPlaceSubtitle = amapPlace.subtitle.isEmpty && preserveTitle
                        ? amapPlace.title
                        : amapPlace.subtitle
                    if self.isSelectedPointCurrentlySimulated {
                        self.simSession.updatePointTitle(self.selectedPlaceTitle, subtitle: self.selectedPlaceSubtitle)
                    }
                }
                return
            }

            // 海外坐标或离线时回退系统 CLGeocoder（直接使用地图坐标，不做反向偏移）
            let location = CLLocation(latitude: mapCoordinate.latitude, longitude: mapCoordinate.longitude)
            CLGeocoder().reverseGeocodeLocation(location) { placemarks, _ in
                DispatchQueue.main.async {
                    guard self.geocodeRequestID == requestID else { return }
                    self.isResolvingPlaceName = false
                    guard let placemark = placemarks?.first else { return }

                    let primaryName = placemark.name
                        ?? placemark.thoroughfare
                        ?? placemark.subLocality
                        ?? placemark.locality
                        ?? ""

                    var subtitleParts: [String] = []
                    if let locality = placemark.locality, !locality.isEmpty {
                        subtitleParts.append(locality)
                    }
                    if let subLocality = placemark.subLocality, !subLocality.isEmpty, subLocality != primaryName {
                        subtitleParts.append(subLocality)
                    }
                    if let thoroughfare = placemark.thoroughfare, !thoroughfare.isEmpty, thoroughfare != primaryName {
                        subtitleParts.append(thoroughfare)
                    }
                    if subtitleParts.isEmpty, let admin = placemark.administrativeArea, !admin.isEmpty, admin != primaryName {
                        subtitleParts.append(admin)
                    }

                    if !preserveTitle && !primaryName.isEmpty {
                        self.selectedPlaceTitle = primaryName
                    }
                    let joinedSubtitle = subtitleParts.joined(separator: " ")
                    self.selectedPlaceSubtitle = joinedSubtitle.isEmpty && preserveTitle
                        ? primaryName
                        : joinedSubtitle
                    if self.isSelectedPointCurrentlySimulated {
                        self.simSession.updatePointTitle(self.selectedPlaceTitle, subtitle: self.selectedPlaceSubtitle)
                    }
                }
            }
        }
    }

    private func previewRouteToSelectedLocation(_ destination: CLLocationCoordinate2D) {
        let destTitle = effectiveSelectedPlaceTitle
        let endSelection = RouteSearchSelection(title: destTitle, coordinate: destination)

        let startCoordinate: CLLocationCoordinate2D? = currentUserLocationForRoute
            ?? lastRealLocation.map { ChinaCoordinateConverter.wgs84ToGCJ02($0) }

        guard let startCoordinate else {
            // 尚未拿到当前定位，打开起终点选择页并预填终点
            routeEndSelection = endSelection
            showRouteSearch = true
            return
        }

        isManualRoute = false
        isDrawingManualRoute = false
        manualRoutePoints.removeAll()
        routeStartSelection = RouteSearchSelection(title: "当前位置", coordinate: startCoordinate)
        routeEndSelection = endSelection
        refreshRoute()
    }

    private func beginManualRouteDrawing(startingAt initialPoint: CLLocationCoordinate2D?) {
        if hasRouteContext {
            resetRouteSelection()
        }
        coordinate = nil
        isManualRoute = false
        isDrawingManualRoute = true
        if let initialPoint {
            manualRoutePoints = [initialPoint]
        } else {
            manualRoutePoints = []
        }
    }

    /// 给路线外接矩形增加四周与底部卡片留白，避免路线和起终点贴边或被卡片遮挡
    private func paddedRouteMapRect(for polyline: MKPolyline) -> MKMapRect {
        let rect = polyline.boundingMapRect
        let horizontalPad = max(rect.size.width * 0.22, 1800)
        let topPad = max(rect.size.height * 0.42, 2800)
        let bottomPad = max(rect.size.height * 0.72, 3200)
        return MKMapRect(
            x: rect.origin.x - horizontalPad,
            y: rect.origin.y - topPad,
            width: rect.size.width + horizontalPad * 2,
            height: rect.size.height + topPad + bottomPad
        )
    }

    private func finishManualRouteDrawing() {
        guard manualRoutePoints.count >= 2 else { return }
        let points = manualRoutePoints
        let displayCoordinates = sampledRouteCoordinates(
            from: points,
            targetDistance: RouteSimulationDefaults.pathSamplingDistance
        )
        guard displayCoordinates.count > 1 else { return }

        let totalDistance = manualRouteDistanceMeters
        let speed = selectedTravelMode.defaultSpeedMetersPerSecond
        let duration = totalDistance / max(speed, 0.5)
        let samples = buildPlaybackSamples(
            from: displayCoordinates,
            segmentSpeeds: [],
            fallbackSpeedMetersPerSecond: speed
        )

        isDrawingManualRoute = false
        isManualRoute = true
        routeStartSelection = RouteSearchSelection(title: "自定义起点", coordinate: points.first!)
        routeEndSelection = RouteSearchSelection(title: "自定义终点", coordinate: points.last!)
        routePlan = RouteSimulationPlan(
            displayCoordinates: displayCoordinates,
            distance: totalDistance,
            expectedTravelTime: duration
        )
        routePlaybackSamples = samples
        manualRoutePoints = points
        if let routePolyline {
            position = .rect(routePolyline.boundingMapRect)
        }
    }

    private func rebuildManualRouteSamplesForCurrentMode() {
        guard isManualRoute, let currentPlan = routePlan else { return }
        let speed = selectedTravelMode.defaultSpeedMetersPerSecond
        let duration = currentPlan.distance / max(speed, 0.5)
        routePlan = RouteSimulationPlan(
            displayCoordinates: currentPlan.displayCoordinates,
            distance: currentPlan.distance,
            expectedTravelTime: duration
        )
        routePlaybackSamples = buildPlaybackSamples(
            from: currentPlan.displayCoordinates,
            segmentSpeeds: [],
            fallbackSpeedMetersPerSecond: speed
        )
    }

    private func resetRouteSelection() {
        routeLoadTask?.cancel()
        routeLoadTask = nil
        routeRequestID = UUID()
        routePlan = nil
        routeStartSelection = nil
        routeEndSelection = nil
        routePlaybackSamples = []
        simSession.cancelRouteOnly(resetMarker: true)
        isLoadingRoute = false
        isManualRoute = false
        isDrawingManualRoute = false
        manualRoutePoints.removeAll()
    }

    private func refreshRoute() {
        guard !isRouteRunning else { return }
        routeLoadTask?.cancel()
        routePlan = nil
        routePlaybackSamples = []

        guard let routeStart = routeStartSelection?.coordinate,
              let routeEnd = routeEndSelection?.coordinate else {
            isLoadingRoute = false
            return
        }

        let requestID = UUID()
        let travelMode = selectedTravelMode
        routeRequestID = requestID
        isLoadingRoute = true

        routeLoadTask = Task {
            // 优先高德路径规划(支持步行/骑行/驾车):国内直连、GCJ-02 免转换
            do {
                let amapRoute = try await AmapRouteService.fetchRoute(from: routeStart, to: routeEnd, mode: travelMode)
                guard !Task.isCancelled else { return }

                let displayCoordinates = sampledRouteCoordinates(
                    from: amapRoute.coordinates,
                    targetDistance: RouteSimulationDefaults.pathSamplingDistance
                )
                guard displayCoordinates.count > 1 else {
                    throw NSError(
                        domain: "RouteSimulation",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "未返回有效\(travelMode.title)路线。"]
                    )
                }

                let fallbackSpeed: CLLocationSpeed
                let segmentSpeeds: [CLLocationSpeed]
                let expectedDuration: TimeInterval
                if travelMode == .driving {
                    fallbackSpeed = amapRoute.totalDuration > 0
                        ? amapRoute.totalDistance / amapRoute.totalDuration
                        : travelMode.defaultSpeedMetersPerSecond
                    segmentSpeeds = AmapRouteService.segmentSpeeds(
                        for: displayCoordinates,
                        rawPath: amapRoute.coordinates,
                        steps: amapRoute.steps
                    )
                    expectedDuration = amapRoute.totalDuration
                } else {
                    fallbackSpeed = travelMode.defaultSpeedMetersPerSecond
                    segmentSpeeds = []
                    expectedDuration = amapRoute.totalDuration > 0
                        ? amapRoute.totalDuration
                        : (amapRoute.totalDistance / max(fallbackSpeed, 0.5))
                }

                let playbackSamples = buildPlaybackSamples(
                    from: displayCoordinates,
                    segmentSpeeds: segmentSpeeds,
                    fallbackSpeedMetersPerSecond: fallbackSpeed
                )

                await MainActor.run {
                    guard routeRequestID == requestID else { return }
                    routePlan = RouteSimulationPlan(
                        displayCoordinates: displayCoordinates,
                        distance: amapRoute.totalDistance,
                        expectedTravelTime: expectedDuration
                    )
                    routePlaybackSamples = playbackSamples
                    isLoadingRoute = false
                    if let routePolyline {
                        position = .rect(paddedRouteMapRect(for: routePolyline))
                    }
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard routeRequestID == requestID else { return }
                    isLoadingRoute = false
                }
            } catch {
                // 高德失败时回退 Apple 路线
                await MainActor.run {
                    guard routeRequestID == requestID else { return }
                    loadRouteWithAppleFallback(start: routeStart, end: routeEnd, mode: travelMode, requestID: requestID)
                }
            }
        }
    }

    private func loadRouteWithAppleFallback(
        start routeStart: CLLocationCoordinate2D,
        end routeEnd: CLLocationCoordinate2D,
        mode travelMode: RouteTravelMode,
        requestID: UUID
    ) {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: routeStart))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: routeEnd))
        request.requestsAlternateRoutes = false
        request.transportType = travelMode.mkTransportType

        routeLoadTask = Task {
            do {
                let response = try await MKDirections(request: request).calculate()
                guard !Task.isCancelled else { return }
                guard let route = response.routes.first else {
                    throw NSError(
                        domain: "RouteSimulation",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "未返回有效\(travelMode.title)路线。"]
                    )
                }

                let displayCoordinates = sampledRouteCoordinates(
                    from: route.polyline.coordinateArray,
                    targetDistance: RouteSimulationDefaults.pathSamplingDistance
                )
                let fallbackSpeed = travelMode == .driving
                    ? (route.expectedTravelTime > 0 ? route.distance / route.expectedTravelTime : travelMode.defaultSpeedMetersPerSecond)
                    : travelMode.defaultSpeedMetersPerSecond
                let expectedDuration = travelMode == .driving
                    ? route.expectedTravelTime
                    : (route.distance / max(fallbackSpeed, 0.5))

                let routePlan = RouteSimulationPlan(
                    displayCoordinates: displayCoordinates,
                    distance: route.distance,
                    expectedTravelTime: expectedDuration
                )

                let immediateSamples = buildPlaybackSamples(
                    from: displayCoordinates,
                    segmentSpeeds: [],
                    fallbackSpeedMetersPerSecond: fallbackSpeed
                )

                await MainActor.run {
                    guard routeRequestID == requestID else { return }
                    self.routePlan = routePlan
                    self.routePlaybackSamples = immediateSamples
                    isLoadingRoute = false
                    if let routePolyline {
                        position = .rect(paddedRouteMapRect(for: routePolyline))
                    }
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard routeRequestID == requestID else { return }
                    isLoadingRoute = false
                }
            } catch {
                await MainActor.run {
                    guard routeRequestID == requestID else { return }
                    isLoadingRoute = false
                    alertTitle = "路线失败"
                    alertMessage = error.localizedDescription
                    showAlert = true
                }
            }
        }
    }

    private func locationUpdateCode(for coordinate: CLLocationCoordinate2D) -> Int32 {
        LocationSimulationSession.sendSingleLocationUpdate(
            coordinate: coordinate,
            deviceIP: deviceIP,
            pairingFilePath: pairingFilePath
        )
    }

#if targetEnvironment(simulator)
    private func applySimulatorScenarioIfNeeded() {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "-simScenario"), args.indices.contains(idx + 1) else { return }
        let scenario = args[idx + 1]

        // 确保模拟器存在占位配对文件，让所有就绪与模拟按钮处于可交互状态
        let pairingURL = PairingFileStore.prepareURL()
        if !FileManager.default.fileExists(atPath: pairingURL.path) {
            try? Data().write(to: pairingURL)
        }

        let sampleCoord = CLLocationCoordinate2D(latitude: 39.908722, longitude: 116.397499)

        switch scenario {
        case "restored":
            // 模拟退出重进且未保存旧 title：检验自动反地理编码出中文位置名称
            let defaults = UserDefaults.standard
            defaults.set(sampleCoord.latitude, forKey: "activeSimulationLatitude")
            defaults.set(sampleCoord.longitude, forKey: "activeSimulationLongitude")
            defaults.removeObject(forKey: "activeSimulationTitle")
            defaults.removeObject(forKey: "activeSimulationSubtitle")
            coordinate = nil
            selectedPlaceTitle = ""
            selectedPlaceSubtitle = ""
            restoreActiveSimulationState()
        case "searchKeyboard":
            applySelection(sampleCoord)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                searchFieldFocused = true
            }
        case "searchResults":
            applySelection(sampleCoord)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                searchFieldFocused = true
                searchText = "天安门"
                searchCompleter.update(query: "天安门")
            }
        case "routePreview":
            selectedTravelMode = .driving
            routeStartSelection = RouteSearchSelection(
                title: "当前位置",
                coordinate: CLLocationCoordinate2D(latitude: 39.9042, longitude: 116.4074)
            )
            routeEndSelection = RouteSearchSelection(
                title: "北京南站",
                coordinate: CLLocationCoordinate2D(latitude: 39.8651, longitude: 116.3785)
            )
            refreshRoute()
        case "navigatingSearch":
            selectedTravelMode = .driving
            routeStartSelection = RouteSearchSelection(
                title: "当前位置",
                coordinate: CLLocationCoordinate2D(latitude: 39.9042, longitude: 116.4074)
            )
            routeEndSelection = RouteSearchSelection(
                title: "北京南站",
                coordinate: CLLocationCoordinate2D(latitude: 39.8651, longitude: 116.3785)
            )
            refreshRoute()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                simulateRoute()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) {
                showAlert = false
                applySelection(
                    CLLocationCoordinate2D(latitude: 39.9929, longitude: 116.3965),
                    title: "国家体育场（鸟巢）",
                    subtitle: "北京市朝阳区国家体育场南路1号",
                    jumpCameraWhileNavigating: true
                )
            }
        default:
            break
        }
    }
#endif
}

private struct RouteSearchSheet: View {
    @Environment(\.dismiss) private var dismiss

    let initialStart: RouteSearchSelection?
    let initialEnd: RouteSearchSelection?
    let currentUserLocation: CLLocationCoordinate2D?
    let bookmarks: [LocationBookmark]
    let onApply: (RouteSearchSelection, RouteSearchSelection) -> Void

    @StateObject private var startCompleter = LocationSearchCompleter()
    @StateObject private var endCompleter = LocationSearchCompleter()
    @State private var startQuery: String
    @State private var endQuery: String
    @State private var startSelection: RouteSearchSelection?
    @State private var endSelection: RouteSearchSelection?
    @State private var isResolvingStartAddress = false
    @State private var isResolvingEndAddress = false
    @State private var startAddressRequestID = UUID()
    @State private var endAddressRequestID = UUID()
    @State private var isResolvingSelection = false
    @State private var errorMessage: String?
    @FocusState private var focusedField: RouteSearchField?
    @State private var lastFocusedField: RouteSearchField = .start
    @State private var isEditingKeyboard = true
    @State private var pendingFocusRequestID = UUID()
    @State private var showBookmarkPicker = false

    init(
        initialStart: RouteSearchSelection?,
        initialEnd: RouteSearchSelection?,
        currentUserLocation: CLLocationCoordinate2D? = nil,
        bookmarks: [LocationBookmark] = [],
        onApply: @escaping (RouteSearchSelection, RouteSearchSelection) -> Void
    ) {
        self.initialStart = initialStart
        self.initialEnd = initialEnd
        self.currentUserLocation = currentUserLocation
        self.bookmarks = bookmarks
        self.onApply = onApply
        _startQuery = State(initialValue: initialStart?.title ?? "")
        _endQuery = State(initialValue: initialEnd?.title ?? "")
        _startSelection = State(initialValue: initialStart)
        _endSelection = State(initialValue: initialEnd)
    }

    private var activeResults: [MKLocalSearchCompletion] {
        // 焦点为空(键盘收起)时返回最后聚焦输入框的结果,避免结果丢失
        let field = focusedField ?? lastFocusedField
        switch field {
        case .start:
            return startCompleter.results
        case .end:
            return endCompleter.results
        }
    }

    private var canApply: Bool {
        startSelection != nil && endSelection != nil && !isResolvingSelection
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                // 上方固定输入区：起点与终点始终固定，不随下方搜索结果一起滑动
                VStack(alignment: .leading, spacing: 14) {
                    routeField(
                        title: "起点",
                        icon: "circle.fill",
                        tint: .green,
                        text: $startQuery,
                        selection: startSelection,
                        field: .start,
                        showsCurrentLocationButton: true
                    )

                    routeField(
                        title: "终点",
                        icon: "flag.checkered.circle.fill",
                        tint: .red,
                        text: $endQuery,
                        selection: endSelection,
                        field: .end,
                        showsBookmarkButton: true
                    )

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 10)

                Divider()
                    .opacity(activeResults.isEmpty ? 0 : 0.45)

                // 下方唯一滚动区：搜索结果独立上下滑动，避免嵌套 ScrollView 抢手势
                ScrollView {
                    if isResolvingSelection {
                        HStack {
                            ProgressView("正在解析位置…")
                                .font(.footnote)
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    } else if !activeResults.isEmpty {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(activeResults.enumerated()), id: \.offset) { index, result in
                                Button {
                                    resolve(result)
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(result.title)
                                            .font(.subheadline)
                                            .foregroundStyle(.primary)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        if !result.subtitle.isEmpty {
                                            Text(result.subtitle)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                    }
                                    .padding(.vertical, 10)
                                    .padding(.horizontal, 16)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if index < activeResults.count - 1 {
                                    Divider()
                                        .padding(.leading, 16)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    } else {
                        Text("搜索起点和终点来生成路线。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle("模拟导航")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("使用路线") {
                        guard let startSelection, let endSelection else { return }
                        onApply(startSelection, endSelection)
                        dismiss()
                    }
                    .disabled(!canApply)
                }
            }
        }
        // 通过 UIKit 原生单一稳定 Detent + animateChanges { invalidateDetents() } 平滑过渡高度，
        // 避免 SwiftUI 替换 detent ID 引发闪跳，同时不改动任何内部行距样式
        .background(RouteSheetDetentBinder(height: currentSheetHeight))
        .sheet(isPresented: $showBookmarkPicker) {
            bookmarkPickerSheet
        }
        .onChange(of: focusedField) { _, newValue in
            if let newValue {
                lastFocusedField = newValue
                isEditingKeyboard = true
            } else {
                isEditingKeyboard = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            pendingFocusRequestID = UUID()
            isEditingKeyboard = false
            if focusedField != nil {
                focusedField = nil
            }
        }
        .onAppear {
            if let start = startSelection, (start.address?.isEmpty ?? true) {
                resolveAddress(for: start.coordinate, field: .start)
            }
            if let end = endSelection, (end.address?.isEmpty ?? true) {
                resolveAddress(for: end.coordinate, field: .end)
            }
            if startSelection == nil {
                isEditingKeyboard = true
                focusedField = .start
            } else if endSelection == nil {
                isEditingKeyboard = true
                focusedField = .end
            } else {
                isEditingKeyboard = false
            }
        }
    }

    /// 键盘弹出态高度（约 345~356pt）：压低至顶部「就绪」检测胶囊下方，不遮挡胶囊、不撞顶变实心
    private var keyboardSheetHeight: CGFloat {
        let screenHeight = UIScreen.main.bounds.height
        return min(max(screenHeight * 0.37, 330), 356)
    }

    /// 收起键盘浏览态高度（约 540~575pt）：保持原始行距与样式不变，自然展示约 6 条搜索结果
    private var browsingSheetHeight: CGFloat {
        let screenHeight = UIScreen.main.bounds.height
        return min(max(screenHeight * 0.60, 520), 575)
    }

    private var currentSheetHeight: CGFloat {
        if isEditingKeyboard || activeResults.isEmpty {
            return keyboardSheetHeight
        }
        return browsingSheetHeight
    }

    private var needsPreFocusShrink: Bool {
        !isEditingKeyboard && !activeResults.isEmpty
    }

    private func focusFieldSafely(_ field: RouteSearchField, forceShrinkDelay: Bool = false) {
        let wasExpanded = forceShrinkDelay || (!isEditingKeyboard && !activeResults.isEmpty)
        lastFocusedField = field
        isEditingKeyboard = true
        let requestID = UUID()
        pendingFocusRequestID = requestID
        if wasExpanded {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) {
                guard pendingFocusRequestID == requestID, isEditingKeyboard else { return }
                focusedField = field
            }
        } else {
            focusedField = field
        }
    }

    private func routeField(
        title: String,
        icon: String,
        tint: Color,
        text: Binding<String>,
        selection: RouteSearchSelection?,
        field: RouteSearchField,
        showsCurrentLocationButton: Bool = false,
        showsBookmarkButton: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: icon)
                        .foregroundStyle(tint)

                    TextField(title, text: text)
                        .textInputAutocapitalization(.words)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: field)
                        .submitLabel(field == .start ? .next : .done)
                        .allowsHitTesting(!needsPreFocusShrink)
                        .onChange(of: text.wrappedValue) { _, newValue in
                            errorMessage = nil
                            update(query: newValue, for: field)
                        }
                        .onSubmit {
                            if field == .start {
                                focusedField = .end
                            } else {
                                focusedField = nil
                            }
                        }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    if needsPreFocusShrink {
                        focusFieldSafely(field)
                    }
                }

                if showsCurrentLocationButton {
                    Button {
                        useCurrentLocationForStart()
                    } label: {
                        Image(systemName: "location.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.blue)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(Color.blue.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("使用当前定位")
                }

                if showsBookmarkButton {
                    Button {
                        pendingFocusRequestID = UUID()
                        isEditingKeyboard = false
                        focusedField = nil
                        showBookmarkPicker = true
                    } label: {
                        Image(systemName: "bookmark.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.blue)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(Color.blue.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("选择收藏地址")
                }
            }
            .padding(.horizontal, 2)
            .padding(.vertical, 4)

            let resolvingThisField = (field == .start ? isResolvingStartAddress : isResolvingEndAddress)
            if let selection {
                if let address = selection.address, !address.isEmpty {
                    Text(address)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if resolvingThisField {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("正在获取地址…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func useCurrentLocationForStart() {
        guard let location = currentUserLocation else {
            errorMessage = "暂时无法获取当前定位，请检查定位权限。"
            return
        }
        let wasExpanded = !isEditingKeyboard && !activeResults.isEmpty
        startQuery = "当前位置"
        startSelection = RouteSearchSelection(title: "当前位置", coordinate: location, address: nil)
        startCompleter.results = []
        errorMessage = nil
        resolveAddress(for: location, field: .start)
        focusFieldSafely(.end, forceShrinkDelay: wasExpanded)
    }

    private func applyBookmarkAsEnd(_ bookmark: LocationBookmark) {
        let cachedAddress = bookmark.address?.trimmingCharacters(in: .whitespacesAndNewlines)
        endQuery = bookmark.name
        endSelection = RouteSearchSelection(
            title: bookmark.name,
            coordinate: bookmark.coordinate,
            address: (cachedAddress?.isEmpty == false) ? cachedAddress : nil
        )
        endCompleter.results = []
        errorMessage = nil
        showBookmarkPicker = false
        focusedField = nil
        if cachedAddress?.isEmpty ?? true {
            resolveAddress(for: bookmark.coordinate, field: .end)
        }
    }

    private func resolveAddress(for coordinate: CLLocationCoordinate2D, field: RouteSearchField) {
        let requestID = UUID()
        if field == .start {
            startAddressRequestID = requestID
            isResolvingStartAddress = true
        } else {
            endAddressRequestID = requestID
            isResolvingEndAddress = true
        }

        Task {
            let resolvedText = await resolveHumanReadableAddress(for: coordinate)

            await MainActor.run {
                if field == .start {
                    guard startAddressRequestID == requestID else { return }
                    isResolvingStartAddress = false
                    if var current = startSelection, let resolvedText, !resolvedText.isEmpty {
                        current.address = resolvedText
                        startSelection = current
                    }
                } else {
                    guard endAddressRequestID == requestID else { return }
                    isResolvingEndAddress = false
                    if var current = endSelection, let resolvedText, !resolvedText.isEmpty {
                        current.address = resolvedText
                        endSelection = current
                    }
                }
            }
        }
    }

    private var bookmarkPickerSheet: some View {
        NavigationStack {
            Group {
                if bookmarks.isEmpty {
                    ContentUnavailableView(
                        "暂无收藏",
                        systemImage: "bookmark.slash",
                        description: Text("请先在位置页添加收藏。")
                    )
                } else {
                    List(bookmarks) { bookmark in
                        Button {
                            applyBookmarkAsEnd(bookmark)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(bookmark.name)
                                    .foregroundStyle(.primary)
                                if let address = bookmark.address, !address.isEmpty {
                                    Text(address)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                    .listStyle(.insetGrouped)
                    .contentMargins(.top, 4, for: .scrollContent)
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("选择收藏地址")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        showBookmarkPicker = false
                    }
                }
            }
        }
        .presentationDetents([.height(bookmarkPickerHeight)])
        .presentationDragIndicator(.visible)
    }

    private var bookmarkPickerHeight: CGFloat {
        let rowHeight: CGFloat = 60
        let headerHeight: CGFloat = 84
        let maxHeight = availableScreenHeight() * 0.92
        let contentHeight = bookmarks.isEmpty
            ? 220
            : CGFloat(bookmarks.count) * rowHeight + headerHeight
        return min(contentHeight, maxHeight)
    }

    private func update(query: String, for field: RouteSearchField) {
        switch field {
        case .start:
            // 文本与已选条目一致时(程序设置如收藏/当前定位)不触发搜索
            if query != startSelection?.title {
                startSelection = nil
                startCompleter.update(query: query)
            }
        case .end:
            if query != endSelection?.title {
                endSelection = nil
                endCompleter.update(query: query)
            }
        }
    }

    private func resolve(_ completion: MKLocalSearchCompletion) {
        let field = focusedField ?? lastFocusedField
        let request = MKLocalSearch.Request(completion: completion)
        isResolvingSelection = true
        errorMessage = nil

        MKLocalSearch(request: request).start { response, error in
            DispatchQueue.main.async {
                isResolvingSelection = false

                guard let item = response?.mapItems.first else {
                    errorMessage = error?.localizedDescription ?? "无法解析该位置。"
                    return
                }

                let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let title = name.isEmpty ? completion.title : name
                let subtitleText = completion.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
                let fallbackAddress = item.placemark.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let resolvedAddress = !subtitleText.isEmpty ? subtitleText : (fallbackAddress.isEmpty ? nil : fallbackAddress)
                let selection = RouteSearchSelection(
                    title: title,
                    coordinate: item.placemark.coordinate,
                    address: resolvedAddress
                )

                switch field {
                case .start:
                    let wasExpanded = !isEditingKeyboard && !activeResults.isEmpty
                    isResolvingStartAddress = false
                    startSelection = selection
                    startQuery = title
                    startCompleter.results = []
                    focusFieldSafely(.end, forceShrinkDelay: wasExpanded)
                case .end:
                    isResolvingEndAddress = false
                    endSelection = selection
                    endQuery = title
                    endCompleter.results = []
                    isEditingKeyboard = false
                    focusedField = nil
                }
            }
        }
    }
}

/// 绑定原生 UISheetPresentationController 的单一稳定自定义 Detent，
/// 高度变化时走系统 `animateChanges { invalidateDetents() }` 弹簧过渡，不重建 detent 也不闪跳。
private struct RouteSheetDetentBinder: UIViewControllerRepresentable {
    let height: CGFloat

    func makeUIViewController(context: Context) -> RouteSheetDetentHostController {
        RouteSheetDetentHostController(initialHeight: height)
    }

    func updateUIViewController(_ uiViewController: RouteSheetDetentHostController, context: Context) {
        uiViewController.applyHeight(height)
    }
}

private final class RouteSheetDetentHostController: UIViewController {
    private final class HeightBox {
        var height: CGFloat
        init(_ height: CGFloat) { self.height = height }
    }

    private let heightBox: HeightBox
    private let detentID = UISheetPresentationController.Detent.Identifier("stikdebug.routeSearch")

    init(initialHeight: CGFloat) {
        self.heightBox = HeightBox(initialHeight)
        super.init(nibName: nil, bundle: nil)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        installDetentIfNeeded()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        installDetentIfNeeded()
    }

    func applyHeight(_ newHeight: CGFloat) {
        let changed = abs(heightBox.height - newHeight) > 0.5
        heightBox.height = newHeight
        guard let sheet = findSheetPresentationController() else { return }
        if sheet.detents.count != 1 || sheet.detents.first?.identifier != detentID {
            installDetentIfNeeded()
        } else if changed {
            sheet.animateChanges {
                sheet.invalidateDetents()
            }
        }
    }

    private func installDetentIfNeeded() {
        guard let sheet = findSheetPresentationController() else { return }
        sheet.prefersGrabberVisible = true
        let alreadyInstalled = sheet.detents.count == 1 && sheet.detents.first?.identifier == detentID
        if !alreadyInstalled {
            let box = heightBox
            let detent = UISheetPresentationController.Detent.custom(identifier: detentID) { _ in
                box.height
            }
            sheet.detents = [detent]
            sheet.selectedDetentIdentifier = detentID
        }
    }

    private func findSheetPresentationController() -> UISheetPresentationController? {
        var current: UIViewController? = self
        while let vc = current {
            if let sheet = vc.sheetPresentationController {
                return sheet
            }
            current = vc.parent
        }
        return nil
    }
}

// MARK: - Bookmarks Sheet

struct BookmarksView: View {
    @Binding var bookmarks: [LocationBookmark]
    let onSelect: (LocationBookmark) -> Void
    let onDelete: (IndexSet) -> Void

    @State private var bookmarkPendingEdit: LocationBookmark?
    @State private var nameText = ""

    private var isEditorPresented: Binding<Bool> {
        Binding(
            get: { bookmarkPendingEdit != nil },
            set: { if !$0 { bookmarkPendingEdit = nil } }
        )
    }

    var body: some View {
        NavigationStack {
            Group {
                if bookmarks.isEmpty {
                    ContentUnavailableView(
                        "暂无收藏",
                        systemImage: "bookmark.slash",
                        description: Text("在地图上放置标记，然后点击收藏图标保存位置。")
                    )
                } else {
                    List {
                        ForEach(bookmarks) { bookmark in
                            Button {
                                onSelect(bookmark)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bookmark.name)
                                        .foregroundStyle(.primary)
                                    if let address = bookmark.address, !address.isEmpty {
                                        Text(address)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    } else {
                                        Text("正在获取地址…")
                                            .font(.caption)
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    if let index = bookmarks.firstIndex(where: { $0.id == bookmark.id }) {
                                        onDelete(IndexSet(integer: index))
                                    }
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }

                                Button {
                                    beginEdit(bookmark)
                                } label: {
                                    Label("编辑", systemImage: "pencil")
                                }
                                .tint(.blue)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .contentMargins(.top, 4, for: .scrollContent)
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("收藏")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                let missing = bookmarks.filter { ($0.address?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
                for item in missing {
                    guard let resolved = await resolveHumanReadableAddress(for: item.coordinate),
                          !resolved.isEmpty else { continue }
                    await MainActor.run {
                        if let idx = bookmarks.firstIndex(where: { $0.id == item.id }),
                           (bookmarks[idx].address?.isEmpty ?? true) {
                            bookmarks[idx].address = resolved
                        }
                    }
                }
            }
            .alert("编辑收藏", isPresented: isEditorPresented) {
                TextField("地址名称", text: $nameText)
                Button("保存") { saveEdit() }
                Button("取消", role: .cancel) { bookmarkPendingEdit = nil }
            }
        }
    }

    private func beginEdit(_ bookmark: LocationBookmark) {
        nameText = bookmark.name
        bookmarkPendingEdit = bookmark
    }

    private func saveEdit() {
        defer { bookmarkPendingEdit = nil }
        guard let target = bookmarkPendingEdit,
              let index = bookmarks.firstIndex(where: { $0.id == target.id }) else { return }
        let trimmed = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
        bookmarks[index].name = trimmed.isEmpty ? target.name : trimmed
    }
}
