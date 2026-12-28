//
//  LocationActionCards.swift
//  StikDebug
//

import SwiftUI
import CoreLocation
import NetworkExtension

// MARK: - 液态玻璃表面与原生 iOS 按钮样式（兼容 iOS 26 与 iOS 17.4+）

struct GlassCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 28

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26, *) {
            content
                .glassEffect(in: .rect(cornerRadius: cornerRadius))
                .overlay(
                    shape.strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
                        .allowsHitTesting(false)
                )
                .shadow(color: .black.opacity(0.20), radius: 20, x: 0, y: 10)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(
                    shape.strokeBorder(Color.white.opacity(0.20), lineWidth: 0.75)
                        .allowsHitTesting(false)
                )
                .shadow(color: .black.opacity(0.22), radius: 20, x: 0, y: 10)
        }
    }
}

struct GlassPillButtonModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content
                .glassEffect(in: Capsule())
                .overlay(
                    Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
                        .allowsHitTesting(false)
                )
                .shadow(color: .black.opacity(0.14), radius: 8, x: 0, y: 3)
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75)
                        .allowsHitTesting(false)
                )
                .shadow(color: .black.opacity(0.16), radius: 8, x: 0, y: 3)
        }
    }
}

/// 原生 iOS 主操作胶囊按钮（iOS 26 用 `.glassProminent`，低版本用 `.borderedProminent`）
struct NativePrimaryButtonModifier: ViewModifier {
    var tint: Color = .accentColor
    var controlSize: ControlSize = .large

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .controlSize(controlSize)
                .tint(tint)
        } else {
            content
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(controlSize)
                .tint(tint)
        }
    }
}

/// 原生 iOS 次级操作胶囊按钮（iOS 26 用 `.glass`，低版本用 `.bordered`）
struct NativeSecondaryButtonModifier: ViewModifier {
    var tint: Color? = nil
    var controlSize: ControlSize = .large

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            if let tint {
                content
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .controlSize(controlSize)
                    .tint(tint)
            } else {
                content
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .controlSize(controlSize)
            }
        } else {
            if let tint {
                content
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(controlSize)
                    .tint(tint)
            } else {
                content
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(controlSize)
            }
        }
    }
}

extension View {
    func nativePrimaryButton(tint: Color = .accentColor, controlSize: ControlSize = .large) -> some View {
        modifier(NativePrimaryButtonModifier(tint: tint, controlSize: controlSize))
    }

    func nativeSecondaryButton(tint: Color? = nil, controlSize: ControlSize = .large) -> some View {
        modifier(NativeSecondaryButtonModifier(tint: tint, controlSize: controlSize))
    }
}

// MARK: - 左上角就绪状态胶囊 & 诊断弹窗

enum LocationReadinessState {
    case ready
    case simulating
    case navigating
    case connecting
    case checking
    case cellularBlocked
    case needsPairing
    case disconnected

    var title: String {
        switch self {
        case .ready: return "就绪"
        case .simulating: return "模拟中"
        case .navigating: return "导航中"
        case .connecting: return "连接中"
        case .checking: return "检测中"
        case .cellularBlocked: return "蜂窝受限"
        case .needsPairing: return "未配对"
        case .disconnected: return "未连接"
        }
    }

    var dotColor: Color {
        switch self {
        case .ready, .navigating: return .green
        case .simulating, .connecting: return .blue
        case .checking: return .secondary
        case .cellularBlocked, .needsPairing, .disconnected: return .orange
        }
    }

    var headline: String {
        switch self {
        case .ready: return "定位模拟已就绪"
        case .simulating: return "正在模拟固定位置"
        case .navigating: return "正在模拟路线导航"
        case .connecting: return "正在连接回环服务…"
        case .checking: return "正在检测连接状态…"
        case .cellularBlocked: return "当前处于移动数据网络"
        case .needsPairing: return "尚未导入设备配对文件"
        case .disconnected: return "回环服务尚未连通"
        }
    }

