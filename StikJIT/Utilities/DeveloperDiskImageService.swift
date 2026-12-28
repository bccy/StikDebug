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

    fileprivate var files: [(name: String, filename: String, minBytes: Int64)] {
        let common: [(String, String, Int64)] = [
            ("清单", "BuildManifest.plist", 10_000),
            ("镜像", "Image.dmg", 1_000_000),
            ("TrustCache", "Image.dmg.trustcache", 100)
        ]
        return usesCryptex
            ? common + [
                ("Cryptex 信息", "Image.dmg.cryptex_info", 10),
                ("Root Hash", "Image.dmg.root_hash", 10)
            ]
            : common
    }
}

private struct DDIMirrorSource: Sendable {
    let label: String
    let buildURL: @Sendable (String) -> URL
}

/// 带实时下载进度回调的 URLSessionDownloadDelegate 封装（超时快速切换镜像）
private final class DDIDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var downloadedFileURL: URL?
    private var onProgress: (@Sendable (Double) -> Void)?
    private var lastReportedPercent: Int = -1
    private var session: URLSession?

    func download(from url: URL, onProgress: @escaping @Sendable (Double) -> Void) async throws -> (URL, URLResponse) {
        self.onProgress = onProgress
        self.lastReportedPercent = -1

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 180
        config.waitsForConnectivity = false

        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.session = session

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                self.continuation = cont
                lock.unlock()
                let task = session.downloadTask(with: url)
                task.resume()
            }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    private func finish(with result: Result<(URL, URLResponse), Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let activeSession = session
        session = nil
        lock.unlock()

        activeSession?.finishTasksAndInvalidate()
        if let cont {
            cont.resume(with: result)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let ratio = min(max(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0), 1)
        let percent = Int((ratio * 100).rounded())
        lock.lock()
        let shouldReport = percent != lastReportedPercent && (percent - lastReportedPercent >= 2 || percent == 100)
        if shouldReport {
            lastReportedPercent = percent
        }
        let callback = onProgress
        lock.unlock()

        if shouldReport {
            callback?(ratio)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // 必须在回调返回前把临时文件移走，否则系统会在回调结束后立即删除它
        let stableTempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ddi-\(UUID().uuidString).tmp")
        do {
            try FileManager.default.moveItem(at: location, to: stableTempURL)
            lock.lock()
            downloadedFileURL = stableTempURL
            lock.unlock()
        } catch {
            finish(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let fileURL = downloadedFileURL
        downloadedFileURL = nil
        lock.unlock()

        if let error {
            if let fileURL {
                try? FileManager.default.removeItem(at: fileURL)
            }
            finish(with: .failure(error))
            return
        }

        guard let fileURL, let response = task.response else {
            finish(with: .failure(DDIDownloadError.invalidResponse))
            return
        }
        finish(with: .success((fileURL, response)))
    }
}

actor DeveloperDiskImageService {
    static let shared = DeveloperDiskImageService()

    private static let mirrors: [DDIMirrorSource] = [
        DDIMirrorSource(label: "EdgeOne") { path in
            URL(string: "https://edgeone.gh-proxy.org/https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/\(path)")!
        },
        DDIMirrorSource(label: "gh-proxy") { path in
            URL(string: "https://gh-proxy.com/https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/\(path)")!
        },
        DDIMirrorSource(label: "jsDelivr CF") { path in
            URL(string: "https://testingcf.jsdelivr.net/gh/doronz88/DeveloperDiskImage@main/\(path)")!
        },
        DDIMirrorSource(label: "jsDelivr Gcore") { path in
            URL(string: "https://gcore.jsdelivr.net/gh/doronz88/DeveloperDiskImage@main/\(path)")!
        },
        DDIMirrorSource(label: "GitHub") { path in
            URL(string: "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/\(path)")!
        }
    ]

    private let directoryURL = URL.documentsDirectory.appendingPathComponent("DDI", isDirectory: true)
    private let fileManager = FileManager.default
    private var downloads: [DeveloperDiskImage: Task<URL, Error>] = [:]
    private var preferredMirrorIndex = 0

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
        return image.files.allSatisfy { file in
            let path = directory.appendingPathComponent(file.filename).path
            guard let attrs = try? fileManager.attributesOfItem(atPath: path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value else {
                return false
            }
            return size >= file.minBytes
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
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let finalDirectory = directoryURL.appendingPathComponent(image.rawValue, isDirectory: true)
        if !replace && hasLocalCache(for: image) {
            progressHandler?(1, "DDI 镜像准备就绪")
            return finalDirectory
        }

        // 先全部下载到临时目录，校验全部完整后再原子替换正式缓存；失败时绝不破坏旧缓存
        let stagingDirectory = directoryURL.appendingPathComponent("\(image.rawValue).staging-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        defer {
            if fileManager.fileExists(atPath: stagingDirectory.path) {
                try? fileManager.removeItem(at: stagingDirectory)
            }
        }

        let files = image.files
        let totalCount = Double(files.count)

        for (index, file) in files.enumerated() {
            let stagedDestination = stagingDirectory.appendingPathComponent(file.filename)
            let existingFile = finalDirectory.appendingPathComponent(file.filename)

            if !replace,
               let attrs = try? fileManager.attributesOfItem(atPath: existingFile.path),
               let size = (attrs[.size] as? NSNumber)?.int64Value,
               size >= file.minBytes {
                try fileManager.copyItem(at: existingFile, to: stagedDestination)
                continue
            }

            let relativePath = "PersonalizedImages/\(image.rawValue)/\(file.filename)"
            let baseRatio = Double(index) / totalCount
            let fileWeight = 1.0 / totalCount

            try await downloadSingleFileWithMirrors(
                relativePath: relativePath,
                displayName: file.name,
                minBytes: file.minBytes,
                destination: stagedDestination,
                onProgress: { ratio, mirrorLabel in
                    let overall = baseRatio + ratio * fileWeight
                    let percent = Int((ratio * 100).rounded())
                    if ratio > 0 {
                        progressHandler?(overall, "下载\(file.name) \(percent)%（\(mirrorLabel)）")
                    } else {
                        progressHandler?(overall, "连接 \(mirrorLabel) 下载\(file.name)…")
                    }
                }
            )
        }

        if fileManager.fileExists(atPath: finalDirectory.path) {
            try fileManager.removeItem(at: finalDirectory)
        }
        try fileManager.moveItem(at: stagingDirectory, to: finalDirectory)

        progressHandler?(1, "DDI 镜像准备就绪")
        return finalDirectory
    }

    private func downloadSingleFileWithMirrors(
        relativePath: String,
        displayName: String,
        minBytes: Int64,
        destination: URL,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        let count = Self.mirrors.count
        let orderedIndices = (0..<count).map { (preferredMirrorIndex + $0) % count }
        var lastError: Error = DDIDownloadError.allMirrorsFailed

        for mirrorIdx in orderedIndices {
            try Task.checkCancellation()
            let mirror = Self.mirrors[mirrorIdx]
            let url = mirror.buildURL(relativePath)
            onProgress(0, mirror.label)

            do {
                let downloader = DDIDownloader()
                let (tempURL, response) = try await downloader.download(from: url) { ratio in
                    onProgress(ratio, mirror.label)
                }
                defer { try? fileManager.removeItem(at: tempURL) }

                guard let httpResponse = response as? HTTPURLResponse else {
                    throw DDIDownloadError.invalidResponse
                }
                guard (200..<300).contains(httpResponse.statusCode) else {
                    throw DDIDownloadError.badStatus(httpResponse.statusCode)
                }

                let attrs = try fileManager.attributesOfItem(atPath: tempURL.path)
                let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                guard fileSize >= minBytes else {
                    throw DDIDownloadError.corruptedPayload(expectedAtLeast: minBytes, actual: fileSize)
                }

                if fileManager.fileExists(atPath: destination.path) {
                    try fileManager.removeItem(at: destination)
                }
                try fileManager.moveItem(at: tempURL, to: destination)
                preferredMirrorIndex = mirrorIdx
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                LogManager.shared.addWarningLog("DDI 镜像 \(mirror.label) 下载 \(displayName) 失败，切换下一节点：\(error.localizedDescription)")
            }
        }

        throw lastError
    }
}

enum DDIDownloadError: LocalizedError {
    case unsupportedDevice
    case invalidDeviceVersion
    case invalidResponse
    case badStatus(Int)
    case corruptedPayload(expectedAtLeast: Int64, actual: Int64)
    case allMirrorsFailed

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
        case .corruptedPayload:
            return "镜像节点返回文件不完整，已自动跳过。"
        case .allMirrorsFailed:
            return "所有 DDI 镜像节点均不可用，请检查网络后重试。"
        }
    }
}
