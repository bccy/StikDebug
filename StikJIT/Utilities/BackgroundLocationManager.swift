//
//  BackgroundLocationManager.swift
//  StikJIT
//

import CoreLocation
import UIKit

final class BackgroundLocationManager: NSObject, CLLocationManagerDelegate {
    static let shared = BackgroundLocationManager()

    private let locationManager = CLLocationManager()
    private var isRunning = false
    private var activityCount = 0
    private var isRequestingAuthorization = false

    private override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        locationManager.distanceFilter = CLLocationDistanceMax
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.pausesLocationUpdatesAutomatically = false
    }

    private func performOnMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    func configurationDidChange() {
        performOnMain {
            self.refreshRunningState()
        }
    }

    func requestStart() {
        performOnMain {
            self.activityCount += 1
            self.refreshRunningState()
        }
    }

    func requestStop() {
        performOnMain {
            self.activityCount = max(self.activityCount - 1, 0)
            self.refreshRunningState()
        }
    }

    func requestAuthorizationIfNeeded() {
        performOnMain {
            switch self.locationManager.authorizationStatus {
            case .authorizedAlways:
                return
            case .authorizedWhenInUse, .notDetermined:
                guard !self.isRequestingAuthorization else { return }
                self.isRequestingAuthorization = true
                self.locationManager.requestAlwaysAuthorization()
            case .denied, .restricted:
                self.handleDeniedAuthorization()
            @unknown default:
                self.handleDeniedAuthorization()
            }
        }
    }

    private func refreshRunningState() {
        // 只要存在活跃模拟/配对任务且开关打开，就在前台提前启动低精度定位，
        // 确保切入后台瞬间已具备活跃定位会话，避免被系统直接挂起。
        let shouldRun = activityCount > 0 && KeepAliveMethod.isEnabled(.backgroundLocation)
        guard shouldRun != isRunning else { return }

        isRunning = shouldRun
        guard shouldRun else {
            locationManager.stopUpdatingLocation()
            return
        }

        switch locationManager.authorizationStatus {
        case .authorizedAlways:
            locationManager.startUpdatingLocation()
        case .authorizedWhenInUse:
            // 前台已开启的定位在 allowsBackgroundLocationUpdates=true 下可直接续到后台，同时请求升级始终权限
            locationManager.startUpdatingLocation()
            if !isRequestingAuthorization {
                isRequestingAuthorization = true
                locationManager.requestAlwaysAuthorization()
            }
        case .notDetermined:
            requestAuthorizationIfNeeded()
        case .denied, .restricted:
            handleDeniedAuthorization()
        @unknown default:
            handleDeniedAuthorization()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        performOnMain {
            switch manager.authorizationStatus {
            case .authorizedAlways, .authorizedWhenInUse:
                self.isRequestingAuthorization = false
                if self.isRunning {
                    manager.startUpdatingLocation()
                }
            case .denied, .restricted:
                if self.isRunning || self.isRequestingAuthorization {
                    self.isRequestingAuthorization = false
                    self.handleDeniedAuthorization()
                }
            case .notDetermined:
                return
            @unknown default:
                if self.isRunning || self.isRequestingAuthorization {
                    self.isRequestingAuthorization = false
                    self.handleDeniedAuthorization()
                }
            }
        }
    }

    private func handleDeniedAuthorization() {
        guard KeepAliveMethod.isEnabled(.backgroundLocation) else { return }
        locationManager.stopUpdatingLocation()
        isRunning = false
        KeepAliveMethod.setEnabled(false, for: .backgroundLocation)
        if !KeepAliveMethod.isEnabled(.silentAudio) {
            KeepAliveMethod.setEnabled(true, for: .silentAudio)
        }

        showAlert(
            title: "未授予定位权限",
            message: "后台定位权限被拒绝，已自动保留「静音音频」保活。如需开启双保活，请前往系统设置授予「始终」定位权限。",
            showOk: false,
            showTryAgain: true,
            primaryButtonText: "前往设置"
        ) { openSettings in
            guard openSettings,
                  let settingsURL = URL(string: UIApplication.openSettingsURLString) else {
                return
            }
            UIApplication.shared.open(settingsURL)
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // 室内无 GPS 定位信号属于正常情况，仅需保持管理器活动即可。
    }
}
