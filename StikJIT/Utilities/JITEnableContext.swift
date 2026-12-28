//
//  JITEnableContext.swift
//  StikDebug
//
//  Created by Stephen on 2026/3/30.
//

import Darwin
import Foundation
import Network
#if !targetEnvironment(simulator)
import idevice
#endif

final class RemotePairingPortResolver {
    static let fallback: UInt16 = 49152
    private static let stateLock = NSLock()
    private static var selectedEndpoint = "尚未连接"

    static var lastAttemptDescription: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return selectedEndpoint
    }

    private static func record(targetIPAddress: String, port: UInt16, source: String) {
        let endpoint = "\(targetIPAddress):\(port) (\(source))"
        stateLock.lock()
        selectedEndpoint = endpoint
        stateLock.unlock()
        LogManager.shared.addInfoLog("远程配对端口已选定：\(endpoint)")
    }

    private let discoveryQueue = DispatchQueue(label: "com.stik.remotePairingDiscovery")
    private let completion = DispatchSemaphore(value: 0)
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var selectedService: NWEndpoint?
    private var selectedLoopback = false
    private var resolvedPort: UInt16?
    private var finished = false

    static func resolve(
        targetIPAddress: String = DeviceConnectionContext.targetIPAddress,
        portOverride: String? = nil,
        timeout: TimeInterval = 4
    ) -> UInt16 {
        let override = (portOverride ?? (UserDefaults.standard.string(forKey: DeviceConnectionContext.remotePairingPortKey) ?? ""))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !override.isEmpty, let port = UInt16(override), port != 0 {
            record(targetIPAddress: targetIPAddress, port: port, source: "手动指定")
            return port
        }

        let result = discover(timeout: timeout)
        record(targetIPAddress: targetIPAddress, port: result.port, source: result.source)
        return result.port
    }

    static func discover(timeout: TimeInterval = 4) -> (port: UInt16, source: String) {
        let worker = RemotePairingPortResolver()
        worker.discoveryQueue.async {
            worker.startDiscovery()
        }
        _ = worker.completion.wait(timeout: .now() + timeout)
        return worker.discoveryQueue.sync {
            worker.finishDiscovery()
            if let port = worker.resolvedPort {
                return (port, "Bonjour 自动发现")
            }
            return (fallback, "默认回退")
        }
    }

    private static func preferredCandidate(
        from candidates: [(endpoint: NWEndpoint, isLoopback: Bool)]
    ) -> (endpoint: NWEndpoint, isLoopback: Bool)? {
        candidates.first(where: { $0.isLoopback }) ?? candidates.first
    }

    private func startDiscovery() {
        guard !finished else { return }
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let browser = NWBrowser(
            for: .bonjour(type: "_remotepairing._tcp", domain: "local."),
            using: parameters
        )
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, !self.finished else { return }
            let candidates = results.compactMap { result -> (endpoint: NWEndpoint, isLoopback: Bool)? in
                guard case .service = result.endpoint else { return nil }
                let isLoopback = result.interfaces.contains { $0.name.hasPrefix("lo") }
                return (result.endpoint, isLoopback)
            }
            guard let selected = Self.preferredCandidate(from: candidates),
                  self.selectedService == nil || (!self.selectedLoopback && selected.isLoopback) else {
                return
            }
            self.selectedService = selected.endpoint
            self.selectedLoopback = selected.isLoopback
            self.connection?.cancel()
            let connection = NWConnection(to: selected.endpoint, using: parameters)
            self.connection = connection
            connection.pathUpdateHandler = { [weak self, weak connection] path in
                guard let self, let connection, self.connection === connection, !self.finished else { return }
                if path.status == .satisfied {
                    self.recordResolvedPort(from: connection)
                }
            }
            connection.stateUpdateHandler = { [weak self, weak connection] state in
                guard let self, let connection, self.connection === connection, !self.finished else { return }
                switch state {
                case .ready, .waiting:
                    self.recordResolvedPort(from: connection)
                case .failed:
                    self.finishDiscovery()
                default:
                    break
                }
            }
            connection.start(queue: self.discoveryQueue)
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                self?.finishDiscovery()
            }
        }
        browser.start(queue: discoveryQueue)
    }

    private func recordResolvedPort(from connection: NWConnection) {
        guard case .hostPort(_, let port) = connection.currentPath?.remoteEndpoint,
              port.rawValue != 0 else { return }
        resolvedPort = port.rawValue
        finishDiscovery()
    }

    private func finishDiscovery() {
        guard !finished else { return }
        finished = true
        browser?.cancel()
        connection?.cancel()
        completion.signal()
    }
}

#if targetEnvironment(simulator)
final class JITEnableContext {
    static let shared = JITEnableContext()
    var adapterHandle: OpaquePointer? { nil }
    var handshakeHandle: OpaquePointer? { nil }
    var connectedConfiguration: DeviceConnectionContext.Configuration? { nil }
    var connectionID: UUID? { nil }
    var isConnected: Bool { false }
    private init() {}
    func startTunnel(configuration: DeviceConnectionContext.Configuration = .init()) throws {}
    func ensureTunnel() throws {}
    func invalidateTunnel() {}
}
#else