    var detailMessage: String {
        switch self {
        case .ready:
            return "配对文件与本机回环均已就绪，点击地图任意位置即可开始模拟。"
        case .simulating:
            return "设备当前正在上报模拟位置，停止后将自动恢复真实定位。"
        case .navigating:
            return "设备正在沿规划路径移动，可随时暂停或停止恢复真实位置。"
        case .connecting:
            return "正在检测外部回环并自动启动内置本地回环服务，请稍候。"
        case .checking:
            return "正在检测本机回环连通性与内置定位服务状态。"
        case .cellularBlocked:
            return "蜂窝移动数据下启动模拟需先短暂关闭蜂窝或开启飞行模式，定位生效后即可恢复。"
        case .needsPairing:
            return "请先导入本机配对文件，否则无法建立设备隧道。"
        case .disconnected:
            return "未检测到可用回环，请启动内置定位服务或开启外部回环 VPN 后重试。"
        }
    }
}

struct ReadinessStatusPill: View {
    let state: LocationReadinessState
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 7) {
                Circle()
                    .fill(state.dotColor)
                    .frame(width: 8, height: 8)
                    .shadow(color: state.dotColor.opacity(0.55), radius: 3)

                Text(state.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 13)
            .frame(height: 36)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .modifier(GlassPillButtonModifier())
    }
}

struct ReadinessDetailSheet: View {
    @Environment(\.dismiss) private var dismiss

    let state: LocationReadinessState
    let pairingExists: Bool
    let vpnStatus: NEVPNStatus
    let isLoopbackReachable: Bool
    let usesWiFi: Bool
    let usesCellular: Bool
    let isSimulating: Bool
    let isNavigating: Bool
    let isRefreshing: Bool
    let onRefresh: () -> Void
    let onConnectVPN: () -> Void
    let onImportPairing: () -> Void

    private var loopbackValueText: String {
        if vpnStatus == .connected {
            return "内置 VPN 已连接"
        }
        if vpnStatus == .connecting || vpnStatus == .reasserting || state == .connecting {
            return "内置 VPN 连接中…"
        }
        if isLoopbackReachable {
            return "外部回环已连通"
        }
        return "未连通"
    }

    private var loopbackOK: Bool {
        vpnStatus == .connected || isLoopbackReachable
    }

    private var networkValueText: String {
        if usesWiFi {
            return "Wi-Fi（正常）"
        }
        if usesCellular {
            return "移动数据（需临时关蜂窝 / 飞行模式）"
        }
        return "飞行模式 / 离线（可模拟）"
    }

    private var networkOK: Bool {
        !(usesCellular && !usesWiFi)
    }

