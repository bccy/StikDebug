//
//  OnDevicePairingService.swift
//  StikDebug
//

import Combine
import Darwin
import Foundation
import Network
import UIKit
#if !targetEnvironment(simulator)
import idevice
#endif

enum OnDevicePairingPhase: Equatable {
    case idle
    case discovering
    case waiting
    case success(name: String, model: String)
    case failed(String)

    var isRunning: Bool {
        switch self {
        case .discovering, .waiting:
            return true
        default:
            return false
        }
    }
}

@MainActor
final class OnDevicePairingService: ObservableObject {
    static let shared = OnDevicePairingService()

    @Published private(set) var phase: OnDevicePairingPhase = .idle
    @Published private(set) var exportURL: URL?

    private let localNetwork = PairingLocalNetworkAuthorization()
    private var netService: NetService?
    private var listenerFD: Int32 = -1
    private var operationID: UUID?
    private var keepAliveRunning = false
    private var pairingActivity: KeepAliveLiveActivity.Session?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    let hostname = "StikDebug"

    private init() {}

    func start() {
        guard phase == .idle else { return }
        guard DeviceConnectionContext.isOnDevicePairingSupported else {
            phase = .failed("本机免电脑配对需要 iOS / iPadOS 27 或更高版本。较低版本请在电脑端生成 RPPairing 文件后导入。")
            return
        }

        exportURL = nil
        let operationID = UUID()
        self.operationID = operationID
        phase = .discovering

        startPairingActivity()
        startKeepAlive()

        Task {
            guard await localNetwork.request() else {
                guard self.operationID == operationID else { return }
                self.operationID = nil
                self.endPairingActivity()
                self.stopKeepAlive()
                self.phase = .failed("需要授予「本地网络」权限。请在系统「设置 → StikDebug」中开启本地网络权限后重试。")
                return
            }

            guard self.operationID == operationID else { return }
            self.runPairing(operationID: operationID)
        }
    }

    func cancel() {
        operationID = nil
        stopAdvertising()
        closeListener()
        endPairingActivity()
        stopKeepAlive()
        exportURL = nil
        phase = .idle
    }

    func reset() {
        guard !phase.isRunning else { return }
        exportURL = nil
        phase = .idle
    }

    func prepareForOpeningSettings() {
        pairingActivity?.presentImmediately()
        KeepAliveLiveActivity.requestHandoffAlert(pairingActivity)
    }

    func didOpenPairingSettings() {
        KeepAliveLiveActivity.requestHandoffAlert(pairingActivity)
    }

    private func runPairing(operationID: UUID) {
#if targetEnvironment(simulator)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            guard self.operationID == operationID else { return }
            self.operationID = nil
            self.finish(.success(name: UIDevice.current.name, model: "Simulator", exportURL: PairingFileStore.prepareURL()))
        }
#else
        let hostname = self.hostname
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Self.performLocalPairing(
                hostname: hostname,
                listenerReady: { fd, serviceID, txt in
                    DispatchQueue.main.sync {
                        guard self.operationID == operationID else { return false }
                        self.listenerFD = Darwin.dup(fd)
                        self.startAdvertising(serviceID: serviceID, port: Self.listenerPort(fd), txt: txt)
                        return true
                    }
                },
                peerConnected: {
                    DispatchQueue.main.sync {
                        guard self.operationID == operationID else { return false }
                        self.phase = .waiting
                        KeepAliveLiveActivity.update(self.pairingActivity, work: .pairingConfirmation)
                        return true
                    }
                },
                isActive: {
                    DispatchQueue.main.sync { self.operationID == operationID }
                }
            )

            DispatchQueue.main.async {
                guard self.operationID == operationID else { return }
                self.operationID = nil
                self.closeListener()
                self.stopAdvertising()
                self.finish(result)
            }
        }
#endif
    }

    private func finish(_ result: OnDevicePairingResult) {
        stopKeepAlive()
        switch result {
        case .success(let name, let model, let url):
            endPairingActivity(completion: .paired)
            exportURL = url
            phase = .success(name: name, model: model)
            JITEnableContext.shared.invalidateTunnel()
            reset_location_simulation_connection()
            NotificationCenter.default.post(name: .pairingFileImported, object: nil)
            startTunnelInBackground(showErrorUI: false)
        case .failure(let message):
            endPairingActivity()
            phase = .failed(message)
        }
    }

