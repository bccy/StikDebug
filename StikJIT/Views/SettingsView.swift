//
//  SettingsView.swift
//  StikJIT
//
//  Created by Stephen on 3/27/25.
//

import SwiftUI
import UIKit
import NetworkExtension

struct SettingsView: View {
    @Environment(\.colorScheme) private var colorScheme

    @AppStorage(KeepAliveMethod.storageKey) private var keepAliveMethodRaw = KeepAliveMethod.defaultMethod.rawValue
    @AppStorage(KeepAliveLiveActivity.enabledStorageKey) private var liveActivitiesEnabled = true
    @AppStorage(DeviceConnectionContext.remotePairingPortKey) private var remotePairingPort = ""

    @StateObject private var builtInVPN = BuiltInVPNManager.shared
    @StateObject private var mountingProgress = MountingProgress.shared
    @StateObject private var pairingService = OnDevicePairingService.shared

    @State private var isShowingPairingFilePicker = false
    @State private var showOnDevicePairing = false
    @State private var showPairingFileMessage = false
    @State private var showDeletePairingConfirm = false
    @State private var isImportingFile = false
    @State private var importProgress: Float = 0.0
    @State private var isCheckingLoopback = false
    @State private var isConnectingVPN = false
    @State private var showAdvancedConnection = false
    @State private var pairingRefreshToken = UUID()

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    private var hasPairingFile: Bool {
        _ = pairingRefreshToken
        return FileManager.default.fileExists(atPath: PairingFileStore.prepareURL().path)
    }

    private var selectedKeepAliveMethod: KeepAliveMethod {
        KeepAliveMethod(rawValue: keepAliveMethodRaw) ?? KeepAliveMethod.defaultMethod
    }

    private var overallReady: Bool {
        hasPairingFile && builtInVPN.isServiceConnected
    }

    private var overallStatusTitle: String {
        if !hasPairingFile { return "未配对" }
        if builtInVPN.isServiceConnected { return "已就绪" }
        if builtInVPN.isStartingConnection || isConnectingVPN || builtInVPN.status == .connecting || builtInVPN.status == .reasserting {
            return "连接中"
        }
        if isCheckingLoopback {
            return "检测中"
        }
        return "未连接"
    }

    private var overallStatusColor: Color {
        if overallReady { return .green }
        if builtInVPN.isStartingConnection || isConnectingVPN || builtInVPN.status == .connecting || builtInVPN.status == .reasserting {
            return .blue
        }
        if isCheckingLoopback {
            return .secondary
        }
        return .orange
    }

