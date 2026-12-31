//
//  KeepAliveMethod.swift
//  StikDebug
//

import Foundation

enum KeepAliveMethod: String, CaseIterable, Identifiable {
    case backgroundLocation
    case silentAudio

    static let storageKey = "keepAliveMethod"
    static let backgroundLocationEnabledKey = "keepAliveLocation"
    static let silentAudioEnabledKey = "keepAliveAudio"
    private static let dualMigrationKey = "keepAliveDualMigratedV1"

    var id: String { rawValue }

    var storageKeyForToggle: String {
        switch self {
        case .backgroundLocation: return Self.backgroundLocationEnabledKey
        case .silentAudio: return Self.silentAudioEnabledKey
        }
    }

    var title: String {
        switch self {
        case .backgroundLocation: return "后台定位"
        case .silentAudio: return "静音音频"
        }
    }

    var description: String {
        switch self {
        case .backgroundLocation:
            return "低精度定位保活"
        case .silentAudio:
            return "无声混音保活"
        }
    }

    var systemImage: String {
        switch self {
        case .backgroundLocation: return "location.fill"
        case .silentAudio: return "speaker.wave.2.fill"
        }
    }

    static var isBackgroundLocationEnabled: Bool {
        UserDefaults.standard.object(forKey: backgroundLocationEnabledKey) as? Bool ?? true
    }

    static var isSilentAudioEnabled: Bool {
        UserDefaults.standard.object(forKey: silentAudioEnabledKey) as? Bool ?? true
    }

    static func isEnabled(_ method: Self) -> Bool {
        switch method {
        case .backgroundLocation: return isBackgroundLocationEnabled
        case .silentAudio: return isSilentAudioEnabled
        }
    }

    static func migrateSelection() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: KeepAliveLiveActivity.enabledStorageKey) == nil {
            defaults.set(true, forKey: KeepAliveLiveActivity.enabledStorageKey)
        }

        // 从旧单选模式升级到「后台定位 + 静音音频」默认双保活（仅迁移一次，后续尊重用户手动开关）
        if !defaults.bool(forKey: dualMigrationKey) {
            if defaults.string(forKey: storageKey) == "liveActivities" {
                defaults.set(true, forKey: KeepAliveLiveActivity.enabledStorageKey)
            }
            defaults.set(true, forKey: backgroundLocationEnabledKey)
            defaults.set(true, forKey: silentAudioEnabledKey)
            defaults.set(true, forKey: dualMigrationKey)
            return
        }

        if defaults.object(forKey: backgroundLocationEnabledKey) == nil {
            defaults.set(true, forKey: backgroundLocationEnabledKey)
        }
        if defaults.object(forKey: silentAudioEnabledKey) == nil {
            defaults.set(true, forKey: silentAudioEnabledKey)
        }
    }

    static func setEnabled(_ enabled: Bool, for method: Self) {
        let defaults = UserDefaults.standard
        defaults.set(enabled, forKey: method.storageKeyForToggle)

        if method == .backgroundLocation && enabled {
            BackgroundLocationManager.shared.requestAuthorizationIfNeeded()
        }
        BackgroundAudioManager.shared.configurationDidChange()
        BackgroundLocationManager.shared.configurationDidChange()
    }

    static func toggle(_ method: Self) {
        setEnabled(!isEnabled(method), for: method)
    }
}
