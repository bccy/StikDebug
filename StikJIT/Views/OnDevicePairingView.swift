//
//  OnDevicePairingView.swift
//  StikDebug
//

import SwiftUI
import UIKit

struct OnDevicePairingView: View {
    @ObservedObject var service: OnDevicePairingService
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            content
        }
        .navigationTitle("本机免电脑配对")
        .navigationBarTitleDisplayMode(.inline)
        .animation(.default, value: service.phase)
        .onDisappear {
            if service.phase.isRunning {
                service.cancel()
            } else {
                service.reset()
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch service.phase {
        case .idle:
            Section {
                Button {
                    service.start()
                } label: {
                    Label("开始本机配对", systemImage: "iphone.radiowaves.left.and.right")
                        .font(.headline)
                }
                .disabled(!DeviceConnectionContext.isOnDevicePairingSupported)
            } footer: {
                if DeviceConnectionContext.isOnDevicePairingSupported {
                    Text("无需电脑或数据线，直接在本机生成并自动保存 RPPairing 凭证。若后续修改锁屏密码或大版本升级系统，重新执行一次即可。")
                } else {
                    Text("当前系统为 iOS \(UIDevice.current.systemVersion)。免电脑本机配对需要 iOS / iPadOS 27 及以上版本，较低版本请在电脑端生成配对文件后导入。")
                }
            }

            Section("操作预览") {
                guideStep(1, "点击上方「开始本机配对」，按提示允许「本地网络」权限。")
                guideStep(2, "点击「前往系统设置」，进入「隐私与安全性 → 开发者模式」。")
                guideStep(3, "在底部点击「Pair with \(service.hostname)」并按系统提示确认，完成后凭证会自动写入本应用。")
            }

        case .discovering:
            Section {
                HStack(spacing: 12) {
                    ProgressView()
                    VStack(alignment: .leading, spacing: 3) {
                        Text("正在等待本机连接…")
                            .font(.subheadline.weight(.medium))
                        Text(KeepAliveLiveActivity.isEnabled
                             ? "切往系统设置时，灵动岛将同步显示步骤提示。"
                             : "请切换到系统设置完成确认，本应用将在后台保持等待。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("接下来请按步骤操作") {
                Button(action: openPairingSettings) {
                    Label("打开系统设置", systemImage: "gear")
                        .font(.subheadline.weight(.semibold))
                }
                guideStep(1, "打开系统「设置」。")
                guideStep(2, "前往「隐私与安全性 → 开发者模式」。")
                guideStep(3, "点击「Pair with \(service.hostname)」完成授权确认。")
            }

            cancelSection

        case .waiting:
            Section {
                HStack(spacing: 12) {
                    ProgressView()
                    VStack(alignment: .leading, spacing: 3) {
                        Text("正在完成本机配对确认…")
                            .font(.subheadline.weight(.medium))
                        Text("如系统弹出锁屏密码确认框，请完成验证。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            cancelSection

        case .success(let name, let model):
            Section {
                Label("本机配对成功", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.green)
                    .font(.headline)
                if !name.isEmpty || !model.isEmpty {
                    Text([name, model].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Label("已自动保存并启用新配对文件", systemImage: "checkmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.green)
            }

            Section {
                if let exportURL = service.exportURL {
                    ShareLink(item: exportURL) {
                        Label("导出备份配对文件", systemImage: "square.and.arrow.up")
                    }
                }
                Button("完成并返回") {
                    service.reset()
                    dismiss()
                }
            } footer: {
                Text("新配对文件已自动生效，后台会自动重连本机隧道并按需检测 DDI 挂载状态。")
            }

        case .failed(let message):
            Section {
                Label("配对失败", systemImage: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                    .font(.headline)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            Section {
                Button("重试") {
                    service.reset()
                    service.start()
                }
                Button("返回", role: .cancel) {
                    service.reset()
                    dismiss()
                }
            }
        }
    }

    private var cancelSection: some View {
        Section {
            Button("取消配对", role: .cancel) {
                service.cancel()
            }
        }
    }

    private func openPairingSettings() {
        Task { @MainActor in
            service.prepareForOpeningSettings()
            let destinations = [
                "App-prefs:Privacy&path=DEVELOPER_MODE",
                "App-prefs:",
                UIApplication.openSettingsURLString
            ]
            for destination in destinations {
                if let url = URL(string: destination), await UIApplication.shared.open(url) {
                    service.didOpenPairingSettings()
                    return
                }
            }
        }
    }

    private func guideStep(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)")
                .font(.caption.bold())
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(.tint, in: Circle())
            Text(text)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