final class JITEnableContext {
    static let shared = JITEnableContext()

    private struct TunnelHandles {
        var adapter: OpaquePointer?
        var handshake: OpaquePointer?

        mutating func free() {
            if let handshake {
                rsd_handshake_free(handshake)
                self.handshake = nil
            }
            if let adapter {
                adapter_free(adapter)
                self.adapter = nil
            }
        }
    }

    private final class TunnelAttempt {
        let configuration: DeviceConnectionContext.Configuration
        let completion = DispatchGroup()
        var error: Error?

        init(configuration: DeviceConnectionContext.Configuration) {
            self.configuration = configuration
            completion.enter()
        }
    }

    private var adapter: OpaquePointer?
    private var handshake: OpaquePointer?

    private let tunnelLock = NSLock()
    private var tunnelAttempt: TunnelAttempt?
    private var tunnelConfiguration: DeviceConnectionContext.Configuration?
    private var activeConnectionID: UUID?
    private var connectedDeveloperDiskImage: DeveloperDiskImage?

    // 生命周期内常驻，保证传递给 FFI logger 的路径指针持续有效。
    private var loggerPathStorage: [CChar] = []

    var adapterHandle: OpaquePointer? {
        tunnelLock.lock()
        defer { tunnelLock.unlock() }
        return adapter
    }

    var handshakeHandle: OpaquePointer? {
        tunnelLock.lock()
        defer { tunnelLock.unlock() }
        return handshake
    }

    var connectedConfiguration: DeviceConnectionContext.Configuration? {
        tunnelLock.lock()
        defer { tunnelLock.unlock() }
        return tunnelConfiguration
    }

    var connectionID: UUID? {
        tunnelLock.lock()
        defer { tunnelLock.unlock() }
        return activeConnectionID
    }

    var isConnected: Bool {
        tunnelLock.lock()
        defer { tunnelLock.unlock() }
        return adapter != nil && handshake != nil && activeConnectionID != nil
    }

    private init() {
        IdeviceLogFileManager.shared.prepareForLogging()
        loggerPathStorage = Array(IdeviceLogFileManager.logURL.path.utf8CString)
        loggerPathStorage.withUnsafeMutableBufferPointer { buffer in
            // 降为 Info 级别，避免 Debug 日志把配对文件私钥与协议明文落盘。
            _ = idevice_init_logger(Info, Info, buffer.baseAddress)
        }
    }

    deinit {
        if let handshake {
            rsd_handshake_free(handshake)
        }
        if let adapter {
            adapter_free(adapter)
        }
    }

    private func makeError(_ message: String, code: Int = -1) -> NSError {
        NSError(
            domain: "StikDebug",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }

    private func nsString(from cString: UnsafePointer<CChar>?, fallback: String) -> String {
        guard let cString, let string = String(validatingUTF8: cString) else {
            return fallback
        }
        return string
    }

    private func error(from ffiError: UnsafeMutablePointer<IdeviceFfiError>?, fallback: String) -> NSError {
        guard let ffiError else {
            return makeError(fallback)
        }
        let detail = nsString(from: ffiError.pointee.message, fallback: fallback)
        let message = detail == fallback ? fallback : "\(fallback): \(detail)"
        let error = makeError(message, code: Int(ffiError.pointee.code))
        idevice_error_free(ffiError)
        return error
    }

    private func getPairingFile(at pairingFileURL: URL) throws -> OpaquePointer {
        guard FileManager.default.fileExists(atPath: pairingFileURL.path) else {
            throw makeError("未找到配对文件", code: -17)
        }

        var pairingFile: OpaquePointer?
        let ffiError = pairingFileURL.path.withCString { path in
            rp_pairing_file_read(path, &pairingFile)
        }

        if let ffiError {
            throw error(from: ffiError, fallback: "读取配对文件失败")
        }

        guard let pairingFile else {
            throw makeError("读取配对文件失败", code: -17)
        }

        return pairingFile
    }

    private func createTunnel(
        hostname: String,
        configuration: DeviceConnectionContext.Configuration = .init()
    ) throws -> TunnelHandles {
        let deviceIP = configuration.targetIPAddress
        let pairingFile: OpaquePointer
        do {
            pairingFile = try getPairingFile(at: configuration.pairingFileURL)
        } catch {
            throw ConnectionDiagnostics.annotate(error as NSError, stage: .pairingFile, targetIP: deviceIP)
        }
        defer { rp_pairing_file_free(pairingFile) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        let parseResult = deviceIP.withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
        guard parseResult == 1 else {
            throw ConnectionDiagnostics.annotate(
                makeError("无法解析目标 IP 地址", code: -18),
                stage: .targetAddress,
                targetIP: deviceIP
            )
        }

        let port = RemotePairingPortResolver.resolve(
            targetIPAddress: deviceIP,
            portOverride: configuration.portOverride
        )
        addr.sin_port = port.bigEndian

        var tunnel = TunnelHandles()
        let ffiError = hostname.withCString { hostname in
            withUnsafePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    tunnel_create_rppairing(
                        $0,
                        socklen_t(MemoryLayout<sockaddr_in>.stride),
                        hostname,
                        pairingFile,
                        nil,
                        nil,
                        &tunnel.adapter,
                        &tunnel.handshake
                    )
                }
            }
        }

        if let ffiError {
            tunnel.free()
            throw ConnectionDiagnostics.annotate(
                error(from: ffiError, fallback: "创建隧道失败"),
                stage: .tunnel,
                targetIP: deviceIP,
                port: port
            )
        }

        guard tunnel.adapter != nil, tunnel.handshake != nil else {
            tunnel.free()
            throw makeError("隧道已创建，但未返回有效句柄")
        }

        return tunnel
    }