#if !targetEnvironment(simulator)
    nonisolated private static func performLocalPairing(
        hostname: String,
        listenerReady: (Int32, String, [String: Data]) -> Bool,
        peerConnected: () -> Bool,
        isActive: () -> Bool
    ) -> OnDevicePairingResult {
        var host: OpaquePointer?
        var serviceIDPointer: UnsafeMutablePointer<CChar>?
        var txtPointer: UnsafeMutablePointer<UInt8>?
        var txtLength: UInt = 0
        var hostAltIRK = [UInt8](repeating: 0, count: 16)

        let prepareError = hostAltIRK.withUnsafeMutableBufferPointer { buffer in
            hostname.withCString { name in
                "Mac17,7".withCString { model in
                    pairable_host_prepare(
                        name,
                        model,
                        true,
                        &host,
                        &serviceIDPointer,
                        &txtPointer,
                        &txtLength,
                        buffer.baseAddress
                    )
                }
            }
        }

        if let prepareError {
            return .failure(consumePairingError(prepareError, fallback: "初始化本机配对宿主失败"))
        }

        guard let host, let serviceIDPointer, let txtPointer else {
            pairable_host_free(host)
            idevice_string_free(serviceIDPointer)
            idevice_data_free(txtPointer, UInt(txtLength))
            return .failure("配对宿主未返回有效的 Bonjour 广播信息。")
        }

        defer {
            pairable_host_free(host)
            idevice_string_free(serviceIDPointer)
            idevice_data_free(txtPointer, UInt(txtLength))
        }

        let serviceID = String(cString: serviceIDPointer)
        let txtData = Data(bytes: txtPointer, count: Int(txtLength))
        guard let txt = bonjourTXT(from: txtData) else {
            return .failure("解析配对宿主 Bonjour TXT 记录失败。")
        }

        let listener: Int32
        do {
            listener = try makeListener()
        } catch {
            return .failure("启动配对监听端口失败：\(error.localizedDescription)")
        }
        defer { Darwin.close(listener) }

        guard listenerReady(listener, serviceID, txt) else {
            return .failure("已取消配对。")
        }

        let connection = Darwin.accept(listener, nil, nil)
        guard connection >= 0 else {
            return .failure(errno == EBADF ? "已取消配对。" : "接收配对连接失败：\(posixMessage())")
        }
        defer { Darwin.close(connection) }

        guard peerConnected() else {
            return .failure("已取消配对。")
        }

        var peer: UnsafeMutablePointer<RpPairingPeerDeviceC>?
        var pairingFile: OpaquePointer?
        let ffiError = pairable_host_accept_fd(
            host,
            connection,
            { _, _ in },
            nil,
            &peer,
            &pairingFile
        )
        if let ffiError {
            return .failure(consumePairingError(ffiError, fallback: "本机配对握手失败"))
        }

        guard let pairingFile else {
            rppairing_peer_device_free(peer)
            return .failure("配对完成但未生成配对文件。")
        }
        defer {
            rp_pairing_file_free(pairingFile)
            rppairing_peer_device_free(peer)
        }

        guard isActive() else { return .failure("已取消配对。") }

        let name = cString(peer?.pointee.name)
        let model = cString(peer?.pointee.model)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let tempFileURL = directory.appendingPathComponent(PairingFileStore.fileName)
        defer { try? FileManager.default.removeItem(at: directory) }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return .failure("创建配对文件临时目录失败：\(error.localizedDescription)")
        }

        if let writeError = tempFileURL.path.withCString({ rp_pairing_file_write(pairingFile, $0) }) {
            return .failure(consumePairingError(writeError, fallback: "写入配对文件失败"))
        }

        guard isActive() else { return .failure("已取消配对。") }

        do {
            try PairingFileStore.replace(with: tempFileURL)
        } catch {
            return .failure("保存本机配对文件失败：\(error.localizedDescription)")
        }

        return .success(name: name, model: model, exportURL: PairingFileStore.prepareURL())
    }
