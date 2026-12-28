//
//  DeviceConnectionContext.swift
//  StikJIT
//
//  Created by Stephen.
//

import Foundation

enum DeviceConnectionContext {
    static let localTunnelIPAddress = "10.7.0.0"
    static let defaultTargetIPAddress = "10.7.0.1"
    static let remotePairingPortKey = "remotePairingPort"

    struct Configuration: Equatable {
        let targetIPAddress: String
        let portOverride: String
        let pairingFileURL: URL
        private let fileNumber: UInt64?
        private let modificationDate: Date?
        private let fileSize: UInt64?

        init() {
            targetIPAddress = DeviceConnectionContext.targetIPAddress
            portOverride = UserDefaults.standard.string(forKey: DeviceConnectionContext.remotePairingPortKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let url = PairingFileStore.prepareURL()
            pairingFileURL = url
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            fileNumber = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
            modificationDate = attributes?[.modificationDate] as? Date
            fileSize = (attributes?[.size] as? NSNumber)?.uint64Value
        }
    }

    static var targetIPAddress: String {
        defaultTargetIPAddress
    }

    static var isOnDevicePairingSupported: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
    }
}
