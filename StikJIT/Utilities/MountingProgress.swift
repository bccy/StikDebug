//
//  MountingProgress.swift
//  StikDebug
//

import Combine
import Foundation

@MainActor
final class MountingProgress: ObservableObject {
    static let shared = MountingProgress()

    @Published private(set) var isMounting = false
    @Published private(set) var isMounted = false
    @Published private(set) var statusMessage: String = "未检测"
    @Published private(set) var lastErrorMessage: String?

    private var mountedConnectionID: UUID?

    private init() {
        NotificationCenter.default.addObserver(
            forName: .tunnelConnectionStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.syncWithCurrentTunnel()
            }
        }
    }

    private func syncWithCurrentTunnel() {
        let context = JITEnableContext.shared
        if !context.isConnected || context.connectionID != mountedConnectionID {
            isMounted = false
            if !isMounting {
                statusMessage = context.isConnected ? "待检测" : "未连接隧道"
            }
        }
    }

    /// 隧道连通后按需异步检查并挂载 DDI；若已挂载则直接跳过。
    func mountIfNeeded(silentOnError: Bool = true) {
        let context = JITEnableContext.shared
        guard !isMounting,
              context.isConnected,
              let configuration = context.connectedConfiguration,
              let connectionID = context.connectionID else {
            return
        }
        guard mountedConnectionID != connectionID else {
            isMounted = true
            statusMessage = "已挂载"
            return
        }

        isMounting = true
        lastErrorMessage = nil
        statusMessage = "正在检测 DDI 状态…"

        Task.detached(priority: .utility) {
            do {
                let image = try context.developerDiskImage(for: configuration)
                let alreadyMounted = try context.isDeveloperDiskImageMounted(image, configuration: configuration)
                if alreadyMounted {
                    await MainActor.run {
                        self.isMounting = false
                        self.mountedConnectionID = connectionID
                        self.isMounted = true
                        self.statusMessage = "已挂载（\(image.displayName)）"
                        LogManager.shared.addInfoLog("DDI 已处于挂载状态：\(image.displayName)")
                    }
                    return
                }

                await MainActor.run {
                    self.statusMessage = "正在准备 \(image.displayName)…"
                }

                try await DeveloperDiskImageService.shared.withFiles(
                    for: image,
                    progressHandler: { _, text in
                        Task { @MainActor in
                            self.statusMessage = text
                        }
                    }
                ) { directory in
                    guard context.isConnected && context.connectionID == connectionID else {
                        throw CancellationError()
                    }
                    Task { @MainActor in
                        self.statusMessage = "正在挂载 DDI…"
                    }
                    do {
                        try context.mountDeveloperDiskImage(image, from: directory, configuration: configuration)
                    } catch {
                        if (try? context.isDeveloperDiskImageMounted(image, configuration: configuration)) != true {
                            throw error
                        }
                    }
                }

                await MainActor.run {
                    self.isMounting = false
                    self.mountedConnectionID = connectionID
                    self.isMounted = true
                    self.statusMessage = "已挂载（\(image.displayName)）"
                    LogManager.shared.addInfoLog("DDI 自动挂载成功：\(image.displayName)")
                }
            } catch is CancellationError {
                await MainActor.run {
                    self.isMounting = false
                    self.syncWithCurrentTunnel()
                }
            } catch {
                let message = error.localizedDescription
                await MainActor.run {
                    self.isMounting = false
                    self.isMounted = false
                    self.lastErrorMessage = message
                    self.statusMessage = "挂载失败"
                    LogManager.shared.addErrorLog("自动挂载 DDI 失败：\(message)")
                    if !silentOnError {
                        showAlert(
                            title: "DDI 挂载失败",
                            message: "\(message)\n\n请确认已开启开发者模式且网络可访问 GitHub 与 Apple 签名服务器后重试。",
                            showOk: false,
                            showTryAgain: true,
                            primaryButtonText: "重试"
                        ) { shouldRetry in
                            if shouldRetry {
                                self.mountIfNeeded(silentOnError: false)
                            }
                        }
                    }
                }
            }
        }
    }

    /// 重新下载本地 DDI 镜像缓存并在已连通隧道时立即尝试挂载。
    func redownloadAndMount() async {
        guard !isMounting else { return }
        isMounting = true
        lastErrorMessage = nil
        statusMessage = "正在识别系统版本…"

        let context = JITEnableContext.shared
        let configuration = DeviceConnectionContext.Configuration()

        do {
            let image: DeveloperDiskImage
            if context.isConnected && context.connectedConfiguration == configuration {
                image = try await Task.detached {
                    try context.developerDiskImage(for: configuration)
                }.value
            } else {
                let version = ProcessInfo.processInfo.operatingSystemVersion
                image = try DeveloperDiskImage(
                    productType: "iPhone",
                    majorVersion: version.majorVersion,
                    minorVersion: version.minorVersion
                )
            }

            try await DeveloperDiskImageService.shared.redownload(image) { _, text in
                Task { @MainActor in
                    self.statusMessage = text
                }
            }

            isMounting = false
            mountedConnectionID = nil
            isMounted = false
            statusMessage = "已重新下载，待挂载"

            if context.isConnected {
                mountIfNeeded(silentOnError: false)
            } else {
                // 尝试连接一次再挂载
                _ = await BuiltInVPNManager.shared.ensureConnected()
                do {
                    try await Task.detached {
                        try context.startTunnel()
                    }.value
                    mountIfNeeded(silentOnError: false)
                } catch {
                    statusMessage = "已重新下载（待连接隧道后自动挂载）"
                }
            }
        } catch {
            isMounting = false
            lastErrorMessage = error.localizedDescription
            statusMessage = "下载失败"
            showAlert(
                title: "重新下载 DDI 失败",
                message: error.localizedDescription,
                showOk: true
            )
        }
    }
}