#endif

    private func startAdvertising(serviceID: String, port: UInt16, txt: [String: Data]) {
        stopAdvertising()
        let service = NetService(
            domain: "",
            type: "_remotepairing-pairable-host._tcp.",
            name: serviceID,
            port: Int32(port)
        )
        service.setTXTRecord(NetService.data(fromTXTRecord: txt))
        netService = service
        service.publish()
    }

    private func stopAdvertising() {
        netService?.stop()
        netService = nil
    }

    private func closeListener() {
        guard listenerFD >= 0 else { return }
        Darwin.shutdown(listenerFD, SHUT_RDWR)
        Darwin.close(listenerFD)
        listenerFD = -1
    }

    private func startKeepAlive() {
        guard !keepAliveRunning else { return }
        keepAliveRunning = true
        BackgroundAudioManager.shared.requestStart()
        BackgroundLocationManager.shared.requestStart()
    }

    private func stopKeepAlive() {
        guard keepAliveRunning else { return }
        keepAliveRunning = false
        BackgroundAudioManager.shared.requestStop()
        BackgroundLocationManager.shared.requestStop()
    }

    private func startPairingActivity() {
        endBackgroundTask()
        pairingActivity = KeepAliveLiveActivity.start(
            .pairingSetup,
            detail: "前往「设置 → 隐私与安全性 → 开发者模式」，点「Pair with \(hostname)」。"
        )
        KeepAliveLiveActivity.requestFirstBackgroundAlert(pairingActivity)
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "StikDebugOnDevicePairing") { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endPairingActivity(completion: KeepAliveLiveActivity.Work? = nil) {
        let activityEnd = KeepAliveLiveActivity.end(pairingActivity, completion: completion)
        pairingActivity = nil
        if let activityEnd, completion != nil, backgroundTaskID != .invalid {
            let taskID = backgroundTaskID
            Task { [weak self] in
                await activityEnd.value
                guard let self, self.backgroundTaskID == taskID else { return }
                self.endBackgroundTask()
            }
        } else {
            endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }

    nonisolated private static func makeListener() throws -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }

        var reuseAddress: Int32 = 1
        guard Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_REUSEADDR,
            &reuseAddress,
            socklen_t(MemoryLayout.size(ofValue: reuseAddress))
        ) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            Darwin.close(fd)
            throw error
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(fd, 1) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            Darwin.close(fd)
            throw error
        }

        return fd
    }

    nonisolated private static func listenerPort(_ fd: Int32) -> UInt16 {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &length)
            }
        }
        return result == 0 ? UInt16(bigEndian: address.sin_port) : 0
    }

    nonisolated private static func bonjourTXT(from data: Data) -> [String: Data]? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dictionary = plist as? [String: Any] else {
            return nil
        }

        return dictionary.reduce(into: [:]) { result, entry in
            if let value = entry.value as? String {
                result[entry.key] = Data(value.utf8)
            } else if let value = entry.value as? Data {
                result[entry.key] = value
            } else if let value = entry.value as? NSNumber {
                result[entry.key] = Data(value.stringValue.utf8)
            }
        }
    }
}

private enum OnDevicePairingResult {
    case success(name: String, model: String, exportURL: URL)
    case failure(String)
}

@MainActor
private final class PairingLocalNetworkAuthorization {
    private var browser: NWBrowser?
    private var listener: NWListener?
    private var continuation: CheckedContinuation<Bool, Never>?

    func request() async -> Bool {
        await withCheckedContinuation { continuation in
            self.continuation = continuation

            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true

            let listener = try? NWListener(using: parameters)
            listener?.service = NWListener.Service(name: "StikDebugPairingProbe", type: "_stikpairprobe._tcp")
            listener?.newConnectionHandler = { $0.cancel() }
            listener?.stateUpdateHandler = { [weak self] state in
                if case .failed = state {
                    MainActor.assumeIsolated { self?.finish(false) }
                }
            }
            self.listener = listener

            let browser = NWBrowser(for: .bonjour(type: "_stikpairprobe._tcp", domain: nil), using: parameters)
            browser.stateUpdateHandler = { [weak self] state in
                if case .failed = state {
                    MainActor.assumeIsolated { self?.finish(false) }
                }
            }
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                if !results.isEmpty {
                    MainActor.assumeIsolated { self?.finish(true) }
                }
            }
            self.browser = browser

            listener?.start(queue: .main)
            browser.start(queue: .main)

            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                self?.finish(false)
            }
        }
    }

    private func finish(_ authorized: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        browser?.cancel()
        browser = nil
        listener?.cancel()
        listener = nil
        continuation.resume(returning: authorized)
    }
}

#if !targetEnvironment(simulator)
private func consumePairingError(
    _ error: UnsafeMutablePointer<IdeviceFfiError>,
    fallback: String
) -> String {
    let message = error.pointee.message.flatMap { String(validatingUTF8: $0) } ?? fallback
    idevice_error_free(error)
    return message
}
#endif

private func cString(_ pointer: UnsafeMutablePointer<CChar>?) -> String {
    pointer.flatMap { String(validatingUTF8: $0) } ?? ""
}

private func posixMessage() -> String {
    String(cString: strerror(errno))
}
