//
//  DeveloperDiskImageService.swift
//  StikDebug
//

import Foundation

enum DeveloperDiskImage: String {
    case iOSPersonalized = "Xcode_iOS_DDI_Personalized"
    case iOSCryptex = "Xcode_iOS_DDI_Cryptex"

    init(productType: String, majorVersion: Int, minorVersion: Int) throws {
        guard ["iPhone", "iPad", "iPod"].contains(where: { productType.hasPrefix($0) }) else {
            throw DDIDownloadError.unsupportedDevice
        }
        let usesCryptex = majorVersion > 26 || (majorVersion == 26 && minorVersion >= 4)
        self = usesCryptex ? .iOSCryptex : .iOSPersonalized
    }

    var usesCryptex: Bool {
        self == .iOSCryptex
    }

    var displayName: String {
        usesCryptex ? "iOS Cryptex DDI (26.4+)" : "iOS Personalized DDI (17–26.3)"
    }

    fileprivate var files: [(name: String, filename: String)] {
        let common = [
            ("BuildManifest", "BuildManifest.plist"),
            ("镜像主文件", "Image.dmg"),
            ("TrustCache", "Image.dmg.trustcache")
        ]
        return usesCryptex
            ? common + [
                ("Cryptex 信息", "Image.dmg.cryptex_info"),
                ("Root Hash", "Image.dmg.root_hash")
            ]
            : common
    }
}

actor DeveloperDiskImageService {
    static let shared = DeveloperDiskImageService()

    private let directoryURL = URL.documentsDirectory.appendingPathComponent("DDI", isDirectory: true)
    private let fileManager = FileManager.default
    private var downloads: [DeveloperDiskImage: Task<URL, Error>] = [:]

    func withFiles(
        for image: DeveloperDiskImage,
        progressHandler: (@Sendable (Double, String) -> Void)? = nil,
        perform: @Sendable (URL) throws -> Void
    ) async throws {
        var directory = try await prepare(image, progressHandler: progressHandler)
        while let download = downloads[image] {
            directory = try await download.value
        }
        try perform(directory)
    }

    func redownload(
        _ image: DeveloperDiskImage,
        progressHandler: (@Sendable (Double, String) -> Void)? = nil
    ) async throws {
        _ = try await prepare(image, replace: true, progressHandler: progressHandler)
    }

    func hasLocalCache(for image: DeveloperDiskImage) -> Bool {
        let directory = directoryURL.appendingPathComponent(image.rawValue, isDirectory: true)
        return image.files.allSatisfy {
            fileManager.fileExists(atPath: directory.appendingPathComponent($0.filename).path)
        }
    }

    private func prepare(
        _ image: DeveloperDiskImage,
        replace: Bool = false,
        progressHandler: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> URL {
        if replace {
            while let download = downloads[image] {
                _ = try? await download.value
            }
        } else if let download = downloads[image] {
            return try await download.value
        }

        let task = Task {
            defer { downloads[image] = nil }
            return try await downloadFiles(for: image, replace: replace, progressHandler: progressHandler)
        }
        downloads[image] = task
        return try await task.value
    }

    private func downloadFiles(
        for image: DeveloperDiskImage,
        replace: Bool,
        progressHandler: (@Sendable (Double, String) -> Void)?
    ) async throws -> URL {
        let directory = directoryURL.appendingPathComponent(image.rawValue, isDirectory: true)
        if replace {
            progressHandler?(0, "正在清理旧 DDI 缓存…")
            if fileManager.fileExists(atPath: directory.path) {
                try fileManager.removeItem(at: directory)
            }
        }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let files = image.files
        let total = Double(files.count + 1)
        for (index, file) in files.enumerated() {
            let destination = directory.appendingPathComponent(file.filename)
            guard !fileManager.fileExists(atPath: destination.path) else { continue }

            progressHandler?(Double(index + 1) / total, "正在下载 \(file.name)…")
            let url = URL(string: "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/PersonalizedImages/\(image.rawValue)/\(file.filename)")!
            let (temporaryURL, response) = try await URLSession.shared.download(from: url)
            defer { try? fileManager.removeItem(at: temporaryURL) }
            guard let httpResponse = response as? HTTPURLResponse else {
                throw DDIDownloadError.invalidResponse
            }
            guard (200..<300).contains(httpResponse.statusCode) else {
                throw DDIDownloadError.badStatus(httpResponse.statusCode)
            }
            try fileManager.moveItem(at: temporaryURL, to: destination)
        }

        progressHandler?(1, "DDI 镜像准备就绪")
        return directory
    }
}

enum DDIDownloadError: LocalizedError {
    case unsupportedDevice
    case invalidDeviceVersion
    case invalidResponse
    case badStatus(Int)

    var errorDescription: String? {
        switch self {
        case .unsupportedDevice:
            return "当前设备型号不支持自动挂载开发者磁盘镜像（DDI）。"
        case .invalidDeviceVersion:
            return "无法识别当前设备的 iOS 系统版本。"
        case .invalidResponse:
            return "DDI 下载服务器返回了无效响应。"
        case .badStatus(let statusCode):
            return "DDI 下载失败（HTTP \(statusCode)），请检查网络连接。"
        }
    }
}