    private var simulationValueText: String {
        if isNavigating { return "路线导航中" }
        if isSimulating { return "固定位置模拟中" }
        return "待机"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        ZStack {
                            Circle()
                                .fill(state.dotColor.opacity(0.16))
                                .frame(width: 44, height: 44)
                            Circle()
                                .fill(state.dotColor)
                                .frame(width: 14, height: 14)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(state.headline)
                                .font(.headline)
                            Text(state.detailMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("状态明细") {
                    statusRow(
                        icon: "doc.badge.gearshape",
                        title: "配对文件",
                        value: pairingExists ? "已导入" : "未导入",
                        isGood: pairingExists
                    )

                    statusRow(
                        icon: "network.badge.shield.half.filled",
                        title: "回环通道",
                        value: loopbackValueText,
                        isGood: loopbackOK
                    )

                    statusRow(
                        icon: usesWiFi ? "wifi" : (usesCellular ? "antenna.radiowaves.left.and.right" : "airplane"),
                        title: "网络环境",
                        value: networkValueText,
                        isGood: networkOK
                    )

                    statusRow(
                        icon: "location.viewfinder",
                        title: "模拟状态",
                        value: simulationValueText,
                        isGood: true
                    )
                }

                Section {
                    Button {
                        onRefresh()
                    } label: {
                        HStack {
                            Label("重新检测状态", systemImage: "arrow.clockwise")
                            Spacer()
                            if isRefreshing {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    }
                    .disabled(isRefreshing)

                    if !pairingExists {
                        Button {
                            dismiss()
                            onImportPairing()
                        } label: {
                            Label("前往导入配对文件", systemImage: "doc.badge.plus")
                        }
                    }

                    if !loopbackOK {
                        Button {
                            onConnectVPN()
                        } label: {
                            Label("启动内置定位服务", systemImage: "lock.shield")
                        }
                        .disabled(isRefreshing)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(.compact)
            .contentMargins(.top, 4, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .navigationTitle("连接与就绪状态")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func statusRow(icon: String, title: String, value: String, isGood: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(isGood ? Color.blue : Color.orange)
                .frame(width: 22)
            Text(title)
            Spacer()
            Text(value)
                .font(.subheadline)
                .foregroundStyle(isGood ? Color.secondary : Color.orange)
                .multilineTextAlignment(.trailing)
        }
    }
}

// MARK: - 蜂窝数据居中悬浮液态玻璃引导卡

struct CellularSimulationGuideCard: View {
    let phase: CellularGuidePhase
    let isVPNReady: Bool
    let isVPNConnecting: Bool
    let hasInstalledShortcut: Bool
    let onInstallShortcut: () -> Void
    let onRunShortcut: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch phase {
            case .waitingForOffline:
                waitingForOfflineContent
            case .applying:
                applyingContent
            case .waitingForRestore:
                waitingForRestoreContent
            }
        }
        .padding(20)
        .frame(maxWidth: 336)
        .modifier(GlassCardModifier(cornerRadius: 28))
        .animation(.spring(response: 0.30, dampingFraction: 0.86), value: phase)
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: hasInstalledShortcut)
    }

    private var waitingForOfflineContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Color.blue.opacity(0.16))
                        .frame(width: 38, height: 38)
                    Image(systemName: "airplane")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.blue)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("移动数据定位")
                        .font(.headline.weight(.semibold))

                    HStack(spacing: 5) {
                        if isVPNReady {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 7, height: 7)
                            Text("回环已就绪")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if isVPNConnecting {
                            ProgressView()
                                .controlSize(.mini)
                            Text("正在预热回环…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 7, height: 7)
                            Text("正在准备回环…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer(minLength: 8)

                dismissCircleButton
            }

            Text(hasInstalledShortcut
                 ? "点击下方按钮一键自动切网完成定位，也可手动关闭蜂窝或开启飞行模式。"
                 : "首次请先导入快捷指令，之后一键自动开关蜂窝完成定位；也可手动切网。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if hasInstalledShortcut {
                Button(action: onRunShortcut) {
                    Label("一键切网定位", systemImage: "bolt.fill")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                .nativePrimaryButton(tint: .blue, controlSize: .large)
            } else {
                HStack(spacing: 10) {
                    Button(action: onInstallShortcut) {
                        Label("导入指令", systemImage: "square.and.arrow.down")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                    }
                    .nativeSecondaryButton(tint: .blue, controlSize: .large)
                    .fixedSize(horizontal: true, vertical: false)

                    Button(action: onRunShortcut) {
                        Label("一键切网", systemImage: "bolt.fill")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                    }
                    .nativePrimaryButton(tint: .blue, controlSize: .large)
                }
            }
        }
    }

    private var applyingContent: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.regular)
            Text("正在写入模拟位置…")
                .font(.headline.weight(.semibold))
            Text("请保持当前网络状态，即将自动恢复")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    private var waitingForRestoreContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Color.green.opacity(0.16))
                        .frame(width: 38, height: 38)
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(.green)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("定位已生效")
                        .font(.headline.weight(.semibold))

                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("恢复网络后自动关闭")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 8)

                dismissCircleButton
            }

            Button(action: onDismiss) {
                Text("完成")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .nativePrimaryButton(tint: .green, controlSize: .large)
        }
    }

    private var dismissCircleButton: some View {
        Button(action: onDismiss) {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 30, height: 30)
                .background(Color.primary.opacity(0.08), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("关闭")
    }
}

// MARK: - 点击选点后弹出的悬浮毛玻璃操作卡片（Roam Control 风格 + 原生 iOS 按钮）

struct SelectedLocationCard: View {
    let title: String
    let subtitle: String
    let coordinateText: String
    let isResolvingAddress: Bool
    let isBookmarked: Bool
    let hasActiveSimulation: Bool
    let isSelectedPointSimulated: Bool
    let canSimulate: Bool
    let isBusy: Bool
    @Binding var travelMode: RouteTravelMode
    @Binding var isCollapsed: Bool
    @Binding var isRouteSectionExpanded: Bool
    @State private var didCopyAddress = false

