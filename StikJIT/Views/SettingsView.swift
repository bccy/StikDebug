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

    @AppStorage("keepAliveAudio") private var keepAliveAudio = true
    @AppStorage("keepAliveLocation") private var keepAliveLocation = true

    @StateObject private var builtInVPN = BuiltInVPNManager.shared
    @State private var isShowingPairingFilePicker = false
    @State private var showPairingFileMessage = false
    @State private var isImportingFile = false
    @State private var importProgress: Float = 0.0
    @State private var isCheckingLoopback = false
    @State private var isConnectingVPN = false

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    private var hasPairingFile: Bool {
        FileManager.default.fileExists(atPath: PairingFileStore.prepareURL().path)
    }

    private var overallReady: Bool {
        hasPairingFile && builtInVPN.isServiceConnected
    }

    private var overallStatusTitle: String {
        if !hasPairingFile { return "未配对" }
        if isCheckingLoopback || isConnectingVPN || builtInVPN.status == .connecting || builtInVPN.status == .reasserting {
            return "检测中"
        }
        if builtInVPN.isServiceConnected { return "已就绪" }
        return "未连接"
    }

    private var overallStatusColor: Color {
        if overallReady { return .green }
        if isCheckingLoopback || isConnectingVPN || builtInVPN.status == .connecting || builtInVPN.status == .reasserting {
            return .secondary
        }
        return .orange
    }

    private var vpnStatusText: String {
        switch builtInVPN.status {
        case .connected:
            return "内置 VPN 已连接"
        case .connecting, .reasserting:
            return "内置 VPN 连接中…"
        case .disconnecting:
            return "正在断开…"
        case .disconnected:
            return builtInVPN.isLoopbackReachable ? "外部回环已连通" : "未连接"
        case .invalid:
            return builtInVPN.isLoopbackReachable ? "外部回环已连通" : "未配置"
        @unknown default:
            return builtInVPN.isLoopbackReachable ? "外部回环已连通" : "未知"
        }
    }

    private var vpnStatusColor: Color {
        if builtInVPN.status == .connected || builtInVPN.isLoopbackReachable {
            return .green
        }
        if builtInVPN.status == .connecting || builtInVPN.status == .reasserting {
            return .blue
        }
        return .orange
    }

    private var vpnDescriptionText: String {
        if builtInVPN.status == .connected {
            return "内置本地回环隧道运行正常，可用于连接本机并模拟定位。"
        }
        if builtInVPN.isLoopbackReachable {
            return "已检测到外部回环（如 StosVPN 或代理回环规则）可用，无需启动内置 VPN。"
        }
        return "启动内置本地回环服务或开启外部回环 VPN 后即可进行位置模拟。"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    appHeaderCard

                    settingsSection(title: "连接与服务") {
                        pairingFileCard
                        locationServiceCard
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
                    DispatchQueue.main.async {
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
                            }
                        }
                    }

                    RunLoop.current.add(progressTimer, forMode: .common)
                    DispatchQueue.main.async {
                        startTunnelInBackground()
                    }
                } catch {
                    break
                }
            case .failure:
                break
            }
        }
        .overlay { if isImportingFile { importBusyOverlay } }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ShowPairingFilePicker"))) { _ in
            isShowingPairingFilePicker = true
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
                    Text(hasPairingFile ? "已导入，可用于建立本地设备隧道。" : "尚未导入配对文件，请先导入。")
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

            HStack(spacing: 10) {
                Button {
                    isShowingPairingFilePicker = true
                } label: {
                    Label(hasPairingFile ? "重新导入" : "导入配对文件", systemImage: "doc.badge.plus")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .nativePrimaryButton(tint: .blue, controlSize: .regular)

                if hasPairingFile {
                    ShareLink(item: PairingFileStore.prepareURL()) {
                        Label("导出", systemImage: "square.and.arrow.up")
                            .font(.subheadline.weight(.semibold))
                    }
                    .nativeSecondaryButton(tint: .blue, controlSize: .regular)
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
                        Label("断开定位服务", systemImage: "lock.slash")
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
        }
        .padding(16)
        .background(cardBackground)
    }

    // MARK: - 后台保活卡

    private var backgroundKeepAliveCard: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                iconBadge(systemName: "speaker.wave.2.fill", color: .indigo)
                Toggle(isOn: $keepAliveAudio) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("静音音频")
                            .font(.subheadline.weight(.medium))
                        Text("播放无声频让 iOS 持续保留应用在后台运行。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(.blue)
                .onChange(of: keepAliveAudio) { _, enabled in
                    if enabled { BackgroundAudioManager.shared.start() }
                    else { BackgroundAudioManager.shared.stop() }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)

            Divider()
                .padding(.leading, 62)

            HStack(spacing: 12) {
                iconBadge(systemName: "location.fill", color: .blue)
                Toggle(isOn: $keepAliveLocation) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("后台定位")
                            .font(.subheadline.weight(.medium))
                        Text("在需要保持活动时使用低精度定位维持后台运行。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(.blue)
                .onChange(of: keepAliveLocation) { _, enabled in
                    if enabled { BackgroundLocationManager.shared.start() }
                    else { BackgroundLocationManager.shared.stop() }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
        }
        .background(cardBackground)
    }

    // MARK: - 帮助链接卡

    private var helpLinksCard: some View {
        VStack(spacing: 0) {
            Link(destination: URL(string: "https://github.com/StephenDev0/StikDebug-Guide/blob/main/pairing_file.md")!) {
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
