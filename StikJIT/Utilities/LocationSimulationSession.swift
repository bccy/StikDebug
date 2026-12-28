//
//  LocationSimulationSession.swift
//  StikDebug
//

import Combine
import CoreLocation
import Foundation
import UIKit

struct RoutePlaybackSample {
    let coordinate: CLLocationCoordinate2D
    let delayFromPrevious: TimeInterval
}

private final class SessionResendFailureCounter {
    var count = 0
    var reconnectInProgress = false
}

@MainActor
final class LocationSimulationSession: ObservableObject {
    static let shared = LocationSimulationSession()

    private static let activeSimulationLatitudeKey = "activeSimulationLatitude"
    private static let activeSimulationLongitudeKey = "activeSimulationLongitude"
    private static let activeSimulationTitleKey = "activeSimulationTitle"
    private static let activeSimulationSubtitleKey = "activeSimulationSubtitle"

    @Published private(set) var simulatedCoordinate: CLLocationCoordinate2D?
    @Published private(set) var routePlaybackCoordinate: CLLocationCoordinate2D?
    @Published private(set) var isRouteRunning = false
    @Published var isRoutePaused = false
    @Published private(set) var routeProgress: Double = 0
    @Published private(set) var activePlaceTitle: String = ""
    @Published private(set) var activePlaceSubtitle: String = ""
    @Published var lastStoppedCoordinateForRecenter: CLLocationCoordinate2D?
    @Published var lastAsyncError: (title: String, message: String)?

    private var resendTimer: Timer?
    private var routePlaybackTask: Task<Void, Never>?
    private var keepAliveActive = false
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var liveActivity: KeepAliveLiveActivity.Session?
    private var activeRouteMetrics: KeepAliveActivityAttributes.RouteMetrics?
    private var activeRouteDestinationTitle: String = ""