    let onCopy: () -> Void
    let onToggleBookmark: () -> Void
    let onClose: () -> Void
    let onStartSimulation: () -> Void
    let onStopSimulation: () -> Void
    let onPreviewRoute: () -> Void
    let onDrawRoute: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if isCollapsed {
                collapsedBar
            } else {
                expandedContent
            }
        }
        .modifier(GlassCardModifier(cornerRadius: isCollapsed ? 22 : 28))
        .simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onEnded { value in
                    let dy = value.translation.height
                    let dx = abs(value.translation.width)
                    guard abs(dy) > dx else { return }
                    if !isCollapsed && dy > 28 {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                            isCollapsed = true
                        }
                    } else if isCollapsed && dy < -24 {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                            isCollapsed = false
                        }
                    }
                }
        )
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: isCollapsed)
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: isRouteSectionExpanded)
    }

    private var collapsedBar: some View {
        HStack(spacing: 10) {
            Button {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                    isCollapsed = false
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Image(systemName: "mappin.and.ellipse")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.blue)
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(minHeight: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isSelectedPointSimulated {
                Button(role: .destructive, action: onStopSimulation) {
                    Text("停止")
                        .font(.subheadline.weight(.semibold))
                }
                .nativePrimaryButton(tint: .red, controlSize: .small)
                .disabled(isBusy)
            } else {
                Button(action: onStartSimulation) {
                    Text(hasActiveSimulation ? "更新" : "模拟")
                        .font(.subheadline.weight(.semibold))
                }
                .nativePrimaryButton(tint: .blue, controlSize: .small)
                .disabled(!canSimulate || isBusy)
            }

            closeCircleButton
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var expandedContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 顶部整行满宽折叠热区（支持点击与下滑）
            Button {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                    isCollapsed = true
                }
            } label: {
                HStack {
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 2)
            .padding(.bottom, -6)

            // 头部：大头针 + 地点名/地址 + 复制 + 收藏 + 关闭
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "mappin.and.ellipse")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(.blue)
                    .frame(width: 30, height: 34)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if subtitle.isEmpty && !isResolvingAddress {
                            Button {
                                onCopy()
                                didCopyAddress = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                                    didCopyAddress = false
                                }
                            } label: {
                                Image(systemName: didCopyAddress ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(didCopyAddress ? Color.green : Color.blue)
                                    .frame(width: 26, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if !subtitle.isEmpty || isResolvingAddress {
                        HStack(spacing: 6) {
                            if !subtitle.isEmpty {
                                Text(subtitle)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            } else {
                                Text("正在获取地址…")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            if isResolvingAddress {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Button {
                                    onCopy()
                                    didCopyAddress = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                                        didCopyAddress = false
                                    }
                                } label: {
                                    Image(systemName: didCopyAddress ? "checkmark" : "doc.on.doc")
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(didCopyAddress ? Color.green : Color.blue)
                                        .frame(width: 26, height: 24)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                Spacer(minLength: 4)

                HStack(spacing: 8) {
                    Button(action: onToggleBookmark) {
                        Image(systemName: isBookmarked ? "heart.fill" : "heart")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundStyle(isBookmarked ? Color.red : Color.secondary)
                            .frame(width: 34, height: 34)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)

                    closeCircleButton
                }
            }

            // 原生 iOS 主操作按钮：启动模拟位置 / 更新位置 / 停止模拟
            primaryActionArea

            // 模拟导航区（默认折叠）
            VStack(alignment: .leading, spacing: 12) {
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        isRouteSectionExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "point.topleft.down.curvedto.point.bottomright.up")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text("模拟导航")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Spacer()
                        HStack(spacing: 4) {
                            Text(travelMode.title)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .rotationEffect(.degrees(isRouteSectionExpanded ? 0 : -90))
                        }
                    }
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isRouteSectionExpanded {
                    // 三段式出行方式玻璃选择器（步行 / 骑行 / 驾车）
                    TravelModeSegmentedPicker(selection: $travelMode)

                    // 当前出行方式说明
                    VStack(alignment: .leading, spacing: 3) {
                        Text(travelMode.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(travelMode.descriptionText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    // 双原生胶囊操作按钮：绘制路线 + 预览路线
                    HStack(spacing: 10) {
                        Button(action: onDrawRoute) {
                            Label("绘制路线", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .nativeSecondaryButton(tint: .blue, controlSize: .large)
                        .disabled(isBusy)

                        Button(action: onPreviewRoute) {
                            Label("预览路线", systemImage: travelMode.icon)
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .nativeSecondaryButton(tint: .blue, controlSize: .large)
                        .disabled(isBusy)
                    }
                }
            }
            .padding(.top, 2)

            // 底部温和提示
            Text(hasActiveSimulation ? "当前正在模拟定位。停止将恢复此 iPhone 的真实位置。" : "准备好时开始。停止将恢复此 iPhone 的真实位置。")
                .font(.caption)
                .foregroundStyle(.secondary.opacity(0.85))
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .padding(.bottom, 16)
    }

    @ViewBuilder
    private var primaryActionArea: some View {
        if isSelectedPointSimulated {
            Button(role: .destructive, action: onStopSimulation) {
                HStack(spacing: 8) {
                    if isBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 13, weight: .bold))
                    }
                    Text("停止模拟并恢复真实位置")
                        .font(.headline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
            }
            .nativePrimaryButton(tint: .red, controlSize: .large)
            .disabled(isBusy)
        } else if hasActiveSimulation {
            HStack(spacing: 10) {
                Button(role: .destructive, action: onStopSimulation) {
                    Label("停止", systemImage: "stop.fill")
                        .font(.subheadline.weight(.semibold))
                }
                .nativeSecondaryButton(tint: .red, controlSize: .large)
                .disabled(isBusy)

                Button(action: onStartSimulation) {
                    HStack(spacing: 8) {
                        if isBusy {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "paperplane.fill")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        Text("更新模拟位置")
                            .font(.headline.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                }
                .nativePrimaryButton(tint: .blue, controlSize: .large)
                .disabled(!canSimulate || isBusy)
            }
        } else {
            Button(action: onStartSimulation) {
                HStack(spacing: 8) {
                    if isBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "paperplane.fill")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    Text("启动模拟位置")
                        .font(.headline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
            }
            .nativePrimaryButton(tint: .blue, controlSize: .large)
            .disabled(!canSimulate || isBusy)
        }
    }

    private var closeCircleButton: some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 30, height: 30)
                .background(Color.primary.opacity(0.11), in: Circle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 三段式出行方式玻璃选择器

struct TravelModeSegmentedPicker: View {
    @Environment(\.colorScheme) private var colorScheme
    @Binding var selection: RouteTravelMode
    var isCompact: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            ForEach(RouteTravelMode.allCases) { mode in
                let isSelected = selection == mode
                Button {
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                        selection = mode
                    }
                } label: {
                    Group {
                        if isCompact {
                            HStack(spacing: 5) {
                                Image(systemName: mode.icon)
                                    .font(.system(size: 13, weight: .semibold))
                                Text(mode.title)
                                    .font(.caption.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 34)
                        } else {
                            VStack(spacing: 5) {
                                Image(systemName: mode.icon)
                                    .font(.system(size: 18, weight: .medium))
                                Text(mode.title)
                                    .font(.caption.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 56)
                        }
                    }
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: isCompact ? 11 : 13, style: .continuous)
                                .fill(colorScheme == .dark ? Color.white.opacity(0.16) : Color.white.opacity(0.85))
                                .overlay(
                                    RoundedRectangle(cornerRadius: isCompact ? 11 : 13, style: .continuous)
                                        .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.24 : 0.60), lineWidth: 0.75)
                                        .allowsHitTesting(false)
                                )
                                .shadow(color: .black.opacity(colorScheme == .dark ? 0 : 0.08), radius: 4, y: 2)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(
            RoundedRectangle(cornerRadius: isCompact ? 14 : 17, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: isCompact ? 14 : 17, style: .continuous)
                        .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.16 : 0.35), lineWidth: 0.75)
                        .allowsHitTesting(false)
                )
        )
    }
}

// MARK: - 手动绘制路线悬浮卡片

struct ManualRouteDrawingCard: View {
    let pointCount: Int
    let distanceText: String?
    @Binding var travelMode: RouteTravelMode
    let onUndo: () -> Void
    let onClear: () -> Void
    let onFinish: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "point.topleft.down.curvedto.point.bottomright.up")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.blue)
                Text("绘制路线")
                    .font(.headline.weight(.semibold))
                Spacer()
                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 30)
                        .background(Color.primary.opacity(0.11), in: Circle())
                }
                .buttonStyle(.plain)
            }

            Text(pointCount < 2
                 ? "点击地图依次添加路径点（已选 \(pointCount) 个点，至少需要 2 个点）"
                 : "已选 \(pointCount) 个路径点\(distanceText.map { " • \($0)" } ?? "")")
                .font(.caption)
                .foregroundStyle(.secondary)

            TravelModeSegmentedPicker(selection: $travelMode, isCompact: true)

            HStack(spacing: 8) {
                Button(action: onUndo) {
                    Label("撤销", systemImage: "arrow.uturn.backward")
                        .font(.subheadline.weight(.semibold))
                }
                .nativeSecondaryButton(controlSize: .regular)
                .disabled(pointCount == 0)

                Button(action: onClear) {
                    Text("清空")
                        .font(.subheadline.weight(.semibold))
                }
                .nativeSecondaryButton(controlSize: .regular)
                .disabled(pointCount == 0)

                Button(action: onFinish) {
                    Text("预览路线")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .nativePrimaryButton(tint: .blue, controlSize: .regular)
                .disabled(pointCount < 2)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .modifier(GlassCardModifier(cornerRadius: 26))
    }
}

// MARK: - 路线预览与模拟导航悬浮毛玻璃卡片

struct RouteControlCard: View {
    let isManualRoute: Bool
    @Binding var travelMode: RouteTravelMode
    let statusText: String
    let summaryText: String?
    let isLoadingRoute: Bool
    let hasActiveSimulation: Bool
    let isRouteRunning: Bool
    let isRoutePaused: Bool
    let canStartRoute: Bool
    let isBusy: Bool

    let onModeChange: (RouteTravelMode) -> Void
    let onStartRoute: () -> Void
    let onTogglePause: () -> Void
    let onStop: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: isManualRoute ? "point.topleft.down.curvedto.point.bottomright.up" : travelMode.icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(isRouteRunning ? Color.green : Color.blue)

                VStack(alignment: .leading, spacing: 2) {
                    Text(isManualRoute ? "自定义\(travelMode.title)路线" : "\(travelMode.title)路线")
                        .font(.headline.weight(.semibold))
                    if let summaryText, !isLoadingRoute {
                        Text(summaryText)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        Text(statusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if !isBusy && !isRouteRunning {
                    Button(action: onCancel) {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 30, height: 30)
                            .background(Color.primary.opacity(0.11), in: Circle())
                    }
                    .buttonStyle(.plain)
                }
            }

            if isLoadingRoute {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在计算\(travelMode.title)路线…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if !isRouteRunning && !isBusy {
                TravelModeSegmentedPicker(selection: $travelMode, isCompact: true)
                    .onChange(of: travelMode) { _, newMode in
                        onModeChange(newMode)
                    }
            }

            HStack(spacing: 10) {
                if hasActiveSimulation {
                    Button(role: .destructive, action: onStop) {
                        Label("停止", systemImage: "stop.fill")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                    }
                    .nativeSecondaryButton(tint: .red, controlSize: .large)
                    .disabled(isBusy)
                }

                if isRouteRunning {
                    Button(action: onTogglePause) {
                        Label(isRoutePaused ? "继续" : "暂停", systemImage: isRoutePaused ? "play.fill" : "pause.fill")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                    }
                    .nativeSecondaryButton(controlSize: .large)

                    Button(action: {}) {
                        Label(isRoutePaused ? "已暂停" : "正在导航", systemImage: isRoutePaused ? "pause.circle.fill" : "location.north.fill")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                    }
                    .nativePrimaryButton(tint: isRoutePaused ? .orange : .green, controlSize: .large)
                    .allowsHitTesting(false)
                } else {
                    Button(action: onStartRoute) {
                        Label("开始模拟导航", systemImage: travelMode.icon)
                            .font(.headline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .nativePrimaryButton(tint: .blue, controlSize: .large)
                    .disabled(!canStartRoute)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .modifier(GlassCardModifier(cornerRadius: 26))
    }
}
