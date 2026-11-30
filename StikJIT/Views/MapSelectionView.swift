//
//  MapSelectionView.swift
//  StikJIT
//
//  Created by Stephen on 11/3/25.
//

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

private final class ResendFailureCounter {
    var count = 0
    var reconnectInProgress = false
}

private struct RouteSearchSelection {
    let title: String
    let coordinate: CLLocationCoordinate2D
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

private struct RoutePlaybackSample {
    let coordinate: CLLocationCoordinate2D
    let delayFromPrevious: TimeInterval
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

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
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

    func requestCurrentLocation(completion: @escaping (CLLocation?) -> Void) {
        self.completion?(nil)
        self.completion = completion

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

    override init() {
        super.init()
        manager.delegate = self
        manager.headingOrientation = .portrait
    }

    func start() {
        manager.startUpdatingHeading()
        manager.startUpdatingLocation()
    }

    func stop() {
        manager.stopUpdatingHeading()
        manager.stopUpdatingLocation()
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
    // followWithHeading 时系统自动绘制蓝色朝向扇形
    static func applyUserTrackingMode(_ mode: MKUserTrackingMode) {
        guard let mapView = findMapViewInApp() else { return }
        if mapView.userTrackingMode != mode {
            mapView.userTrackingMode = mode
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
    // Serial queue: the location simulation helpers share process-wide state, so
    // serialising all calls avoids handle lifetime races.
    private static let locationQueue = DispatchQueue(label: "com.stik.location-sim",
                                                     qos: .userInitiated)
    private static let activeSimulationLatitudeKey = "activeSimulationLatitude"
    private static let activeSimulationLongitudeKey = "activeSimulationLongitude"
    private static let activeSimulationTitleKey = "activeSimulationTitle"
    private static let activeSimulationSubtitleKey = "activeSimulationSubtitle"

    @Binding var showBookmarks: Bool
    @Binding var showRouteSearch: Bool
    @Binding var searchRequested: Bool

    init(
        showBookmarks: Binding<Bool>,
        showRouteSearch: Binding<Bool>,
        searchRequested: Binding<Bool> = .constant(false)
    ) {
        _showBookmarks = showBookmarks
        _showRouteSearch = showRouteSearch
        _searchRequested = searchRequested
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

    @State private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    @State private var resendTimer: Timer?
    @State private var routeLoadTask: Task<Void, Never>?
    @State private var routePlaybackTask: Task<Void, Never>?
    @State private var isBusy = false
    @State private var isLoadingRoute = false
    @State private var showAlert = false
    @State private var showCellularNetworkWarning = false
    @State private var alertTitle = ""
    @State private var alertMessage = ""

    @State private var searchText = ""
    @StateObject private var searchCompleter = LocationSearchCompleter()
    @StateObject private var currentLocationProvider = CurrentLocationProvider()
    @StateObject private var networkPathObserver = NetworkPathObserver()
    @StateObject private var builtInVPN = BuiltInVPNManager.shared
    @State private var routeStartSelection: RouteSearchSelection?
    @State private var routeEndSelection: RouteSearchSelection?
    @State private var routePlan: RouteSimulationPlan?
    @State private var routePlaybackSamples: [RoutePlaybackSample] = []
    @State private var routePlaybackCoordinate: CLLocationCoordinate2D?
    @State private var simulatedCoordinate: CLLocationCoordinate2D?
    @State private var routeRequestID = UUID()

    // Roam 风格选点卡片、多模式路线、手绘路线与就绪状态
    @State private var selectedPlaceTitle = ""
    @State private var selectedPlaceSubtitle = ""
    @State private var isResolvingPlaceName = false
    @State private var geocodeRequestID = UUID()
    @State private var isSelectedCardCollapsed = false
    @State private var isRouteSectionExpanded = false
    @State private var clearedSimulatedCoordinateForFilter: CLLocationCoordinate2D?
    @State private var selectedTravelMode: RouteTravelMode = .walking
    @State private var isDrawingManualRoute = false
    @State private var manualRoutePoints: [CLLocationCoordinate2D] = []
    @State private var isManualRoute = false
    @State private var isRoutePaused = false
    @State private var showReadinessSheet = false
    @State private var isRefreshingReadiness = false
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
        FileManager.default.fileExists(atPath: pairingFilePath)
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
        if isRefreshingReadiness || builtInVPN.status == .connecting || builtInVPN.status == .reasserting {
            return .checking
        }
        if builtInVPN.isServiceConnected {
            return .ready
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
        selectedPlaceTitle.isEmpty ? selectedCoordinateText : selectedPlaceTitle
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

    private var hasActiveSimulation: Bool {
        simulatedCoordinate != nil || routePlaybackTask != nil
    }

    private var isRouteRunning: Bool {
        routePlaybackTask != nil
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

    private var searchToolbarWidth: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let width = activeScene?.windows.first(where: \.isKeyWindow)?.bounds.width
            ?? activeScene?.windows.first?.bounds.width
            ?? 390
        return max(width - 32, 220)
    }

    /// 顶部搜索栏底边在物理屏幕上的固定纵坐标（状态栏安全区 + 内联导航栏高度），
    /// 键盘弹出时不会像 SwiftUI 导航栏内容区那样发生 27pt 安全区收窄。
    private var topToolbarBottomOffset: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let keyWindow = activeScene?.windows.first(where: \.isKeyWindow) ?? activeScene?.windows.first
        let statusBarTop = keyWindow?.safeAreaInsets.top ?? 59
        let isLandscape = (keyWindow?.bounds.width ?? 0) > (keyWindow?.bounds.height ?? 1)
        let navBarHeight: CGFloat = isLandscape ? 32 : 44
        return statusBarTop + navBarHeight
    }

    private var cellularNetworkWarningOverlay: some View {
        ZStack {
            Color.black.opacity(0.42)
                .ignoresSafeArea()

            VStack(spacing: 18) {
                ZStack {
                    Circle()
                        .fill(.orange.opacity(0.18))
                        .frame(width: 78, height: 78)
                    Image(systemName: "antenna.radiowaves.left.and.right.slash")
                        .font(.system(size: 36, weight: .bold))
                        .foregroundStyle(.orange)
                }

                Text("当前网络不可修改位置")
                    .font(.title3.bold())
                    .multilineTextAlignment(.center)

                Text("移动数据下使用位置模拟需要先开启飞行模式，位置修改完毕后关闭飞行模式即可。")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(4)

                Button {
                    showCellularNetworkWarning = false
                } label: {
                    Text("我知道了")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }
            .padding(24)
            .frame(maxWidth: 340)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(.orange.opacity(0.35), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.28), radius: 28, x: 0, y: 12)
            .padding(.horizontal, 24)
        }
    }

    var body: some View {
        mapStack
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                searchToolbar
            }
            .alert(alertTitle, isPresented: $showAlert) {
                Button("确定", role: .cancel) { }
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
            .fullScreenCover(isPresented: $showCellularNetworkWarning) {
                cellularNetworkWarningOverlay
                    .presentationBackground(.clear)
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
            .onAppear {
                loadBookmarks()
                restoreActiveSimulationState()
                headingProvider.start()
                refreshReadinessStatus()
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
                }
            }
            .onDisappear {
                headingProvider.stop()
                routeLoadTask?.cancel()
                routeLoadTask = nil
                if isRouteRunning {
                    cancelRoutePlayback(resetMarker: false)
                }
                if backgroundTaskID != .invalid {
                    BackgroundLocationManager.shared.requestStop()
                }
                endBackgroundTask()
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
                        // 刚停止模拟:GPS 重新定位到的新真实位置到达后,自动补正地图并居中蓝点
                        if isPendingRealLocationRecenter {
                            isPendingRealLocationRecenter = false
                            clearedSimulatedCoordinateForFilter = nil
                            recenterToBlueDot(at: gcjLocation, duration: 0.45)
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

            // 顶部就绪/模拟中胶囊（全屏层锚定在搜索框底边下方 18pt，键盘弹出 0px 位移）
            ReadinessStatusPill(state: readinessState) {
                playButtonHaptic()
                showReadinessSheet = true
            }
            .padding(.leading, 16)
            .padding(.top, topToolbarBottomOffset + 18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .ignoresSafeArea()
            .opacity(isSearchOverlayVisible ? 0.15 : 1)
            .allowsHitTesting(!isSearchOverlayVisible)
            .zIndex(2)

            // 顶层：搜索结果浮层（锚定搜索框底边下方 12pt，压在胶囊上方并避让键盘）
            if isSearchOverlayVisible {
                GeometryReader { geo in
                    let topOffset = topToolbarBottomOffset + 12
                    let usableHeight = max(geo.size.height - topOffset - mapKeyboardHeight - 16, 180)
                    searchResultsOverlay(maxAvailableHeight: usableHeight)
                        .padding(.top, topOffset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .ignoresSafeArea()
                .zIndex(20)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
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

    private var searchToolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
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
            }
            .padding(.horizontal, 14)
            .frame(width: searchToolbarWidth, height: 38)
            .modifier(GlassPillButtonModifier())
            .onChange(of: searchText) { _, newValue in
                searchCompleter.update(query: newValue)
            }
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
            applySelection(
                bookmark.coordinate,
                title: bookmark.name,
                subtitle: String(format: "%.6f, %.6f", bookmark.latitude, bookmark.longitude),
                jumpCameraWhileNavigating: true
            )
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
                NotificationCenter.default.post(name: NSNotification.Name("ShowPairingFilePicker"), object: nil)
            }
        )
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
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
        let headerHeight: CGFloat = 120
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
    }

    private func saveBookmarks() {
        if let data = try? JSONEncoder().encode(bookmarks) {
            UserDefaults.standard.set(data, forKey: "locationBookmarks")
        }
    }

    private func addBookmark() {
        guard let coord = coordinate else { return }
        let name = newBookmarkName.trimmingCharacters(in: .whitespacesAndNewlines)
        let bookmark = LocationBookmark(
            name: name.isEmpty ? String(format: "%.4f, %.4f", coord.latitude, coord.longitude) : name,
            latitude: coord.latitude,
            longitude: coord.longitude
        )
        bookmarks.append(bookmark)
        saveBookmarks()
        newBookmarkName = ""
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

    private func recenterToBlueDot(at gcjCoordinate: CLLocationCoordinate2D?, duration: TimeInterval) {
        if let gcjCoordinate {
            centerMap(on: gcjCoordinate, duration: duration)
        }
        let followDelay = gcjCoordinate == nil ? 0.05 : max(duration, 0.35)
        DispatchQueue.main.asyncAfter(deadline: .now() + followDelay) {
            guard self.simulatedCoordinate == nil, self.coordinate == nil, !self.hasRouteContext else { return }
            withAnimation(.easeInOut(duration: 0.35)) {
                self.position = .userLocation(fallback: .automatic)
            }
            SystemCompassView.applyUserTrackingMode(.follow)
            self.recenterState = .centered
        }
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
        isRoutePaused = false
        routePlaybackCoordinate = nil
        routePlan = nil
        routeStartSelection = nil
        routeEndSelection = nil
        routePlaybackSamples = []
        clearedSimulatedCoordinateForFilter = clearedSimulated

        // 等待真实定位到达后自动补正(模拟期间移动过的情况)
        isPendingRealLocationRecenter = true

        if let real = lastRealLocation {
            // 有缓存:立即动画跳到缓存的真实位置，并随后切换为系统蓝点居中跟随
            recenterToBlueDot(at: ChinaCoordinateConverter.wgs84ToGCJ02(real), duration: 0.35)
        } else {
            // 无缓存:先强制触发一次区域微调再切蓝点跟随，避免 position 相同被 SwiftUI 忽略
            recenterToBlueDot(at: nil, duration: 0.35)
        }

        // 主动发送一次性定位请求(requestLocation),强制 GPS 尽快出真实位置;
        // 结果到达后自动补正地图到蓝点所在位置(过滤旧模拟坐标残留并自动重试)
        requestRealLocationWithRetry()
    }

    private func requestRealLocationWithRetry(attempt: Int = 0) {
        currentLocationProvider.requestCurrentLocation { location in
            guard let location else {
                // GPS 尚未就绪,稍后重试
                if attempt < 3 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        self.requestRealLocationWithRetry(attempt: attempt + 1)
                    }
                }
                return
            }

            let gcjCoord = ChinaCoordinateConverter.wgs84ToGCJ02(location.coordinate)
            // 如果刚停止模拟且系统仍吐出旧的模拟坐标缓存，延后重试等待真实 GPS 刷新
            if self.isPendingRealLocationRecenter,
               self.isStaleClearedSimulationLocation(gcjCoord),
               attempt < 3 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    self.requestRealLocationWithRetry(attempt: attempt + 1)
                }
                return
            }

            lastRealLocation = location.coordinate
            guard isPendingRealLocationRecenter else { return }
            isPendingRealLocationRecenter = false
            clearedSimulatedCoordinateForFilter = nil
            recenterToBlueDot(at: gcjCoord, duration: 0.45)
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
            Text("点击地图选择位置或开启路线规划")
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
                        copyText = "\(selectedPlaceTitle)（\(selectedPlaceSubtitle)） \(selectedCoordinateText)"
                    } else if !selectedPlaceTitle.isEmpty {
                        copyText = "\(selectedPlaceTitle) \(selectedCoordinateText)"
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
                isRoutePaused.toggle()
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
        guard canStartSimulationOnCurrentNetwork() else { return }

        // 注入模拟位置前,快照当前真实定位(供停止模拟后快速回位)
        if simulatedCoordinate == nil {
            lastRealLocation = headingProvider.userLocation ?? lastRealLocation
        }

        Task { @MainActor in
            guard await ensureLocationServiceConnected() else { return }
            runLocationCommand(
                errorTitle: "模拟失败",
                errorMessage: { code in
                    "无法模拟位置（错误 \(code)）。请确认设备已连接且 DDI 已挂载。"
                },
                operation: { locationUpdateCode(for: coord) }
            ) {
                routePlaybackCoordinate = nil
                beginBackgroundTask()
                startResendLoop(with: coord)
                BackgroundLocationManager.shared.requestStart()
                showAirplaneModeSuccessIfNeeded()
            }
        }
    }

    private func simulateRoute() {
        guard pairingExists,
              routePlan != nil,
              let firstCoordinate = routePlaybackSamples.first?.coordinate,
              !isBusy,
              !isRouteRunning else {
            return
        }
        guard canStartSimulationOnCurrentNetwork() else { return }

        // 注入导航模拟前,快照当前真实定位(供停止模拟后快速回位)
        if simulatedCoordinate == nil {
            lastRealLocation = headingProvider.userLocation ?? lastRealLocation
        }

        Task { @MainActor in
            guard await ensureLocationServiceConnected() else { return }
            stopResendLoop()
            cancelRoutePlayback(resetMarker: false)
            runLocationCommand(
                errorTitle: "路线模拟失败",
                errorMessage: { code in
                    "无法开始路线模拟（错误 \(code)）。请确认设备已连接且虚拟定位服务正在运行。"
                },
                operation: { locationUpdateCode(for: firstCoordinate) }
            ) {
                beginBackgroundTask()
                BackgroundLocationManager.shared.requestStart()
                simulatedCoordinate = firstCoordinate
                persistActiveSimulation(firstCoordinate)
                routePlaybackCoordinate = firstCoordinate
                startRoutePlayback()
                showAirplaneModeSuccessIfNeeded()
            }
        }
    }

    private func showAirplaneModeSuccessIfNeeded() {
        guard isLikelyAirplaneMode else { return }
        alertTitle = "定位修改成功"
        alertMessage = "已成功修改定位，请关闭飞行模式。"
        showAlert = true
    }

    private func canStartSimulationOnCurrentNetwork() -> Bool {
        guard !isCellularBlockingSimulation else {
            showCellularNetworkWarning = true
            return false
        }
        return true
    }

    private func runLocationCommand(
        errorTitle: String,
        errorMessage: @escaping (Int32) -> String,
        operation: @escaping () -> Int32,
        onSuccess: @escaping () -> Void
    ) {
        isBusy = true
        Self.locationQueue.async {
            let code = operation()
            DispatchQueue.main.async {
                isBusy = false
                if code == 0 {
                    onSuccess()
                } else {
                    alertTitle = errorTitle
                    alertMessage = errorMessage(code)
                    showAlert = true
                }
            }
        }
    }

    private func ensureLocationServiceConnected() async -> Bool {
        if await BuiltInVPNManager.shared.checkLoopbackReachable() {
            return true
        }

        let status = await BuiltInVPNManager.shared.refreshStatus(probeLoopback: false)
        if status == .connected {
            return true
        }

        alertTitle = "定位服务未连接"
        alertMessage = "虚拟定位服务当前未连接且回环不可达，请先在设置中连接定位服务或开启外部回环后再开始模拟。"
        showAlert = true
        return false
    }

    private func clear() {
        guard pairingExists, !isBusy else { return }
        let clearedSimulated = simulatedCoordinate ?? routePlaybackCoordinate
        routeLoadTask?.cancel()
        routeLoadTask = nil
        isLoadingRoute = false
        isManualRoute = false
        isDrawingManualRoute = false
        manualRoutePoints.removeAll()
        isRoutePaused = false
        cancelRoutePlayback(resetMarker: true)
        runLocationCommand(
            errorTitle: "清除失败",
            errorMessage: { code in "无法清除模拟位置（错误 \(code)）。" },
            operation: {
                let code = clear_simulated_location()
                // 12 = nothing was simulated; treat as success.
                return code == 12 ? 0 : code
            }
        ) {
            stopResendTimer()
            simulatedCoordinate = nil
            clearPersistedActiveSimulation()
            centerOnActualLocationAfterClearing(clearedSimulated: clearedSimulated)
            endBackgroundTask()
            BackgroundLocationManager.shared.requestStop()
        }
    }

    private func beginBackgroundTask() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask { endBackgroundTask() }
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }

    private func startResendLoop(with coordinate: CLLocationCoordinate2D) {
        simulatedCoordinate = coordinate
        persistActiveSimulation(coordinate)
        resendTimer?.invalidate()
        let failures = ResendFailureCounter()
        resendTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { _ in
            guard let simulatedCoordinate = self.simulatedCoordinate else { return }
            Self.locationQueue.async {
                let code = self.locationUpdateCode(for: simulatedCoordinate)
                if code == 0 {
                    failures.count = 0
                } else {
                    failures.count += 1
                    if failures.count == 3, !failures.reconnectInProgress {
                        failures.reconnectInProgress = true
                        Task.detached(priority: .userInitiated) {
                            _ = await BuiltInVPNManager.shared.ensureConnected()
                            try? JITEnableContext.shared.ensureTunnel()
                            DispatchQueue.main.async {
                                failures.reconnectInProgress = false
                                self.alertTitle = "模拟连接中断"
                                self.alertMessage = "定位服务(VPN)已断开，已尝试自动重连，若仍失败请到设置中手动连接。"
                                self.showAlert = true
                            }
                        }
                    }
                }
            }
        }
    }

    private func stopResendLoop() {
        stopResendTimer()
        simulatedCoordinate = nil
        clearPersistedActiveSimulation()
    }

    private func stopResendTimer() {
        resendTimer?.invalidate()
        resendTimer = nil
    }

    private func persistActiveSimulation(_ coordinate: CLLocationCoordinate2D) {
        let defaults = UserDefaults.standard
        defaults.set(coordinate.latitude, forKey: Self.activeSimulationLatitudeKey)
        defaults.set(coordinate.longitude, forKey: Self.activeSimulationLongitudeKey)
        if !selectedPlaceTitle.isEmpty {
            defaults.set(selectedPlaceTitle, forKey: Self.activeSimulationTitleKey)
        }
        if !selectedPlaceSubtitle.isEmpty {
            defaults.set(selectedPlaceSubtitle, forKey: Self.activeSimulationSubtitleKey)
        }
    }

    private func clearPersistedActiveSimulation() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.activeSimulationLatitudeKey)
        defaults.removeObject(forKey: Self.activeSimulationLongitudeKey)
        defaults.removeObject(forKey: Self.activeSimulationTitleKey)
        defaults.removeObject(forKey: Self.activeSimulationSubtitleKey)
    }

    private func restoreActiveSimulationState() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: Self.activeSimulationLatitudeKey) != nil,
              defaults.object(forKey: Self.activeSimulationLongitudeKey) != nil else {
            return
        }
        guard pairingExists else {
            clearPersistedActiveSimulation()
            return
        }

        let restoredCoordinate = CLLocationCoordinate2D(
            latitude: defaults.double(forKey: Self.activeSimulationLatitudeKey),
            longitude: defaults.double(forKey: Self.activeSimulationLongitudeKey)
        )
        let savedTitle = defaults.string(forKey: Self.activeSimulationTitleKey) ?? ""
        let savedSubtitle = defaults.string(forKey: Self.activeSimulationSubtitleKey) ?? ""

        simulatedCoordinate = restoredCoordinate
        let hadCoordinate = (coordinate != nil)
        coordinate = coordinate ?? restoredCoordinate
        if !hadCoordinate || selectedPlaceTitle.isEmpty {
            if !savedTitle.isEmpty {
                selectedPlaceTitle = savedTitle
                selectedPlaceSubtitle = savedSubtitle
            } else {
                resolvePlaceName(for: restoredCoordinate)
            }
        }
        if resendTimer == nil && !isCellularBlockingSimulation {
            startResendLoop(with: restoredCoordinate)
        }
    }

    private func cancelRoutePlayback(resetMarker: Bool) {
        routePlaybackTask?.cancel()
        routePlaybackTask = nil
        isRoutePaused = false
        navigationSearchPin = nil
        if resetMarker {
            routePlaybackCoordinate = nil
        }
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

    private func resolvePlaceName(for mapCoordinate: CLLocationCoordinate2D) {
        let requestID = UUID()
        geocodeRequestID = requestID
        isResolvingPlaceName = true

        Task {
            // 优先使用高德原生 GCJ-02 逆地理编码，与国内 Apple 地图底图坐标系完全一致，避免 500 米偏差
            if let amapPlace = await AmapRouteService.reverseGeocode(coordinate: mapCoordinate) {
                await MainActor.run {
                    guard self.geocodeRequestID == requestID else { return }
                    self.isResolvingPlaceName = false
                    self.selectedPlaceTitle = amapPlace.title
                    self.selectedPlaceSubtitle = amapPlace.subtitle
                    if self.isSelectedPointCurrentlySimulated, let sim = self.simulatedCoordinate {
                        self.persistActiveSimulation(sim)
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

                    if !primaryName.isEmpty {
                        self.selectedPlaceTitle = primaryName
                    }
                    self.selectedPlaceSubtitle = subtitleParts.joined(separator: " ")
                    if self.isSelectedPointCurrentlySimulated, let sim = self.simulatedCoordinate {
                        self.persistActiveSimulation(sim)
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
        routePlaybackCoordinate = nil
        isLoadingRoute = false
        isManualRoute = false
        isDrawingManualRoute = false
        manualRoutePoints.removeAll()
        isRoutePaused = false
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

    private func startRoutePlayback() {
        isRoutePaused = false
        routePlaybackTask = Task {
            var lastSuccessfulCoordinate = routePlaybackSamples.first?.coordinate

            for sample in routePlaybackSamples.dropFirst() {
                try? await Task.sleep(for: .seconds(sample.delayFromPrevious))
                guard !Task.isCancelled else { return }

                // 支持导航中途暂停：原地保活直到用户点击继续
                var pauseTicks = 0
                while await MainActor.run(body: { self.isRoutePaused }) {
                    guard !Task.isCancelled else { return }
                    try? await Task.sleep(for: .milliseconds(300))
                    pauseTicks += 1
                    if pauseTicks >= 12, let holdCoord = lastSuccessfulCoordinate {
                        pauseTicks = 0
                        _ = await sendLocationUpdate(for: holdCoord)
                    }
                }
                guard !Task.isCancelled else { return }

                let code = await sendLocationUpdate(for: sample.coordinate)
                guard code == 0 else {
                    await MainActor.run {
                        routePlaybackTask = nil
                        isRoutePaused = false
                        routePlaybackCoordinate = lastSuccessfulCoordinate
                        if let lastSuccessfulCoordinate {
                            startResendLoop(with: lastSuccessfulCoordinate)
                        }
                        alertTitle = "路线模拟失败"
                        alertMessage = "无法继续路线模拟（错误 \(code)）。"
                        showAlert = true
                    }
                    return
                }

                lastSuccessfulCoordinate = sample.coordinate
                await MainActor.run {
                    routePlaybackCoordinate = sample.coordinate
                    simulatedCoordinate = sample.coordinate
                }
            }

            await MainActor.run {
                routePlaybackTask = nil
                isRoutePaused = false
                if let lastSuccessfulCoordinate {
                    routePlaybackCoordinate = lastSuccessfulCoordinate
                    startResendLoop(with: lastSuccessfulCoordinate)
                }
            }
        }
    }

    private func sendLocationUpdate(for coordinate: CLLocationCoordinate2D) async -> Int32 {
        await withCheckedContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            func resumeOnce(_ value: Int32) {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: value)
            }
            Self.locationQueue.async {
                resumeOnce(self.locationUpdateCode(for: coordinate))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                resumeOnce(-2)
            }
        }
    }

    private func locationUpdateCode(for coordinate: CLLocationCoordinate2D) -> Int32 {
        // Apple MapKit returns GCJ-02 coordinates in mainland China, but the
        // iOS location-simulation service expects WGS-84.  Convert here so
        // the simulated position matches the pin the user dropped on the map.
        let corrected = ChinaCoordinateConverter.gcj02ToWGS84Exact(coordinate)
        return simulate_location(deviceIP, corrected.latitude, corrected.longitude, pairingFilePath)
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
            defaults.set(sampleCoord.latitude, forKey: Self.activeSimulationLatitudeKey)
            defaults.set(sampleCoord.longitude, forKey: Self.activeSimulationLongitudeKey)
            defaults.removeObject(forKey: Self.activeSimulationTitleKey)
            defaults.removeObject(forKey: Self.activeSimulationSubtitleKey)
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
    @State private var isResolvingSelection = false
    @State private var errorMessage: String?
    @FocusState private var focusedField: RouteSearchField?
    @State private var lastFocusedField: RouteSearchField = .start
    @State private var keyboardHeight: CGFloat = 0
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
            // 内容包在 ScrollView:可滚动内容不会触发键盘顶全屏
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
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

                    if isResolvingSelection {
                        ProgressView("正在解析位置…")
                            .font(.footnote)
                    } else if !activeResults.isEmpty {
                        ScrollView {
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
                                        .padding(.horizontal, 12)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    if index < activeResults.count - 1 {
                                        Divider()
                                    }
                                }
                            }
                        }
                        .frame(maxHeight: 260)
                    } else {
                        Text("搜索起点和终点来生成路线。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("模拟路线")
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
        // 高度随内容自适应(搜索结果显示时变高),最多 92%
        .presentationDetents([.height(sheetHeight)])
        .sheet(isPresented: $showBookmarkPicker) {
            bookmarkPickerSheet
        }
        .onChange(of: focusedField) { _, newValue in
            if let newValue {
                lastFocusedField = newValue
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { notification in
            if let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect {
                keyboardHeight = frame.height
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardHeight = 0
        }
        .onAppear {
            if startSelection == nil {
                focusedField = .start
            } else if endSelection == nil {
                focusedField = .end
            }
        }
    }

    private var sheetHeight: CGFloat {
        // 键盘弹出:直接取"可用高度−键盘"的 92% 为极限,高度最大化且不触发全屏;
        // 键盘高度尚未上报时按最小估算,防止短暂按 0 计算导致顶满
        if focusedField != nil {
            let keyboard = max(keyboardHeight, 260)
            return max((availableScreenHeight() - keyboard) * 0.92, 220)
        }
        // 键盘收起:按内容自适应(搜索结果显示时变高),最多 92%
        let resultsHeight: CGFloat = activeResults.isEmpty
            ? 0
            : min(CGFloat(activeResults.count) * 44, 260)
        let hintHeight: CGFloat = (errorMessage == nil && activeResults.isEmpty && !isResolvingSelection) ? 30 : 0
        return min(300 + resultsHeight + hintHeight, availableScreenHeight() * 0.92)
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
                Image(systemName: icon)
                    .foregroundStyle(tint)

                TextField(title, text: text)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: field)
                    .submitLabel(field == .start ? .next : .done)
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

            if let selection {
                Text(String(format: "%.5f, %.5f", selection.coordinate.latitude, selection.coordinate.longitude))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func useCurrentLocationForStart() {
        guard let location = currentUserLocation else {
            errorMessage = "暂时无法获取当前定位，请检查定位权限。"
            return
        }
        startQuery = "当前位置"
        startSelection = RouteSearchSelection(title: "当前位置", coordinate: location)
        startCompleter.results = []
        errorMessage = nil
        focusedField = .end
    }

    private func applyBookmarkAsEnd(_ bookmark: LocationBookmark) {
        endQuery = bookmark.name
        endSelection = RouteSearchSelection(title: bookmark.name, coordinate: bookmark.coordinate)
        endCompleter.results = []
        errorMessage = nil
        showBookmarkPicker = false
        focusedField = nil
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
                                Text(String(format: "%.6f, %.6f", bookmark.latitude, bookmark.longitude))
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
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
        let headerHeight: CGFloat = 120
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
                let selection = RouteSearchSelection(title: title, coordinate: item.placemark.coordinate)

                switch field {
                case .start:
                    startSelection = selection
                    startQuery = title
                    startCompleter.results = []
                    focusedField = .end
                case .end:
                    endSelection = selection
                    endQuery = title
                    endCompleter.results = []
                    focusedField = nil
                }
            }
        }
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
                                    Text(String(format: "%.6f, %.6f", bookmark.latitude, bookmark.longitude))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(Color.clear)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    if let index = bookmarks.firstIndex(where: { $0.id == bookmark.id }) {
                                        onDelete(IndexSet(integer: index))
                                    }
                                } label: {
                                    Image(systemName: "trash")
                                }

                                Button {
                                    beginEdit(bookmark)
                                } label: {
                                    Image(systemName: "pencil")
                                        .font(.system(size: 18, weight: .semibold))
                                }
                                .tint(.blue)
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("收藏")
            .navigationBarTitleDisplayMode(.inline)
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
