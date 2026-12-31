//
//  SettingsView.swift
//  StikJIT
//

import SwiftUI
import UIKit
import NetworkExtension

enum SettingsPendingAction: Equatable {
    case importPairingFile
    case openOnDevicePairing
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Binding var pendingAction: SettingsPendingAction?

    @AppStorage(KeepAliveMethod.backgroundLocationEnabledKey) private var keepAliveLocationEnabled = true
    @AppStorage(KeepAliveMethod.silentAudioEnabledKey) private var keepAliveAudioEnabled = true
    @AppStorage(KeepAliveLiveActivity.enabledStorageKey) private var liveActivitiesEnabled = true
    @AppStorage("cellularShortcutInstalled") private var hasInstalledCellularShortcut = false

    @StateObject private var builtInVPN = BuiltInVPNManager.shared
    @StateObject private var mountingProgress = MountingProgress.shared
    @StateObject private var pairingService = OnDevicePairingService.shared

    @State private var isShowingPairingFilePicker = false
    @State private var showOnDevicePairing = false
    @State private var showPairingImportedBadge = false
    @State private var showDeletePairingConfirm = false
    @State private var isImportingFile = false
    @State private var importProgress: Float = 0.0
    @State private var isCheckingLoopback = false
    @State private var isConnectingVPN = false
    @State private var pairingRefreshToken = UUID()