    private init() {
        NotificationCenter.default.addObserver(
            forName: .pairingFileRemoved,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handlePairingFileRemoved()
            }
        }
    }

    var hasActiveSimulation: Bool {
        simulatedCoordinate != nil || isRouteRunning
    }

    var deviceIP: String {
        DeviceConnectionContext.targetIPAddress
    }

    var pairingFilePath: String {
        PairingFileStore.prepareURL().path()
    }

    var pairingExists: Bool {
        FileManager.default.fileExists(atPath: pairingFilePath)
    }

    nonisolated static func sendSingleLocationUpdate(
        coordinate: CLLocationCoordinate2D,
        deviceIP: String = DeviceConnectionContext.targetIPAddress,
        pairingFilePath: String = PairingFileStore.prepareURL().path()
    ) -> Int32 {
        let corrected = ChinaCoordinateConverter.gcj02ToWGS84Exact(coordinate)
        return simulate_location(deviceIP, corrected.latitude, corrected.longitude, pairingFilePath)
    }

    func sendLocationUpdateAsync(for coordinate: CLLocationCoordinate2D) async -> Int32 {
        let ip = deviceIP
        let path = pairingFilePath
        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            func resumeOnce(_ value: Int32) {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: value)
            }
            LocationSimulationCommandQueue.shared.async {
                resumeOnce(Self.sendSingleLocationUpdate(coordinate: coordinate, deviceIP: ip, pairingFilePath: path))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                resumeOnce(-2)
            }
        }
    }

    // MARK: - 定点模拟

    func startPointSimulation(
        at coordinate: CLLocationCoordinate2D,
        title: String,
        subtitle: String
    ) {
        cancelRoutePlayback(resetMarker: true, endLiveActivity: false)
        activePlaceTitle = title
        activePlaceSubtitle = subtitle
        activeRouteMetrics = nil
        routeProgress = 0
        beginKeepAlive()
        startResendLoop(with: coordinate, title: title, subtitle: subtitle)
        startOrUpdatePointLiveActivity(coordinate: coordinate, title: title)
        // 首次冷建隧道或网络切换瞬间，iOS locationd 偶发忽略首帧坐标；0.5 秒后补发一次热通道确认帧确保立即生效
        scheduleImmediateReinforce(for: coordinate, delay: 0.5)
    }

    /// 供蜂窝恢复瞬间等网络切换场景在已有热隧道上补发一次坐标，防止 locationd 回弹到基站位置
    func reinforceCurrentPointSimulation(delay: TimeInterval = 0.35) {
        guard !isRouteRunning, let coord = simulatedCoordinate else { return }
        scheduleImmediateReinforce(for: coord, delay: delay)
    }

    private func scheduleImmediateReinforce(for coordinate: CLLocationCoordinate2D, delay: TimeInterval) {
        let ip = deviceIP
        let path = pairingFilePath
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self,
                  !self.isRouteRunning,
                  let current = self.simulatedCoordinate,
                  abs(current.latitude - coordinate.latitude) < 1e-6,
                  abs(current.longitude - coordinate.longitude) < 1e-6 else {
                return
            }
            // 先下发约 1 米的微偏移坐标打破 locationd / MapKit 对相同经纬度的去重过滤，
            // 间隔 180ms 再落回精确目标坐标，等效于自动触发一次「更新位置」。
            let nudged = CLLocationCoordinate2D(
                latitude: current.latitude + 0.000012,
                longitude: current.longitude + 0.000012
            )
            LocationSimulationCommandQueue.shared.async {
                _ = Self.sendSingleLocationUpdate(coordinate: nudged, deviceIP: ip, pairingFilePath: path)
                Thread.sleep(forTimeInterval: 0.18)
                _ = Self.sendSingleLocationUpdate(coordinate: current, deviceIP: ip, pairingFilePath: path)
            }
        }
    }

    func updatePointTitle(_ title: String, subtitle: String) {
        activePlaceTitle = title
        activePlaceSubtitle = subtitle
        if let sim = simulatedCoordinate {
            persistActiveSimulation(sim, title: title, subtitle: subtitle)
            if !isRouteRunning {
                let detail = title.isEmpty ? formattedCoordinate(sim) : title
                KeepAliveLiveActivity.update(liveActivity, work: .location, detail: detail)
            }
        }
    }

    // MARK: - 路线模拟

    func startRouteSimulation(
        samples: [RoutePlaybackSample],
        distance: Double,
        duration: TimeInterval,
        destinationTitle: String
    ) {
        guard let firstCoordinate = samples.first?.coordinate else { return }

        stopResendTimer()
        cancelRoutePlayback(resetMarker: false, endLiveActivity: false)

        let metrics = KeepAliveActivityAttributes.RouteMetrics(distance: distance, duration: duration)
        activeRouteMetrics = metrics
        activeRouteDestinationTitle = destinationTitle
        activePlaceTitle = destinationTitle
        activePlaceSubtitle = ""
        simulatedCoordinate = firstCoordinate
        routePlaybackCoordinate = firstCoordinate
        routeProgress = 0
        isRoutePaused = false
        isRouteRunning = true
        persistActiveSimulation(firstCoordinate, title: destinationTitle, subtitle: "")
        beginKeepAlive()

        KeepAliveLiveActivity.end(liveActivity)
        let detail = destinationTitle.isEmpty ? nil : "前往 \(destinationTitle)"
        liveActivity = KeepAliveLiveActivity.start(
            .route,
            detail: detail,
            routeProgress: 0,
            routeMetrics: metrics
        )
        KeepAliveLiveActivity.requestFirstBackgroundAlert(liveActivity)

        let totalSteps = max(samples.count - 1, 1)
        routePlaybackTask = Task { [weak self] in
            guard let self else { return }
            var lastSuccessfulCoordinate = firstCoordinate
            var lastLiveActivityPercent = 0
            var lastLiveActivityUpdate = Date.distantPast

            for (index, sample) in samples.dropFirst().enumerated() {
                try? await Task.sleep(for: .seconds(sample.delayFromPrevious))
                guard !Task.isCancelled else { return }

                // 暂停期间原地保活，直到继续
                var pauseTicks = 0
                while self.isRoutePaused {
                    guard !Task.isCancelled else { return }
                    try? await Task.sleep(for: .milliseconds(300))
                    pauseTicks += 1
                    if pauseTicks >= 12 {
                        pauseTicks = 0
                        _ = await self.sendLocationUpdateAsync(for: lastSuccessfulCoordinate)
                    }
                }
                guard !Task.isCancelled else { return }

                let code = await self.sendLocationUpdateAsync(for: sample.coordinate)
                guard code == 0 else {
                    self.isRouteRunning = false
                    self.routePlaybackTask = nil
                    self.isRoutePaused = false
                    self.routePlaybackCoordinate = lastSuccessfulCoordinate
                    self.startResendLoop(with: lastSuccessfulCoordinate, title: destinationTitle, subtitle: "")
                    let diagnosis = ConnectionDiagnostics.diagnoseLocationError(
                        code: code,
                        lastError: LocationSimulationDiagnosticsStore.lastError
                    )
                    self.lastAsyncError = (title: diagnosis.title, message: diagnosis.message)
                    return
                }

                lastSuccessfulCoordinate = sample.coordinate
                let progress = Double(index + 1) / Double(totalSteps)
                self.routePlaybackCoordinate = sample.coordinate
                self.simulatedCoordinate = sample.coordinate
                self.routeProgress = progress

                // 灵动岛刷新节流：进度变化 ≥1% 且距上次推送 ≥2 秒才更新，视觉一致但大幅减少后台 IPC 耗电
                let currentPercent = Int((progress * 100).rounded(.down))
                let now = Date()
                if currentPercent != lastLiveActivityPercent || now.timeIntervalSince(lastLiveActivityUpdate) >= 2.0 {
                    lastLiveActivityPercent = currentPercent
                    lastLiveActivityUpdate = now
                    KeepAliveLiveActivity.update(
                        self.liveActivity,
                        work: .route,
                        detail: detail,
                        isPaused: self.isRoutePaused,
                        routeProgress: progress,
                        routeMetrics: metrics
                    )
                }
            }

            self.isRouteRunning = false
            self.routePlaybackTask = nil
            self.isRoutePaused = false
            self.routeProgress = 1
            self.routePlaybackCoordinate = lastSuccessfulCoordinate
            self.startResendLoop(with: lastSuccessfulCoordinate, title: destinationTitle, subtitle: "")
            KeepAliveLiveActivity.update(
                self.liveActivity,
                work: .route,
                detail: detail,
                isPaused: false,
                routeProgress: 1,
                routeMetrics: metrics
            )
        }
    }

    func toggleRoutePaused() {
        setRoutePaused(!isRoutePaused)
    }

    func setRoutePaused(_ paused: Bool) {
        guard isRouteRunning else { return }
        isRoutePaused = paused
        let detail = activeRouteDestinationTitle.isEmpty ? nil : "前往 \(activeRouteDestinationTitle)"
        KeepAliveLiveActivity.update(
            liveActivity,
            work: .route,
            detail: detail,
            isPaused: paused,
            routeProgress: routeProgress,
            routeMetrics: activeRouteMetrics
        )
    }

    // MARK: - 灵动岛 Intent 回调

    func setPausedFromLiveActivity(_ paused: Bool, activityID: String) {
        if let currentID = liveActivity?.id, currentID != activityID {
            return
        }
        setRoutePaused(paused)
    }

    func stopFromLiveActivity(activityID: String) async {
        if let currentID = liveActivity?.id, currentID != activityID {
            return
        }
        _ = await stopSimulation()
    }

    // MARK: - 停止模拟

    @discardableResult
    func stopSimulation() async -> (code: Int32, clearedCoordinate: CLLocationCoordinate2D?) {
        let clearedSimulated = simulatedCoordinate ?? routePlaybackCoordinate
        stopResendTimer()
        cancelRoutePlayback(resetMarker: true, endLiveActivity: true)

        let code: Int32 = await withCheckedContinuation { continuation in
            LocationSimulationCommandQueue.shared.async {
                let rawCode = clear_simulated_location()
                // 12 = 当前未处于模拟状态，视为清除成功
                continuation.resume(returning: rawCode == 12 ? 0 : rawCode)
            }
        }

        simulatedCoordinate = nil
        routePlaybackCoordinate = nil
        activeRouteMetrics = nil
        routeProgress = 0
        clearPersistedActiveSimulation()
        endKeepAlive()
        if code == 0, let clearedSimulated {
            lastStoppedCoordinateForRecenter = clearedSimulated
        }
        return (code, clearedSimulated)
    }

    func cancelRouteOnly(resetMarker: Bool) {
        cancelRoutePlayback(resetMarker: resetMarker, endLiveActivity: !hasActiveSimulation)
    }

    // MARK: - 持久化恢复

    func restorePersistedStateIfNeeded(isCellularBlocking: Bool) -> (coordinate: CLLocationCoordinate2D, title: String, subtitle: String)? {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: Self.activeSimulationLatitudeKey) != nil,
              defaults.object(forKey: Self.activeSimulationLongitudeKey) != nil else {
            return nil
        }
        guard pairingExists else {
            clearPersistedActiveSimulation()
            return nil
        }

        let restoredCoordinate = CLLocationCoordinate2D(
            latitude: defaults.double(forKey: Self.activeSimulationLatitudeKey),
            longitude: defaults.double(forKey: Self.activeSimulationLongitudeKey)
        )
        let savedTitle = defaults.string(forKey: Self.activeSimulationTitleKey) ?? ""
        let savedSubtitle = defaults.string(forKey: Self.activeSimulationSubtitleKey) ?? ""

        simulatedCoordinate = restoredCoordinate
        activePlaceTitle = savedTitle
        activePlaceSubtitle = savedSubtitle

        if !isRouteRunning && resendTimer == nil && !isCellularBlocking {
            beginKeepAlive()
            startResendLoop(with: restoredCoordinate, title: savedTitle, subtitle: savedSubtitle)
            if liveActivity == nil {
                startOrUpdatePointLiveActivity(coordinate: restoredCoordinate, title: savedTitle)
            }
        }
        return (restoredCoordinate, savedTitle, savedSubtitle)
    }

    // MARK: - 内部实现

    private func startResendLoop(with coordinate: CLLocationCoordinate2D, title: String, subtitle: String) {
        simulatedCoordinate = coordinate
        persistActiveSimulation(coordinate, title: title, subtitle: subtitle)
        resendTimer?.invalidate()

        let failures = SessionResendFailureCounter()
        // 注册到 .common mode，避免拖动地图或滚动列表时暂停定位重发。
        let timer = Timer(timeInterval: 4, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let currentCoord = self.simulatedCoordinate, !self.isRouteRunning else { return }
                let ip = self.deviceIP
                let path = self.pairingFilePath
                LocationSimulationCommandQueue.shared.async {
                    let code = Self.sendSingleLocationUpdate(
                        coordinate: currentCoord,
                        deviceIP: ip,
                        pairingFilePath: path
                    )
                    if code == 0 {
                        failures.count = 0
                    } else {
                        failures.count += 1
                        if failures.count == 3, !failures.reconnectInProgress {
                            failures.reconnectInProgress = true
                            Task.detached(priority: .userInitiated) {
                                _ = await BuiltInVPNManager.shared.ensureConnected()
                                try? JITEnableContext.shared.ensureTunnel()
                                await MainActor.run {
                                    failures.reconnectInProgress = false
                                    self.lastAsyncError = (
                                        title: "模拟连接中断",
                                        message: "定位服务（VPN）已断开，已尝试自动重连，若仍失败请到设置中检查连接状态。"
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        resendTimer = timer
    }

    private func stopResendTimer() {
        resendTimer?.invalidate()
        resendTimer = nil
    }

    private func cancelRoutePlayback(resetMarker: Bool, endLiveActivity: Bool) {
        routePlaybackTask?.cancel()
        routePlaybackTask = nil
        isRouteRunning = false
        isRoutePaused = false
        if resetMarker {
            routePlaybackCoordinate = nil
        }
        if endLiveActivity {
            KeepAliveLiveActivity.end(liveActivity)
            liveActivity = nil
        }
    }

    private func startOrUpdatePointLiveActivity(coordinate: CLLocationCoordinate2D, title: String) {
        let detail = title.isEmpty ? formattedCoordinate(coordinate) : title
        if let liveActivity {
            KeepAliveLiveActivity.update(liveActivity, work: .location, detail: detail)
        } else {
            liveActivity = KeepAliveLiveActivity.start(.location, detail: detail)
        }
    }

    private func beginKeepAlive() {
        if !keepAliveActive {
            keepAliveActive = true
            BackgroundAudioManager.shared.requestStart()
            BackgroundLocationManager.shared.requestStart()
        }
        if backgroundTaskID == .invalid {
            backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "StikDebugLocationSimulation") { [weak self] in
                Task { @MainActor in
                    self?.endBackgroundTask()
                }
            }
        }
    }

    private func endKeepAlive() {
        if keepAliveActive {
            keepAliveActive = false
            BackgroundAudioManager.shared.requestStop()
            BackgroundLocationManager.shared.requestStop()
        }
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }

    private func handlePairingFileRemoved() {
        stopResendTimer()
        cancelRoutePlayback(resetMarker: true, endLiveActivity: true)
        simulatedCoordinate = nil
        routePlaybackCoordinate = nil
        activeRouteMetrics = nil
        routeProgress = 0
        clearPersistedActiveSimulation()
        endKeepAlive()
        JITEnableContext.shared.invalidateTunnel()
        LocationSimulationCommandQueue.shared.async {
            _ = clear_simulated_location()
        }
    }

    private func persistActiveSimulation(_ coordinate: CLLocationCoordinate2D, title: String, subtitle: String) {
        let defaults = UserDefaults.standard
        defaults.set(coordinate.latitude, forKey: Self.activeSimulationLatitudeKey)
        defaults.set(coordinate.longitude, forKey: Self.activeSimulationLongitudeKey)
        if !title.isEmpty {
            defaults.set(title, forKey: Self.activeSimulationTitleKey)
        }
        if !subtitle.isEmpty {
            defaults.set(subtitle, forKey: Self.activeSimulationSubtitleKey)
        }
    }

    private func clearPersistedActiveSimulation() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.activeSimulationLatitudeKey)
        defaults.removeObject(forKey: Self.activeSimulationLongitudeKey)
        defaults.removeObject(forKey: Self.activeSimulationTitleKey)
        defaults.removeObject(forKey: Self.activeSimulationSubtitleKey)
    }

    private func formattedCoordinate(_ coordinate: CLLocationCoordinate2D) -> String {
        String(format: "%.5f, %.5f", coordinate.latitude, coordinate.longitude)
    }
}
