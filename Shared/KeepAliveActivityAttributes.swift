//
//  KeepAliveActivityAttributes.swift
//  StikDebug
//

import ActivityKit
import Foundation

struct KeepAliveActivityAttributes: ActivityAttributes {
    enum Work: String, Codable, Hashable {
        case pairingSetup
        case pairingConfirmation
        case paired
        case location
        case route

        var title: String {
            switch self {
            case .pairingSetup, .pairingConfirmation:
                return "正在本机配对"
            case .paired:
                return "本机配对成功"
            case .location:
                return "正在模拟位置"
            case .route:
                return "正在模拟路线"
            }
        }

        var systemImage: String {
            switch self {
            case .pairingSetup, .pairingConfirmation:
                return "link"
            case .paired:
                return "checkmark.circle.fill"
            case .location:
                return "location.fill"
            case .route:
                return "point.topleft.down.curvedto.point.bottomright.up"
            }
        }

        var detail: String? {
            switch self {
            case .pairingSetup:
                return "前往「设置 → 隐私与安全性 → 开发者模式」，点击「Pair with StikDebug」。"
            case .pairingConfirmation:
                return "请按系统设置中的提示完成确认（如有提示请输入锁屏密码）。"
            case .paired:
                return "新配对凭证已自动保存，可返回 StikDebug 开始模拟定位。"
            case .route:
                return "可在灵动岛直接查看路线进度或暂停/停止模拟。"
            case .location:
                return nil
            }
        }

        var isComplete: Bool {
            self == .paired
        }
    }

    struct RouteMetrics: Codable, Hashable {
        let distance: Double
        let duration: TimeInterval
    }

    struct ContentState: Codable, Hashable {
        let work: Work
        var detail: String? = nil
        var isPaused: Bool? = nil
        var routeProgress: Double? = nil
        var routeMetrics: RouteMetrics? = nil
    }
}
