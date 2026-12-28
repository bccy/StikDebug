//
//  VPNShortcuts.swift
//  StikDebug
//

import Foundation

enum CellularGuidePhase: Equatable {
    case waitingForOffline
    case applying
    case waitingForRestore
}

@MainActor
final class PendingCellularSimulationCoordinator {
    static let shared = PendingCellularSimulationCoordinator()

    static let shortcutName = "蜂窝定位"

    static let shortcutInstallURL = URL(string: "https://www.icloud.com/shortcuts/edda59accd274e6ca3b80179e570cb33")

    static var runShortcutURL: URL? {
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "run-shortcut"
        components.queryItems = [
            URLQueryItem(name: "name", value: shortcutName)
        ]
        return components.url
    }

    private(set) var usesCellular = false
    private(set) var usesWiFi = false

    private var pendingExecutor: (() async -> Bool)?
    private var activeExecutionTask: Task<Bool, Never>?

    var onExecutionBegan: (() -> Void)?
    var onExecutionFinished: ((Bool) -> Void)?

    var isCellularOnly: Bool {
        usesCellular && !usesWiFi
    }

    var isRunning: Bool {
        activeExecutionTask != nil
    }

    var hasPendingOrRunning: Bool {
        pendingExecutor != nil || activeExecutionTask != nil
    }

    func updateNetworkState(usesCellular: Bool, usesWiFi: Bool) {
        self.usesCellular = usesCellular
        self.usesWiFi = usesWiFi
    }

    func registerPending(executor: @escaping () async -> Bool) {
        pendingExecutor = executor
    }

    func clearPending() {
        pendingExecutor = nil
    }

    /// 供前台自动续跑与快捷指令 AppIntent 共用，确保互斥执行一次且双方同步等待完成
    func executePendingIfNeeded() async -> Bool {
        if let active = activeExecutionTask {
            return await active.value
        }
        guard let executor = pendingExecutor else {
            return false
        }
        pendingExecutor = nil
        onExecutionBegan?()

        let task = Task<Bool, Never> { @MainActor in
            await executor()
        }
        activeExecutionTask = task
        let succeeded = await task.value
        activeExecutionTask = nil
        onExecutionFinished?(succeeded)
        return succeeded
    }
}

#if canImport(AppIntents)
import AppIntents

@available(iOS 16.0, *)
struct StartStikDebugVPNIntent: AppIntent {
    static var title: LocalizedStringResource = "启动 StikDebug VPN"
    static var description = IntentDescription("连接 StikDebug 内置 VPN。")
    static var openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = await BuiltInVPNManager.shared.ensureConnected()
        return .result()
    }
}

@available(iOS 16.0, *)
struct StopStikDebugVPNIntent: AppIntent {
    static var title: LocalizedStringResource = "停止 StikDebug VPN"
    static var description = IntentDescription("断开 StikDebug 内置 VPN。")
    static var openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        BuiltInVPNManager.shared.stop()
        return .result()
    }
}

@available(iOS 16.0, *)
struct ApplyPendingLocationIntent: AppIntent {
    static var title: LocalizedStringResource = "执行待模拟位置"
    static var description = IntentDescription("配合蜂窝数据关闭，自动将 StikDebug 挂起的模拟位置或路线写入系统。")
    static var openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        let coordinator = PendingCellularSimulationCoordinator.shared

        // 等待系统蜂窝状态切换生效（最多 2.5 秒）
        for _ in 0..<25 where coordinator.isCellularOnly {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        if coordinator.hasPendingOrRunning {
            if !coordinator.isRunning {
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
            _ = await coordinator.executePendingIfNeeded()
        } else {
            _ = await BuiltInVPNManager.shared.ensureConnected()
        }

        return .result()
    }
}

@available(iOS 16.0, *)
struct StikDebugVPNShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ApplyPendingLocationIntent(),
            phrases: [
                "执行 \(.applicationName) 待模拟位置",
                "完成 \(.applicationName) 蜂窝定位"
            ],
            shortTitle: "执行待模拟位置",
            systemImageName: "location.fill"
        )
        AppShortcut(
            intent: StartStikDebugVPNIntent(),
            phrases: [
                "启动 \(.applicationName) VPN",
                "连接 \(.applicationName) VPN"
            ],
            shortTitle: "启动 VPN",
            systemImageName: "lock.shield"
        )
        AppShortcut(
            intent: StopStikDebugVPNIntent(),
            phrases: [
                "停止 \(.applicationName) VPN",
                "断开 \(.applicationName) VPN"
            ],
            shortTitle: "停止 VPN",
            systemImageName: "lock.shield.slash"
        )
    }
}
#endif
