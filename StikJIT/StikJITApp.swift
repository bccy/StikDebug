//
//  StikJITApp.swift
//  StikJIT
//
//  Created by Stephen on 3/26/25.
//

import SwiftUI
#if !targetEnvironment(simulator)
import idevice
#endif

private func registerDefaults() {
    UserDefaults.standard.register(defaults: [
        "keepAliveAudio": true,
        "keepAliveLocation": true
    ])
    UserDefaults.standard.removeObject(forKey: "customTargetIP")
    KeepAliveMethod.migrateSelection()
}

// MARK: - Main App

var pubTunnelConnected = false
private var tunnelStartInProgress = false

@main
struct HeartbeatApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var shouldAttemptTunnelReconnect = false

    init() {
        registerDefaults()
        IdeviceLogFileManager.shared.prepareForLogging()
        KeepAliveLiveActivity.endActiveSessions()

        let fixSelector = NSSelectorFromString("fix_initForOpeningContentTypes:asCopy:")
        if let fixMethod = class_getInstanceMethod(UIDocumentPickerViewController.self, fixSelector),
           let origMethod = class_getInstanceMethod(
               UIDocumentPickerViewController.self,
               #selector(UIDocumentPickerViewController.init(forOpeningContentTypes:asCopy:))
           ) {
            method_exchangeImplementations(origMethod, fixMethod)
        }
    }

    private func handleScenePhaseChange(_ newPhase: ScenePhase) {
        switch newPhase {
        case .background:
            shouldAttemptTunnelReconnect = true
        case .active:
            if shouldAttemptTunnelReconnect {
                shouldAttemptTunnelReconnect = false
                if !PendingCellularSimulationCoordinator.shared.hasPendingOrRunning {
                    startTunnelInBackground(showErrorUI: false)
                }
            }
        default:
            break
        }
    }

    var body: some Scene {
        WindowGroup {
            MainTabView()
                .task {
                    _ = await BuiltInVPNManager.shared.ensureConnected()
                    startTunnelInBackground(showErrorUI: false)
                }
                .onChange(of: scenePhase) { _, newPhase in
                    handleScenePhaseChange(newPhase)
                }
        }
    }
}

// MARK: - Tunnel Helpers

func isPairing() -> Bool {
#if targetEnvironment(simulator)
    return true
#else
    let pairingpath = PairingFileStore.prepareURL().path
    var pairingFile: OpaquePointer?
    let err = rp_pairing_file_read(pairingpath, &pairingFile)
    if let err {
        idevice_error_free(err)
        return false
    }
    rp_pairing_file_free(pairingFile)
    return true
#endif
}

func startTunnelInBackground(showErrorUI: Bool = true) {
    assert(Thread.isMainThread, "startTunnelInBackground must be called on the main thread")
    let pairingFileURL = PairingFileStore.prepareURL()

    guard FileManager.default.fileExists(atPath: pairingFileURL.path) else {
        return
    }

    guard !tunnelStartInProgress else {
        return
    }

    tunnelStartInProgress = true

    DispatchQueue.global(qos: .userInteractive).async {
        defer {
            DispatchQueue.main.async {
                tunnelStartInProgress = false
            }
        }
        do {
            let vpnSemaphore = DispatchSemaphore(value: 0)
            var didConnectVPN = false
            Task { @MainActor in
                didConnectVPN = await BuiltInVPNManager.shared.ensureConnected()
                vpnSemaphore.signal()
            }
            vpnSemaphore.wait()

            if !didConnectVPN {
                LogManager.shared.addErrorLog("回环不可达且内置 VPN 未连接，继续尝试设备隧道")
            }

            try JITEnableContext.shared.startTunnel()
            LogManager.shared.addInfoLog("隧道连接成功（\(RemotePairingPortResolver.lastAttemptDescription)）")
            pubTunnelConnected = true
            Task { @MainActor in
                MountingProgress.shared.mountIfNeeded(silentOnError: true)
            }
        } catch is CancellationError {
            return
        } catch {
            let nsError = error as NSError
            let code = nsError.code
            LogManager.shared.addErrorLog("\(error.localizedDescription) (Code: \(code))")
            guard showErrorUI else { return }

            let diagnosis = ConnectionDiagnostics.diagnose(nsError)
            DispatchQueue.main.async {
                if diagnosis.suggestsRepairing {
                    // 不再误删原配对文件，仅提示用户通过本机免电脑配对或重新导入替换。
                    let primaryTitle = DeviceConnectionContext.isOnDevicePairingSupported ? "本机重新配对" : "重新导入文件"
                    showAlert(
                        title: diagnosis.title,
                        message: diagnosis.message,
                        showOk: false,
                        showTryAgain: true,
                        primaryButtonText: primaryTitle
                    ) { confirmed in
                        guard confirmed else { return }
                        if DeviceConnectionContext.isOnDevicePairingSupported {
                            NotificationCenter.default.post(name: .showOnDevicePairing, object: nil)
                        } else {
                            NotificationCenter.default.post(name: .showPairingFilePicker, object: nil)
                        }
                    }
                } else {
                    showAlert(
                        title: diagnosis.title,
                        message: diagnosis.message,
                        showOk: false,
                        showTryAgain: true,
                        primaryButtonText: "重试"
                    ) { shouldTryAgain in
                        if shouldTryAgain {
                            DispatchQueue.main.async {
                                startTunnelInBackground()
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Alert Helper

public func showAlert(
    title: String,
    message: String,
    showOk: Bool,
    showTryAgain: Bool = false,
    primaryButtonText: String? = nil,
    completion: ((Bool) -> Void)? = nil
) {
    DispatchQueue.main.async {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let rootViewController = scene.windows.first?.rootViewController else {
            return
        }

        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)

        if showTryAgain {
            alert.addAction(UIAlertAction(title: primaryButtonText ?? "重试", style: .default) { _ in
                completion?(true)
            })
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
                completion?(false)
            })
        } else if showOk {
            alert.addAction(UIAlertAction(title: primaryButtonText ?? "确定", style: .default) { _ in
                completion?(true)
            })
        } else {
            alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
                completion?(true)
            })
        }

        var topController = rootViewController
        while let presented = topController.presentedViewController {
            topController = presented
        }
        topController.present(alert, animated: true)
    }
}