    private var vpnStatusText: String {
        if builtInVPN.status == .connected {
            return "内置 VPN 已连接"
        }
        if builtInVPN.isLoopbackReachable {
            return "外部回环已连通"
        }
        if builtInVPN.isStartingConnection || builtInVPN.status == .connecting || builtInVPN.status == .reasserting {
            return "内置 VPN 连接中…"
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

    private var vpnDescriptionText: String {
        if builtInVPN.status == .connected {
            return "内置本地回环隧道运行正常，可用于连接本机并模拟定位。"
        }
        if builtInVPN.isLoopbackReachable {
            return "已检测到外部回环（如 Clash Mi / StosVPN / 代理回环规则）可用，已自动跳过内置 VPN。"
        }
        return "启动内置本地回环服务，或开启第三方回环 VPN 后即可进行位置模拟。"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    appHeaderCard

                    settingsSection(title: "连接与服务") {
                        pairingFileCard
                        locationServiceCard
                        ddiCard
                    }

                    settingsSection(title: "后台保活") {
                        backgroundKeepAliveCard
                    }

                    settingsSection(title: "帮助与支持") {
                        helpLinksCard
                    }

                    Text("StikDebug \(appVersion) • iOS \(UIDevice.current.systemVersion)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                        .padding(.bottom, 16)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.large)
            .navigationDestination(isPresented: $showOnDevicePairing) {
                OnDevicePairingView(service: pairingService)
            }
            .task {
                await refreshLoopbackStatus()
            }
        }
        .fileImporter(
            isPresented: $isShowingPairingFilePicker,
            allowedContentTypes: PairingFileStore.supportedContentTypes,
            allowsMultipleSelection: false
        ) { result in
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
                        showPairingFileMessage = false
                    }

                    let progressTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { timer in
                        DispatchQueue.main.async {
                            if importProgress < 1.0 {
                                importProgress += 0.05
                            } else {
                                timer.invalidate()
                                isImportingFile = false
                                showPairingFileMessage = true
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
        .confirmationDialog(
            "确定移除当前配对文件？",
            isPresented: $showDeletePairingConfirm,
            titleVisibility: .visible
        ) {
            Button("移除配对文件", role: .destructive) {
                do {
                    try PairingFileStore.remove()
                    pairingRefreshToken = UUID()
                    showPairingFileMessage = false
                } catch {
                    showAlert(title: "移除失败", message: error.localizedDescription, showOk: true)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("移除后将自动停止当前位置模拟，需重新配对或导入文件才能继续使用。")
        }
        .overlay { if isImportingFile { importBusyOverlay } }
        .onReceive(NotificationCenter.default.publisher(for: .showPairingFilePicker)) { _ in
            isShowingPairingFilePicker = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .showOnDevicePairing)) { _ in
            showOnDevicePairing = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .pairingFileImported)) { _ in
            pairingRefreshToken = UUID()
        }
        .onReceive(NotificationCenter.default.publisher(for: .pairingFileRemoved)) { _ in
            pairingRefreshToken = UUID()
        }
    }

    // MARK: - 顶部概览卡

    private var appHeaderCard: some View {
        HStack(spacing: 14) {
            Image("StikDebug")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 58, height: 58)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(color: .black.opacity(0.14), radius: 6, x: 0, y: 3)

            VStack(alignment: .leading, spacing: 4) {
                Text("StikDebug")
                    .font(.title3.weight(.semibold))
                Text("版本 \(appVersion) • iOS \(UIDevice.current.systemVersion)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Circle()
                    .fill(overallStatusColor)
                    .frame(width: 8, height: 8)
                Text(overallStatusTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(overallStatusColor.opacity(0.14), in: Capsule())
        }
        .padding(16)
        .background(cardBackground)
    }

    // MARK: - 配对文件卡

    private var pairingFileCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                iconBadge(
                    systemName: hasPairingFile ? "checkmark.seal.fill" : "doc.badge.plus",
                    color: hasPairingFile ? .green : .orange
                )

                VStack(alignment: .leading, spacing: 3) {
                    Text("设备配对文件")
                        .font(.headline)
                    Text(hasPairingFile ? "已导入，可用于建立本地设备隧道。" : "尚未导入配对文件，请配对或导入。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 6)

                statusTag(
                    text: hasPairingFile ? "已就绪" : "未导入",
                    color: hasPairingFile ? .green : .orange
                )
            }

            if showPairingFileMessage && !isImportingFile {
                Label("配对文件导入成功", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
            }

            // 本机免电脑配对入口（iOS 27+）
            Button {
                showOnDevicePairing = true
            } label: {
                Label(
                    DeviceConnectionContext.isOnDevicePairingSupported ? "本机免电脑配对（iOS 27+）" : "本机配对说明",
                    systemImage: "iphone.radiowaves.left.and.right"
                )
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
            }
            .nativePrimaryButton(tint: .blue, controlSize: .regular)

            HStack(spacing: 10) {
                Button {
                    isShowingPairingFilePicker = true
                } label: {
                    Label(hasPairingFile ? "重新导入" : "导入文件", systemImage: "doc.badge.plus")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .nativeSecondaryButton(tint: .blue, controlSize: .regular)

                if hasPairingFile {
                    ShareLink(item: PairingFileStore.prepareURL()) {
                        Label("导出", systemImage: "square.and.arrow.up")
                            .font(.subheadline.weight(.semibold))
                    }
                    .nativeSecondaryButton(tint: .blue, controlSize: .regular)

                    Button(role: .destructive) {
                        showDeletePairingConfirm = true
                    } label: {
                        Image(systemName: "trash")
                            .font(.subheadline.weight(.semibold))
                    }
                    .nativeSecondaryButton(tint: .red, controlSize: .regular)
                }
            }
        }
        .padding(16)
        .background(cardBackground)
    }

    // MARK: - 虚拟定位与回环服务卡

    private var locationServiceCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                iconBadge(systemName: "location.viewfinder", color: .blue)

                VStack(alignment: .leading, spacing: 3) {
                    Text("虚拟定位服务")
                        .font(.headline)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(vpnStatusColor)
                            .frame(width: 7, height: 7)
                        Text(vpnStatusText)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(vpnStatusColor)
                    }
                }

                Spacer(minLength: 6)

                if isCheckingLoopback || isConnectingVPN {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            Text(vpnDescriptionText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if builtInVPN.status == .connected || builtInVPN.status == .connecting || builtInVPN.status == .reasserting {
                HStack(spacing: 10) {
                    Button(role: .destructive) {
                        builtInVPN.stop()
                    } label: {
                        Label("断开内置服务", systemImage: "lock.slash")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .nativeSecondaryButton(tint: .red, controlSize: .regular)

                    Button {
                        Task { await refreshLoopbackStatus() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                    }
                    .nativeSecondaryButton(controlSize: .regular)
                    .disabled(isCheckingLoopback)
                }
            } else if builtInVPN.isLoopbackReachable {
                Button {
                    Task { await refreshLoopbackStatus() }
                } label: {
                    Label("重新检测回环", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .nativeSecondaryButton(tint: .blue, controlSize: .regular)
                .disabled(isCheckingLoopback)
            } else {
                HStack(spacing: 10) {
                    Button {
                        Task {
                            isConnectingVPN = true
                            _ = await builtInVPN.ensureConnected()
                            isConnectingVPN = false
                        }
                    } label: {
                        Label("启动内置服务", systemImage: "lock.shield")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .nativePrimaryButton(tint: .blue, controlSize: .regular)
                    .disabled(isConnectingVPN)

                    Button {
                        Task { await refreshLoopbackStatus() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                    }
                    .nativeSecondaryButton(controlSize: .regular)
                    .disabled(isCheckingLoopback || isConnectingVPN)
                }
            }

            DisclosureGroup("高级连接与端口", isExpanded: $showAdvancedConnection) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("最近端口")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(RemotePairingPortResolver.lastAttemptDescription)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }

                    HStack(spacing: 8) {
                        Text("手动端口")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("留空自动发现（默认回退 49152）", text: $remotePairingPort)
                            .keyboardType(.numberPad)
                            .font(.caption.monospacedDigit())
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: remotePairingPort) { _, newValue in
                                let filtered = String(newValue.filter(\.isNumber).prefix(5))
                                if filtered != newValue {
                                    remotePairingPort = filtered
                                }
                                JITEnableContext.shared.invalidateTunnel()
                                reset_location_simulation_connection()
                            }
                    }
                }
                .padding(.top, 8)
            }
            .font(.caption.weight(.medium))
            .tint(.secondary)
        }
        .padding(16)
        .background(cardBackground)
    }

    // MARK: - 开发者磁盘镜像（DDI）卡

    private var ddiCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                iconBadge(
                    systemName: mountingProgress.isMounted ? "externaldrive.fill.badge.checkmark" : "externaldrive.fill",
                    color: mountingProgress.isMounted ? .green : .purple
                )

                VStack(alignment: .leading, spacing: 3) {
                    Text("开发者磁盘镜像（DDI）")
                        .font(.headline)
                    Text(mountingProgress.statusMessage)
                        .font(.caption)
                        .foregroundStyle(mountingProgress.lastErrorMessage != nil ? .orange : .secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 6)

                if mountingProgress.isMounting {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    statusTag(
                        text: mountingProgress.isMounted ? "已挂载" : "按需挂载",
                        color: mountingProgress.isMounted ? .green : .secondary
                    )
                }
            }

            Text("重启设备或升级系统后会自动按需检测并挂载对应版本的 DDI（支持 iOS 17–26.3 及 26.4+ Cryptex）。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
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
                    Label("检测 / 挂载", systemImage: "arrow.triangle.2.circlepath")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .nativeSecondaryButton(tint: .blue, controlSize: .regular)
                .disabled(mountingProgress.isMounting || !hasPairingFile)

                Button {
                    Task {
                        await mountingProgress.redownloadAndMount()
                    }
                } label: {
                    Label("重下镜像", systemImage: "arrow.down.circle")
                        .font(.subheadline.weight(.semibold))
                }
                .nativeSecondaryButton(tint: .purple, controlSize: .regular)
                .disabled(mountingProgress.isMounting)
            }
        }
        .padding(16)
        .background(cardBackground)
    }

    // MARK: - 后台保活卡（灵动岛独立开关 + 防杀通道二选一）

    private var backgroundKeepAliveCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            let liveActivityAvailable = KeepAliveLiveActivity.isAvailable
            HStack(spacing: 12) {
                iconBadge(systemName: "sparkles.rectangle.stack.fill", color: .blue)
                Toggle(isOn: $liveActivitiesEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("灵动岛实时活动")
                                .font(.subheadline.weight(.medium))
                            if !liveActivityAvailable {
                                Text("需开启系统实时活动")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                        }
                        Text("切后台模拟定位、路线或配对时显示灵动岛进度与控制按钮，与下方保活方式独立。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(.blue)
                .disabled(!liveActivityAvailable)
                .onChange(of: liveActivitiesEnabled) { _, enabled in
                    KeepAliveLiveActivity.setUserEnabled(enabled)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)

            Divider()
                .padding(.leading, 62)

            ForEach(Array(KeepAliveMethod.allCases.enumerated()), id: \.element.id) { index, method in
                let isSelected = selectedKeepAliveMethod == method

                Button {
                    KeepAliveMethod.select(method)
                    keepAliveMethodRaw = KeepAliveMethod.current.rawValue
                } label: {
                    HStack(spacing: 12) {
                        iconBadge(
                            systemName: method.systemImage,
                            color: method == .backgroundLocation ? .teal : .indigo
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(method.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(method.description)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isSelected ? .blue : .secondary.opacity(0.45))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if index < KeepAliveMethod.allCases.count - 1 {
                    Divider()
                        .padding(.leading, 62)
                }
            }
        }
        .background(cardBackground)
    }

    // MARK: - 帮助链接卡

    private var helpLinksCard: some View {
        VStack(spacing: 0) {
            Link(destination: URL(string: "https://github.com/StikDebug/StikDebug-Guide/blob/main/pairing_file.md")!) {
                HStack(spacing: 12) {
                    iconBadge(systemName: "book.closed.fill", color: .teal)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("配对文件指南")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Text("查看如何生成并导出设备配对文件")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .contentShape(Rectangle())
            }

            Divider()
                .padding(.leading, 62)

            Link(destination: URL(string: "https://github.com/jkcoxson/LocalDevVPN")!) {
                HStack(spacing: 12) {
                    iconBadge(systemName: "network.badge.shield.half.filled", color: .cyan)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("基于 LocalDevVPN")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Text("了解内置本地回环隧道原理")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .contentShape(Rectangle())
            }
        }
        .background(cardBackground)
    }

    // MARK: - 通用视觉组件

    private func settingsSection<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)

            VStack(spacing: 12) {
                content()
            }
        }
    }

    private func iconBadge(systemName: String, color: Color) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func statusTag(text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(color.opacity(0.14), in: Capsule())
    }

    private var cardBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return shape
            .fill(Color(uiColor: .secondarySystemGroupedBackground))
            .overlay(
                shape.strokeBorder(
                    Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05),
                    lineWidth: 0.75
                )
                .allowsHitTesting(false)
            )
    }

    private func refreshLoopbackStatus() async {
        guard !isCheckingLoopback else { return }
        isCheckingLoopback = true
        _ = await builtInVPN.refreshStatus()
        isCheckingLoopback = false
    }

    // MARK: - 导入配对文件遮罩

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
