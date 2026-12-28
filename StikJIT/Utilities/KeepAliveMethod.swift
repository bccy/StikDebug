//
//  KeepAliveMethod.swift
//  StikDebug
//

import Foundation

enum KeepAliveMethod: String, CaseIterable, Identifiable {
    case liveActivities
    case silentAudio
    case backgroundLocation

    static let storageKey = "keepAliveMethod"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .liveActivities: return "灵动岛 + 后台保活"
        case .silentAudio: return "仅静音音频"
        case .backgroundLocation: return "后台定位"
        }
    }

    var description: String {
        switch self {
        case .liveActivities:
            return "切到后台模拟或配对时在灵动岛显示状态与控制按钮，并配合低功耗静音保活。"
        case .silentAudio:
            return "仅在后台模拟或配对期间播放无声音频维持运行，前台与待机自动关闭。"
        case .backgroundLocation:
            return "仅在后台模拟或配对期间启用低精度定位保活，需授予「始终」定位权限。"
        }
    }

    var systemImage: String {
        switch self {
        case .liveActivities: return "sparkles.rectangle.stack.fill"
        case .silentAudio: return "speaker.wave.2.fill"
        case .backgroundLocation: return "location.fill"
        }
    }

    static var defaultMethod: Self {
        KeepAliveLiveActivity.isAvailable ? .liveActivities : .silentAudio
    }

    static var current: Self {
        UserDefaults.standard.string(forKey: storageKey)
            .flatMap(Self.init(rawValue:)) ?? defaultMethod
    }

    static func migrateSelection() {
        let defaults = UserDefaults.standard
        if let stored = defaults.string(forKey: storageKey),
           let method = Self(rawValue: stored) {
            if method == .liveActivities, !KeepAliveLiveActivity.isAvailable {
                defaults.set(Self.silentAudio.rawValue, forKey: storageKey)
            }
            return
        }

        if defaults.object(forKey: "keepAliveAudio") == nil,
           defaults.object(forKey: "keepAliveLocation") == nil {
            defaults.set(defaultMethod.rawValue, forKey: storageKey)
            return
        }

        let audioWasEnabled = defaults.object(forKey: "keepAliveAudio") as? Bool ?? true
        let locationWasEnabled = defaults.object(forKey: "keepAliveLocation") as? Bool ?? true
        let method: Self
        if KeepAliveLiveActivity.isAvailable {
            method = .liveActivities
        } else if !audioWasEnabled, locationWasEnabled {
            method = .backgroundLocation
        } else {
            method = .silentAudio
        }
        defaults.set(method.rawValue, forKey: storageKey)
    }

    static func select(_ method: Self) {
        let previous = current
        guard method != previous, method != .liveActivities || KeepAliveLiveActivity.isAvailable else { return }
        UserDefaults.standard.set(method.rawValue, forKey: storageKey)

        switch previous {
        case .silentAudio:
            BackgroundAudioManager.shared.configurationDidChange()
        case .backgroundLocation:
            BackgroundLocationManager.shared.configurationDidChange()
        case .liveActivities:
            KeepAliveLiveActivity.endActiveSessions()
            if method != .silentAudio {
                BackgroundAudioManager.shared.configurationDidChange()
            }
        }

        switch method {
        case .silentAudio:
            BackgroundAudioManager.shared.configurationDidChange()
        case .backgroundLocation:
            BackgroundLocationManager.shared.requestAuthorizationIfNeeded()
            BackgroundLocationManager.shared.configurationDidChange()
        case .liveActivities:
            BackgroundAudioManager.shared.configurationDidChange()
        }
    }
}