    init(pendingAction: Binding<SettingsPendingAction?> = .constant(nil)) {
        _pendingAction = pendingAction
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    private var hasPairingFile: Bool {
        _ = pairingRefreshToken
        return FileManager.default.fileExists(atPath: PairingFileStore.prepareURL().path)
    }

    private func isKeepAliveEnabled(_ method: KeepAliveMethod) -> Bool {
        switch method {
        case .backgroundLocation: return keepAliveLocationEnabled
        case .silentAudio: return keepAliveAudioEnabled
        }
    }

    private var keepAliveSummaryBadge: (text: String, color: Color) {
        switch (keepAliveLocationEnabled, keepAliveAudioEnabled) {
        case (true, true):
            return ("双保活已开启", .green)
        case (true, false), (false, true):
            return ("单保活", .blue)
        case (false, false):
            return ("未开启", .orange)
        }
    }

    private var vpnStatusText: String {
        if builtInVPN.status == .connected {
            return "内置 VPN 已连接"
        }
        if builtInVPN.isLoopbackReachable {
            return "外部回环已连通"
        }
        if builtInVPN.isStartingConnection || builtInVPN.status == .connecting || builtInVPN.status == .reasserting {
            return "连接中…"
        }
        switch builtInVPN.status {
        case .disconnecting:
            return "正在断开…"
        case .disconnected:
            return "未连接"
        case .invalid:
            return "未配置"
        default:
            return "未知"
        }
    }

    private var vpnStatusColor: Color {
        if builtInVPN.status == .connected || builtInVPN.isLoopbackReachable {
            return .green
        }
        if builtInVPN.isStartingConnection || builtInVPN.status == .connecting || builtInVPN.status == .reasserting {
            return .blue
        }
        return .orange
    }

    private var ddiStatusText: String {
        if mountingProgress.isMounting || mountingProgress.lastErrorMessage != nil {
            return mountingProgress.statusMessage
        }
        return mountingProgress.isMounted ? "已挂载" : "按需挂载"
    }

    private var ddiStatusColor: Color {
        if mountingProgress.lastErrorMessage != nil {
            return .orange
        }
        return mountingProgress.isMounted ? .green : .secondary
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        loopbackTile
                        ddiTile
                    }

                    pairingCard

                    keepAliveCard

                    cellularShortcutCard

                    Text("StikDebug \(appVersion) • iOS \(UIDevice.current.systemVersion)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 4)
                        .padding(.bottom, 6)
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
            }
            .scrollIndicators(.hidden)
            .scrollContentBackground(.hidden)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
            .navigationDestination(isPresented: $showOnDevicePairing) {
                OnDevicePairingView(service: pairingService)
            }
            .task {
                await refreshLoopbackStatus()
            }
        }
        .interactiveDismissDisabled(isImportingFile)
        .fileImporter(
            isPresented: $isShowingPairingFilePicker,
            allowedContentTypes: PairingFileStore.supportedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            handlePairingFileImport(result)
        }
        .confirmationDialog(
            "确定移除当前配对文件？",
            isPresented: $showDeletePairingConfirm,
            titleVisibility: .visible
        ) {
            Button("移除配对文件", role: .destructive) {
                do {
                    try PairingFileStore.remove()
                    pairingRefreshToken = UUID()
                    showPairingImportedBadge = false
                } catch {
                    showAlert(title: "移除失败", message: error.localizedDescription, showOk: true)
                }
            }
            Button("取消", role: .cancel) {}
        }
        .overlay {
            if isImportingFile {
                importBusyOverlay
            }
        }
        .onAppear {
            consumePendingAction(afterSheetAppear: true)
        }
        .onChange(of: pendingAction) { _, _ in
            consumePendingAction(afterSheetAppear: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .pairingFileImported)) { _ in
            pairingRefreshToken = UUID()
        }
        .onReceive(NotificationCenter.default.publisher(for: .pairingFileRemoved)) { _ in
            pairingRefreshToken = UUID()
        }
    }

    // MARK: - 磁贴 1：回环服务

    private var loopbackTile: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                iconBadge(systemName: "location.viewfinder", color: .blue)
                Text("回环服务")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if isCheckingLoopback || isConnectingVPN {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Circle()
                        .fill(vpnStatusColor)
                        .frame(width: 8, height: 8)
                        .shadow(color: vpnStatusColor.opacity(0.55), radius: 3)
                }
            }

            Text(vpnStatusText)
                .font(.caption.weight(.medium))
                .foregroundStyle(vpnStatusColor)
                .lineLimit(1)
                .minimumScaleFactor(0.85)

            HStack(spacing: 6) {
                if builtInVPN.status == .connected || builtInVPN.status == .connecting || builtInVPN.status == .reasserting {
                    Button(role: .destructive) {
                        builtInVPN.stop()
                    } label: {
                        Text("断开")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .nativeSecondaryButton(tint: .red, controlSize: .small)

                    Button {
                        Task { await refreshLoopbackStatus() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                    }
                    .nativeSecondaryButton(controlSize: .small)
                    .disabled(isCheckingLoopback)
                } else if builtInVPN.isLoopbackReachable {
                    Button {
                        Task { await refreshLoopbackStatus() }
                    } label: {
                        Label("重新检测", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                    }
                    .nativeSecondaryButton(tint: .blue, controlSize: .small)
                    .disabled(isCheckingLoopback)
                } else {
                    Button {
                        Task {
                            isConnectingVPN = true
                            _ = await builtInVPN.ensureConnected()
                            isConnectingVPN = false
                        }
                    } label: {
                        Text("启动")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .nativePrimaryButton(tint: .blue, controlSize: .small)
                    .disabled(isConnectingVPN)

                    Button {
                        Task { await refreshLoopbackStatus() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                    }
                    .nativeSecondaryButton(controlSize: .small)
                    .disabled(isCheckingLoopback || isConnectingVPN)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(bentoCardBackground)
    }

    // MARK: - 磁贴 2：开发者磁盘镜像（DDI）

    private var ddiTile: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                iconBadge(
                    systemName: mountingProgress.isMounted ? "externaldrive.fill.badge.checkmark" : "externaldrive.fill",
                    color: mountingProgress.isMounted ? .green : .purple
                )
                Text("磁盘镜像")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if mountingProgress.isMounting {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Circle()
                        .fill(mountingProgress.lastErrorMessage != nil ? .orange : (mountingProgress.isMounted ? .green : .secondary.opacity(0.45)))
                        .frame(width: 8, height: 8)
                }
            }

            Text(ddiStatusText)
                .font(.caption.weight(.medium))
                .foregroundStyle(ddiStatusColor)
                .lineLimit(1)
                .minimumScaleFactor(0.85)

            HStack(spacing: 6) {
                Button {
                    Task {
                        if !JITEnableContext.shared.isConnected {
                            _ = await builtInVPN.ensureConnected()
                            try? await Task.detached {
                                try JITEnableContext.shared.startTunnel()
                            }.value
                        }
                        mountingProgress.mountIfNeeded(silentOnError: false)
                    }
                } label: {
                    Text("挂载")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .nativeSecondaryButton(tint: .blue, controlSize: .small)
                .disabled(mountingProgress.isMounting || !hasPairingFile)

                Button {
                    Task {
                        await mountingProgress.redownloadAndMount()
                    }
                } label: {
                    Text("重下")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .nativeSecondaryButton(tint: .purple, controlSize: .small)
                .disabled(mountingProgress.isMounting)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(bentoCardBackground)
    }

    // MARK: - 配对文件卡片

    private var pairingCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                iconBadge(
                    systemName: hasPairingFile ? "checkmark.seal.fill" : "doc.badge.plus",
                    color: hasPairingFile ? .green : .orange
                )
                Text("设备配对文件")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                if showPairingImportedBadge && !isImportingFile {
                    statusTag(text: "导入成功", color: .green)
                } else {
                    statusTag(
                        text: hasPairingFile ? "已就绪" : "未导入",
                        color: hasPairingFile ? .green : .orange
                    )
                }
            }

            HStack(spacing: 8) {
                if DeviceConnectionContext.isOnDevicePairingSupported {
                    Button {
                        showOnDevicePairing = true
                    } label: {
                        Label("本机配对", systemImage: "iphone.radiowaves.left.and.right")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                    }
                    .nativePrimaryButton(tint: .blue, controlSize: .small)

                    Button {
                        isShowingPairingFilePicker = true
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                            .font(.caption.weight(.semibold))
                    }
                    .nativeSecondaryButton(tint: .blue, controlSize: .small)
                    .accessibilityLabel(hasPairingFile ? "重新导入配对文件" : "导入配对文件")
                } else {
                    Button {
                        isShowingPairingFilePicker = true
                    } label: {
                        Label(hasPairingFile ? "重新导入" : "导入配对文件", systemImage: "doc.badge.plus")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                    }
                    .nativePrimaryButton(tint: .blue, controlSize: .small)
                }

                if hasPairingFile {
                    ShareLink(item: PairingFileStore.prepareURL()) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.caption.weight(.semibold))
                    }
                    .nativeSecondaryButton(tint: .blue, controlSize: .small)
                    .accessibilityLabel("导出配对文件")

                    Button(role: .destructive) {
                        showDeletePairingConfirm = true
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption.weight(.semibold))
                    }
                    .nativeSecondaryButton(tint: .red, controlSize: .small)
                    .accessibilityLabel("移除配对文件")
                }
            }
        }
        .padding(12)
        .background(bentoCardBackground)
    }

    // MARK: - 后台保活卡片

    private var keepAliveCard: some View {
        let liveActivityAvailable = KeepAliveLiveActivity.isAvailable

        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                iconBadge(systemName: "sparkles.rectangle.stack.fill", color: .blue)
                VStack(alignment: .leading, spacing: 1) {
                    Text("灵动岛实时活动")
                        .font(.subheadline.weight(.semibold))
                    if !liveActivityAvailable {
                        Text("需开启系统实时活动")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                Spacer(minLength: 8)
                Toggle("", isOn: $liveActivitiesEnabled)
                    .labelsHidden()
                    .tint(.blue)
                    .disabled(!liveActivityAvailable)
                    .onChange(of: liveActivitiesEnabled) { _, enabled in
                        KeepAliveLiveActivity.setUserEnabled(enabled)
                    }
            }

            Divider()
                .overlay(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))

            HStack(spacing: 6) {
                Text("后台保活（可同时开启）")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(keepAliveSummaryBadge.text)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(keepAliveSummaryBadge.color)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(keepAliveSummaryBadge.color.opacity(0.14), in: Capsule())
            }

            HStack(spacing: 8) {
                ForEach(KeepAliveMethod.allCases) { method in
                    keepAliveOptionTile(method)
                }
            }
        }
        .padding(12)
        .background(bentoCardBackground)
    }

    // MARK: - 蜂窝快捷指令单行卡

    private var cellularShortcutCard: some View {
        HStack(spacing: 10) {
            iconBadge(systemName: "bolt.fill", color: .blue)
            VStack(alignment: .leading, spacing: 1) {
                Text("蜂窝快捷指令")
                    .font(.subheadline.weight(.semibold))
                Text(hasInstalledCellularShortcut ? "已导入 · 一键切网定位" : "未导入 · 一键切网定位")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button {
                hasInstalledCellularShortcut = true
                if let url = PendingCellularSimulationCoordinator.shortcutInstallURL {
                    UIApplication.shared.open(url)
                }
            } label: {
                Label(
                    hasInstalledCellularShortcut ? "重新导入" : "导入",
                    systemImage: "square.and.arrow.down"
                )
                .font(.caption.weight(.semibold))
            }
            .nativeSecondaryButton(tint: .blue, controlSize: .small)
        }
        .padding(12)
        .background(bentoCardBackground)
    }

    private func keepAliveOptionTile(_ method: KeepAliveMethod) -> some View {
        let isEnabled = isKeepAliveEnabled(method)
        let accentColor: Color = method == .backgroundLocation ? .teal : .indigo
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        return Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                KeepAliveMethod.toggle(method)
                keepAliveLocationEnabled = KeepAliveMethod.isBackgroundLocationEnabled
                keepAliveAudioEnabled = KeepAliveMethod.isSilentAudioEnabled
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: method.systemImage)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(isEnabled ? accentColor : .secondary)

                    Spacer(minLength: 4)

                    Image(systemName: isEnabled ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(isEnabled ? accentColor : Color.secondary.opacity(0.4))
                }

                Text(method.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(method.description)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                shape.fill(
                    isEnabled
                        ? accentColor.opacity(colorScheme == .dark ? 0.20 : 0.12)
                        : Color.primary.opacity(colorScheme == .dark ? 0.05 : 0.035)
                )
            )
            .overlay(
                shape.strokeBorder(
                    isEnabled
                        ? accentColor.opacity(0.75)
                        : Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.07),
                    lineWidth: isEnabled ? 1.2 : 0.75
                )
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 通用视觉与操作

    private var bentoCardBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return shape
            .fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.white.opacity(0.62))
            .overlay(
                shape.strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.06),
                    lineWidth: 0.75
                )
                .allowsHitTesting(false)
            )
    }

    private func iconBadge(systemName: String, color: Color) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 26, height: 26)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func statusTag(text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.16), in: Capsule())
    }

    private func refreshLoopbackStatus() async {
        guard !isCheckingLoopback else { return }
        isCheckingLoopback = true
        _ = await builtInVPN.refreshStatus()
        isCheckingLoopback = false
    }

    private func consumePendingAction(afterSheetAppear: Bool) {
        guard let action = pendingAction else { return }
        pendingAction = nil

        let trigger = {
            switch action {
            case .importPairingFile:
                isShowingPairingFilePicker = true
            case .openOnDevicePairing:
                showOnDevicePairing = true
            }
        }

        if afterSheetAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: trigger)
        } else {
            trigger()
        }
    }

    private func handlePairingFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }

            do {
                try PairingFileStore.importFromPicker(url, fileManager: .default)
                JITEnableContext.shared.invalidateTunnel()
                reset_location_simulation_connection()
                DispatchQueue.main.async {
                    pairingRefreshToken = UUID()
                    isImportingFile = true
                    importProgress = 0.0
                    showPairingImportedBadge = false
                }

                let progressTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { timer in
                    DispatchQueue.main.async {
                        if importProgress < 1.0 {
                            importProgress += 0.05
                        } else {
                            timer.invalidate()
                            isImportingFile = false
                            showPairingImportedBadge = true
                            NotificationCenter.default.post(name: .pairingFileImported, object: nil)
                        }
                    }
                }

                RunLoop.current.add(progressTimer, forMode: .common)
                DispatchQueue.main.async {
                    startTunnelInBackground()
                }
            } catch {
                showAlert(title: "导入失败", message: error.localizedDescription, showOk: true)
            }
        case .failure:
            break
        }
    }

    @ViewBuilder
    private var importBusyOverlay: some View {
        Color.black.opacity(0.35).ignoresSafeArea()
        VStack(spacing: 12) {
            ProgressView("正在处理配对文件…")
            VStack(spacing: 8) {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color(UIColor.tertiarySystemFill))
                            .frame(height: 8)
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.green)
                            .frame(width: geometry.size.width * CGFloat(importProgress), height: 8)
                            .animation(.linear(duration: 0.3), value: importProgress)
                    }
                }
                .frame(height: 8)
                Text("\(Int(importProgress * 100))%")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 6)
        }
        .padding(20)
        .frame(maxWidth: 280)
        .modifier(GlassCardModifier(cornerRadius: 24))
    }
}
