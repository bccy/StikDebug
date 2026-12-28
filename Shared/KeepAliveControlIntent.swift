//
//  KeepAliveControlIntent.swift
//  StikDebug
//

import AppIntents
import Foundation

enum KeepAliveControl: String, AppEnum {
    case pause
    case resume
    case clear

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "灵动岛定位控制"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .pause: "暂停路线模拟",
        .resume: "继续路线模拟",
        .clear: "停止模拟位置"
    ]
}

struct KeepAliveControlIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "控制 StikDebug 定位模拟"
    static let openAppWhenRun = false
    static let isDiscoverable = false

    @Parameter(title: "活动标识") var activityID: String
    @Parameter(title: "操作") var control: KeepAliveControl

    init() {}

    init(_ control: KeepAliveControl, activityID: String) {
        self.control = control
        self.activityID = activityID
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !KEEP_ALIVE_WIDGET
        switch control {
        case .pause:
            LocationSimulationSession.shared.setPausedFromLiveActivity(true, activityID: activityID)
        case .resume:
            LocationSimulationSession.shared.setPausedFromLiveActivity(false, activityID: activityID)
        case .clear:
            await LocationSimulationSession.shared.stopFromLiveActivity(activityID: activityID)
        }
        #endif
        return .result()
    }
}
