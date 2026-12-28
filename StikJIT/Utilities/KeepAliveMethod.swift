//
//  KeepAliveMethod.swift
//  StikDebug
//

import Foundation

enum KeepAliveMethod: String, CaseIterable, Identifiable {
    case backgroundLocation
    case silentAudio

    static let storageKey = "keepAliveMethod"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .backgroundLocation: return "后台定位（推荐）"
        case .silentAudio: return "静音音频"
        }
    }

    var description: String {
        switch self {
        case .backgroundLocation:
            return "抗打断最强，不受通话、语音或游戏音频影响；仅后台模拟或配对时低功耗运行（需「始终」定位权限）。"
        case .silentAudio:
            return "无需「始终」定位权限，仅在后台模拟或配对期间播放无声音频维持运行，前台与待机自动关闭。"
        }
    }

    var systemImage: String {
        switch self {
        case .backgroundLocation: return "location.fill"
        case .silentAudio: return "speaker.wave.2.fill"
        }
    }

    static var defaultMethod: Self {
        .silentAudio
    }

    static var current: Self {
        UserDefaults.standard.string(forKey: storageKey)
            .flatMap(Self.init(rawValue:)) ?? defaultMethod
    }

    static func migrateSelection() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: KeepAliveLiveActivity.enabledStorageKey) == nil {
            defaults.set(true, forKey: KeepAliveLiveActivity.enabledStorageKey)
        }

        if let stored = defaults.string(forKey: storageKey) {
            if stored == "liveActivities" {
                defaults.set(true, forKey: KeepAliveLiveActivity.enabledStorageKey)
                defaults.set(Self.silentAudio.rawValue, forKey: storageKey)
                return
            }
            if Self(rawValue: stored) != nil {
                return
            }
        }

        let audioWasEnabled = defaults.object(forKey: "keepAliveAudio") as? Bool ?? true
        let locationWasEnabled = defaults.object(forKey: "keepAliveLocation") as? Bool ?? true
        let method: Self = (!audioWasEnabled && locationWasEnabled) ? .backgroundLocation : .silentAudio
        defaults.set(method.rawValue, forKey: storageKey)
    }

    static func select(_ method: Self) {
        let previous = current
        guard method != previous else { return }
        UserDefaults.standard.set(method.rawValue, forKey: storageKey)

        BackgroundAudioManager.shared.configurationDidChange()
        if method == .backgroundLocation {
            BackgroundLocationManager.shared.requestAuthorizationIfNeeded()
        }
        BackgroundLocationManager.shared.configurationDidChange()
    }
}
