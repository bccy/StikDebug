//
//  KeepAliveWidget.swift
//  KeepAliveWidget
//

import ActivityKit
import SwiftUI
import WidgetKit

@main
struct KeepAliveWidget: Widget {
    private let accentBlue = Color(.displayP3, red: 0.20813, green: 0.42505, blue: 0.94629)

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: KeepAliveActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    workIcon(context)
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 38, height: 38)
                        .background(accentBlue.opacity(0.14), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .accessibilityHidden(true)

                    activityHeader(context, titleFont: .headline, inlineIcon: false)

                    Spacer(minLength: 6)

                    activityControls(context)
                }

                if let progress = visibleRouteProgress(context) {
                    routeFooter(context, progress: progress)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center, spacing: 8) {
                            activityHeader(context, titleFont: .headline, inlineIcon: true)

                            Spacer(minLength: 6)

                            activityControls(context)
                        }

                        if let progress = visibleRouteProgress(context) {
                            routeFooter(context, progress: progress)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 4)
                }
            } compactLeading: {
                if visibleRouteProgress(context) != nil, context.state.isPaused == true {
                    Image(systemName: "pause.fill")
                        .foregroundStyle(accentBlue)
                        .accessibilityLabel("已暂停")
                } else {
                    workIcon(context)
                        .font(.body.weight(.semibold))
                }
            } compactTrailing: {
                if let progress = visibleRouteProgress(context) {
                    Text(progress, format: .percent.precision(.fractionLength(0)))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .accessibilityLabel("路线进度")
                        .accessibilityValue(progress.formatted(.percent.precision(.fractionLength(0))))
                } else if context.state.isPaused == true, !context.isStale {
                    Image(systemName: "pause.fill")
                        .foregroundStyle(accentBlue)
                        .accessibilityLabel("已暂停")
                } else if context.state.work == .paired {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.green)
                } else if context.state.work == .pairingSetup || context.state.work == .pairingConfirmation {
                    Text("配对中")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(accentBlue)
                        .lineLimit(1)
                }
            } minimal: {
                workIcon(context)
            }
        }
    }

    private func workIcon(_ context: ActivityViewContext<KeepAliveActivityAttributes>) -> some View {
        Image(systemName: context.state.work.systemImage)
            .foregroundStyle(context.state.work == .paired ? .green : accentBlue)
            .accessibilityLabel(context.state.work.title)
    }

    private func activityHeader(
        _ context: ActivityViewContext<KeepAliveActivityAttributes>,
        titleFont: Font,
        inlineIcon: Bool
    ) -> some View {
        let isPausedRoute = !context.isStale && context.state.work == .route && context.state.isPaused == true
        let titleText: String
        if !context.isStale, context.state.routeProgress == 1 {
            titleText = "已到达终点"
        } else if isPausedRoute {
            titleText = "路线已暂停"
        } else {
            titleText = context.state.work.title
        }

        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if inlineIcon {
                    workIcon(context)
                        .font(.callout.weight(.semibold))
                        .accessibilityHidden(true)
                }
                Text(titleText)
                    .font(titleFont.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }

            headerSubtitle(context)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func headerSubtitle(_ context: ActivityViewContext<KeepAliveActivityAttributes>) -> some View {
        if context.isStale {
            Text("请返回 StikDebug")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else if let detail = context.state.detail, !detail.isEmpty {
            let isPairing = context.state.work == .pairingSetup || context.state.work == .pairingConfirmation
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(isPairing ? 3 : 1)
                .minimumScaleFactor(0.85)
        } else if let fallback = context.state.work.detail {
            Text(fallback)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
        }
    }

    private func routeFooter(
        _ context: ActivityViewContext<KeepAliveActivityAttributes>,
        progress: Double
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let metrics = context.state.routeMetrics {
                routeMetricsLabel(metrics, progress: progress)
            }
            routeProgressLine(progress)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func routeMetricsLabel(_ metrics: KeepAliveActivityAttributes.RouteMetrics, progress: Double) -> some View {
        let totalText = formattedDistance(metrics.distance)
        let durationText = formattedDuration(metrics.duration)
        let text: String
        if progress < 1 {
            let remainingText = formattedDistance(metrics.distance * max(0, 1 - progress))
            text = "剩余 \(remainingText) · 全程 \(totalText) · 约 \(durationText)"
        } else {
            text = "全程 \(totalText) · 约 \(durationText)"
        }
        return Text(text)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
    }

    private func formattedDistance(_ meters: Double) -> String {
        if meters >= 1000 {
            return String(format: "%.1f 公里", meters / 1000)
        }
        return "\(Int(meters.rounded())) 米"
    }

    private func formattedDuration(_ seconds: TimeInterval) -> String {
        let totalSeconds = max(1, Int(seconds.rounded()))
        if totalSeconds < 60 {
            return "\(totalSeconds) 秒"
        }
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        if hours > 0 {
            return minutes > 0 ? "\(hours) 小时 \(minutes) 分" : "\(hours) 小时"
        }
        return "\(max(1, minutes)) 分钟"
    }

    private func routeProgressLine(_ progress: Double) -> some View {
        let clamped = min(max(progress, 0), 1)
        let percentage = clamped.formatted(.percent.precision(.fractionLength(0)))
        return HStack(spacing: 8) {
            GeometryReader { geometry in
                let offset = max(0, geometry.size.width - 10) * clamped
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.secondary.opacity(0.3))
                        .frame(height: 3)
                    HStack {
                        Circle().fill(accentBlue).frame(width: 5, height: 5)
                        Spacer(minLength: 0)
                        Circle().fill(.secondary).frame(width: 5, height: 5)
                    }
                    Capsule()
                        .fill(accentBlue)
                        .frame(width: offset + 5, height: 3)
                    HStack(spacing: 0) {
                        Color.clear.frame(width: offset)
                        Circle().fill(accentBlue).frame(width: 10, height: 10)
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .frame(height: 14)
            Text(percentage)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("路线进度")
        .accessibilityValue(percentage)
    }

    @ViewBuilder
    private func activityControls(_ context: ActivityViewContext<KeepAliveActivityAttributes>) -> some View {
        if !context.isStale && (context.state.work == .location || context.state.work == .route) {
            HStack(spacing: 6) {
                let showPauseButton = context.state.work == .route && context.state.routeProgress != 1
                if showPauseButton {
                    let paused = context.state.isPaused == true
                    Button(intent: KeepAliveControlIntent(paused ? .resume : .pause, activityID: context.activityID)) {
                        Label(paused ? "继续" : "暂停", systemImage: paused ? "play.fill" : "pause.fill")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accentBlue)
                }

                Button(intent: KeepAliveControlIntent(.clear, activityID: context.activityID)) {
                    Label(showPauseButton ? "停止" : "停止模拟", systemImage: "stop.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint(.secondary)
            }
            .fixedSize(horizontal: true, vertical: false)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
        } else if context.state.work == .paired, let url = URL(string: "stikdebug://return") {
            Link(destination: url) {
                Label("返回", systemImage: "arrow.up.forward.app")
                    .font(.caption.weight(.semibold))
            }
            .fixedSize(horizontal: true, vertical: false)
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .tint(accentBlue)
        }
    }

    private func visibleRouteProgress(_ context: ActivityViewContext<KeepAliveActivityAttributes>) -> Double? {
        !context.isStale && context.state.work == .route ? context.state.routeProgress : nil
    }
}
