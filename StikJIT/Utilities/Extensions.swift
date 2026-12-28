//
//  Extensions.swift
//  StikDebug
//
//  Created by s s on 2025/7/9.
//
import Foundation
import UniformTypeIdentifiers
import UIKit

enum PairingFileStore {
    /// 保留原有主文件名，确保覆盖安装后已有配对文件无缝延续。
    static let fileName = "rp_pairing_file.plist"
    private static let legacyFileName = "pairingFile.plist"
    static let supportedContentTypes: [UTType] = [
        UTType(filenameExtension: "mobiledevicepairing", conformingTo: .data)!,
        UTType(filenameExtension: "mobiledevicepair", conformingTo: .data)!,
        .propertyList
    ]

    static var url: URL {
        URL.documentsDirectory.appendingPathComponent(fileName)
    }

    private static var legacyDocumentsURL: URL {
        URL.documentsDirectory.appendingPathComponent(legacyFileName)
    }

    private static var legacyAppSupportDirectoryURL: URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pairing", isDirectory: true)
    }

    private static var legacyURLs: [URL] {
        [
            legacyDocumentsURL,
            legacyAppSupportDirectoryURL.appendingPathComponent(fileName),
            legacyAppSupportDirectoryURL.appendingPathComponent(legacyFileName)
        ]
    }

    @discardableResult
    static func prepareURL(fileManager: FileManager = .default) -> URL {
        let destination = url
        if !fileManager.fileExists(atPath: destination.path),
           let existingLegacy = legacyURLs.first(where: { fileManager.fileExists(atPath: $0.path) }) {
            do {
                try replaceItem(at: destination, with: existingLegacy, fileManager: fileManager)
            } catch {
                try? fileManager.moveItem(at: existingLegacy, to: destination)
            }
        }
        if fileManager.fileExists(atPath: destination.path) {
            removeLegacyCopies(fileManager: fileManager)
        }
        return destination
    }

    static func replace(with sourceURL: URL, fileManager: FileManager = .default) throws {
        let destination = url
        // 同路径保护：重选同一个文件时不做删除/覆盖，防止自删丢失凭证。
        if sourceURL.standardizedFileURL != destination.standardizedFileURL {
            try replaceItem(at: destination, with: sourceURL, fileManager: fileManager)
        }
        removeLegacyCopies(fileManager: fileManager)
    }

    static func importFromPicker(_ sourceURL: URL, fileManager: FileManager = .default) throws {
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        guard fileManager.fileExists(atPath: sourceURL.path) else {
            throw CocoaError(.fileNoSuchFile)
        }

        try replace(with: sourceURL, fileManager: fileManager)
    }

    static func remove(fileManager: FileManager = .default) throws {
        let destination = url
        removeLegacyCopies(fileManager: fileManager)
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        NotificationCenter.default.post(name: .pairingFileRemoved, object: nil)
    }

    private static func replaceItem(at destination: URL, with source: URL, fileManager: FileManager) throws {
        let temporary = destination
            .deletingLastPathComponent()
            .appendingPathComponent(UUID().uuidString + ".tmp")
        try? fileManager.removeItem(at: temporary)
        defer { try? fileManager.removeItem(at: temporary) }

        try fileManager.copyItem(at: source, to: temporary)
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)

        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: temporary, options: .usingNewMetadataOnly)
        } else {
            try fileManager.moveItem(at: temporary, to: destination)
        }
    }

    private static func removeLegacyCopies(fileManager: FileManager) {
        for legacyURL in legacyURLs where fileManager.fileExists(atPath: legacyURL.path) {
            try? fileManager.removeItem(at: legacyURL)
        }
    }
}

extension UIDocumentPickerViewController {
    @objc func fix_init(forOpeningContentTypes contentTypes: [UTType], asCopy: Bool) -> UIDocumentPickerViewController {
        return fix_init(forOpeningContentTypes: contentTypes, asCopy: true)
    }
}

extension Notification.Name {
    static let pairingFileImported = Notification.Name("PairingFileImported")
    static let pairingFileRemoved = Notification.Name("PairingFileRemoved")
    static let showPairingFilePicker = Notification.Name("ShowPairingFilePicker")
    static let showOnDevicePairing = Notification.Name("ShowOnDevicePairing")
    static let tunnelConnectionStateDidChange = Notification.Name("TunnelConnectionStateDidChange")
    static let locationTunnelConnected = Notification.Name("LocationTunnelConnected")
}