    private func openLocalTunnel(
        hostname: String,
        configuration: DeviceConnectionContext.Configuration
    ) throws -> TunnelHandles {
        var retries = 0
        while true {
            guard configuration == .init() else { throw CancellationError() }
            var tunnel: TunnelHandles
            do {
                tunnel = try createTunnel(hostname: hostname, configuration: configuration)
            } catch {
                guard let delay = ConnectionDiagnostics.loopbackRetryDelay(
                    for: error as NSError,
                    targetIP: configuration.targetIPAddress,
                    retries: retries
                ) else {
                    throw error
                }
                retries += 1
                LogManager.shared.addWarningLog("本机回环建连抖动，\(delay)s 后第 \(retries) 次重试…")
                Thread.sleep(forTimeInterval: delay)
                continue
            }
            guard configuration == .init() else {
                tunnel.free()
                throw CancellationError()
            }
            return tunnel
        }
    }

    func startTunnel(configuration: DeviceConnectionContext.Configuration = .init()) throws {
        let deadline = DispatchTime.now() + .seconds(20)
        tunnelLock.lock()
        while let pending = tunnelAttempt {
            tunnelLock.unlock()
            guard pending.completion.wait(timeout: deadline) == .success else {
                throw makeError("连接设备超时，请确认配对文件、定位服务与设备状态。", code: -19)
            }
            if pending.configuration == configuration {
                if let error = pending.error { throw error }
                return
            }
            tunnelLock.lock()
        }

        let attempt = TunnelAttempt(configuration: configuration)
        tunnelAttempt = attempt
        tunnelLock.unlock()

        defer {
            tunnelLock.lock()
            tunnelAttempt = nil
            tunnelLock.unlock()
            attempt.completion.leave()
        }

        do {
            let tunnel = try openLocalTunnel(hostname: "StikDebug", configuration: configuration)
            tunnelLock.lock()
            if let handshake { rsd_handshake_free(handshake) }
            if let adapter { adapter_free(adapter) }
            adapter = tunnel.adapter
            handshake = tunnel.handshake
            tunnelConfiguration = configuration
            activeConnectionID = UUID()
            connectedDeveloperDiskImage = nil
            tunnelLock.unlock()

            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .tunnelConnectionStateDidChange, object: nil)
            }
        } catch {
            attempt.error = error
            throw error
        }
    }

    func ensureTunnel() throws {
        let configuration = DeviceConnectionContext.Configuration()
        tunnelLock.lock()
        let canReuseTunnel = tunnelConfiguration == configuration && adapter != nil && handshake != nil
        tunnelLock.unlock()
        if !canReuseTunnel {
            try startTunnel(configuration: configuration)
        }
    }

    func invalidateTunnel() {
        tunnelLock.lock()
        if let handshake { rsd_handshake_free(handshake) }
        if let adapter { adapter_free(adapter) }
        handshake = nil
        adapter = nil
        tunnelConfiguration = nil
        activeConnectionID = nil
        connectedDeveloperDiskImage = nil
        tunnelLock.unlock()

        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .tunnelConnectionStateDidChange, object: nil)
        }
    }

    func withConnectedTunnel<T>(
        configuration: DeviceConnectionContext.Configuration,
        _ body: (OpaquePointer, OpaquePointer) throws -> T
    ) throws -> T {
        tunnelLock.lock()
        defer { tunnelLock.unlock() }

        guard tunnelConfiguration == configuration, let adapter, let handshake else {
            throw CancellationError()
        }
        return try body(adapter, handshake)
    }

    func cachedDeveloperDiskImage(
        for configuration: DeviceConnectionContext.Configuration,
        resolve: (OpaquePointer, OpaquePointer) throws -> DeveloperDiskImage
    ) throws -> DeveloperDiskImage {
        try withConnectedTunnel(configuration: configuration) { adapter, handshake in
            if let connectedDeveloperDiskImage {
                return connectedDeveloperDiskImage
            }
            let image = try resolve(adapter, handshake)
            connectedDeveloperDiskImage = image
            return image
        }
    }

    func withFreshTunnel<T>(
        hostname: String = "StikDebug",
        configuration: DeviceConnectionContext.Configuration = .init(),
        _ body: (OpaquePointer, OpaquePointer) throws -> T
    ) throws -> T {
        var tunnel = try openLocalTunnel(hostname: hostname, configuration: configuration)
        defer { tunnel.free() }

        guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
            throw makeError("隧道尚未连接")
        }

        return try body(adapter, handshake)
    }
}
#endif
