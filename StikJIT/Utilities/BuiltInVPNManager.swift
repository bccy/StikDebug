//
//  BuiltInVPNManager.swift
//  StikDebug
//

import Foundation
import Combine
import Darwin
import NetworkExtension

@MainActor
final class BuiltInVPNManager: ObservableObject {
    static let shared = BuiltInVPNManager()

    private let tunnelBundleID = "com.stik.stikdebug.PacketTunnel"
    private let vpnDescription = "StikDebug Loopback"
    private let tunnelDeviceIP = DeviceConnectionContext.localTunnelIPAddress
    private let tunnelFakeIP = DeviceConnectionContext.defaultTargetIPAddress
    private let tunnelSubnetMask = "255.255.255.0"

    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var isLoopbackReachable = false
    @Published private(set) var isStartingConnection = false
    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?
    private var loadTask: Task<Void, Never>?
    private var connectTask: Task<Bool, Never>?
    private var hasLoadedPreferences = false

    private init() {
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let newStatus = self.manager?.connection.status ?? .invalid
                self.status = newStatus
                if newStatus == .connected {
                    self.isLoopbackReachable = true
                } else if newStatus == .disconnected || newStatus == .invalid {
                    _ = await self.checkLoopbackReachable()
                }
            }
        }
        loadTask = Task { await loadFromPreferences() }
    }

    deinit {
        if let statusObserver {
            NotificationCenter.default.removeObserver(statusObserver)
        }
    }

    var isConnected: Bool {
        status == .connected
    }

    var isServiceConnected: Bool {
        isConnected || isLoopbackReachable
    }

    func checkLoopbackReachable(timeout: TimeInterval = 0.8) async -> Bool {
#if targetEnvironment(simulator)
        isLoopbackReachable = true
        return true
#else
        let targetIP = DeviceConnectionContext.targetIPAddress
        let reachable = await Task.detached(priority: .userInitiated) {
            Self.probeLoopbackReachability(targetIP: targetIP, timeout: timeout)
        }.value
        isLoopbackReachable = reachable
        return reachable
#endif
    }

    func refreshStatus(probeLoopback: Bool = true) async -> NEVPNStatus {
        await ensurePreferencesLoaded()
        let currentStatus = manager?.connection.status ?? .invalid
        status = currentStatus
        if currentStatus == .connected {
            isLoopbackReachable = true
        } else if probeLoopback {
            _ = await checkLoopbackReachable()
        }
        return currentStatus
    }

    func ensureConnected(timeout: TimeInterval = 8) async -> Bool {
        if let connectTask {
            return await connectTask.value
        }

        isStartingConnection = true
        let task = Task<Bool, Never> { @MainActor in
            await self.performEnsureConnected(timeout: timeout)
        }
        connectTask = task
        let result = await task.value
        connectTask = nil
        isStartingConnection = false
        return result
    }

    private func performEnsureConnected(timeout: TimeInterval) async -> Bool {
        if await checkLoopbackReachable() {
            await ensurePreferencesLoaded()
            if let manager {
                status = manager.connection.status
            }
            if status != .connected {
                LogManager.shared.addInfoLog("检测到回环已连通，跳过启动内置 VPN")
            }
            return true
        }

        await ensurePreferencesLoaded()

        do {
            if manager == nil {
                try await install()
            }
            guard let manager else { return false }

            if manager.connection.status == .connected {
                status = .connected
                isLoopbackReachable = true
                return true
            }

            if manager.connection.status != .connecting {
                try await start(manager)
            }

            let connected = await waitForConnection(timeout: timeout)
            if connected {
                isLoopbackReachable = true
            }
            return connected
        } catch {
            LogManager.shared.addErrorLog("内置 VPN 启动失败：\(error.localizedDescription)")
            return false
        }
    }

    func stop() {
        manager?.connection.stopVPNTunnel()
    }

    private func loadFromPreferences() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            manager = managers.first { candidate in
                guard let proto = candidate.protocolConfiguration as? NETunnelProviderProtocol else { return false }
                return proto.providerBundleIdentifier == tunnelBundleID
            }
            if let manager {
                status = manager.connection.status
            }
            hasLoadedPreferences = true
        } catch {
            LogManager.shared.addErrorLog("加载内置 VPN 配置失败：\(error.localizedDescription)")
            hasLoadedPreferences = true
        }
    }

    private func install() async throws {
        let newManager = NETunnelProviderManager()
        newManager.localizedDescription = vpnDescription

        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = tunnelBundleID
        proto.serverAddress = "StikDebug 本地网络隧道"
        newManager.protocolConfiguration = proto

        let onDemandRule = NEOnDemandRuleEvaluateConnection()
        onDemandRule.interfaceTypeMatch = .any
        onDemandRule.connectionRules = [
            NEEvaluateConnectionRule(matchDomains: [tunnelDeviceIP, tunnelFakeIP], andAction: .connectIfNeeded)
        ]

        newManager.onDemandRules = [onDemandRule]
        newManager.isOnDemandEnabled = true
        newManager.isEnabled = true

        try await newManager.saveToPreferences()
        try await newManager.loadFromPreferences()
        manager = newManager
        status = newManager.connection.status
    }

    private func start(_ manager: NETunnelProviderManager) async throws {
        manager.isEnabled = true
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()

        let options: [String: NSObject] = [
            "TunnelDeviceIP": tunnelDeviceIP as NSObject,
            "TunnelFakeIP": tunnelFakeIP as NSObject,
            "TunnelSubnetMask": tunnelSubnetMask as NSObject
        ]
        try manager.connection.startVPNTunnel(options: options)
        status = manager.connection.status
    }

    private func waitForConnection(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let currentStatus = manager?.connection.status ?? .invalid
            status = currentStatus
            if currentStatus == .connected { return true }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return manager?.connection.status == .connected
    }

    private func ensurePreferencesLoaded() async {
        if hasLoadedPreferences { return }
        if let loadTask {
            await loadTask.value
            return
        }
        await loadFromPreferences()
    }

    /// 通过本机临时 TCP 监听 + 随机令牌验证 targetIP 是否确实回环到本机。
    /// 相比单纯 TCP connect，可避免普通代理 TUN 假握手造成误判。
    nonisolated static func probeLoopbackReachability(targetIP: String, timeout: TimeInterval) -> Bool {
        let listenerFd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard listenerFd >= 0 else { return false }
        defer { Darwin.close(listenerFd) }

        configureProbeSocket(listenerFd, reuseAddress: true)

        var listenAddr = sockaddr_in()
        listenAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        listenAddr.sin_family = sa_family_t(AF_INET)
        listenAddr.sin_port = 0
        listenAddr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

        let bindResult = withUnsafePointer(to: &listenAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(listenerFd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { return false }
        guard Darwin.listen(listenerFd, 4) == 0 else { return false }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(listenerFd, sockPtr, &boundLen)
            }
        }
        guard nameResult == 0, boundAddr.sin_port != 0 else { return false }

        var targetAddr = sockaddr_in()
        targetAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        targetAddr.sin_family = sa_family_t(AF_INET)
        targetAddr.sin_port = boundAddr.sin_port
        let inetResult = targetIP.withCString { Darwin.inet_pton(AF_INET, $0, &targetAddr.sin_addr) }
        guard inetResult == 1 else { return false }

        let clientFd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard clientFd >= 0 else { return false }
        defer { Darwin.close(clientFd) }

        configureProbeSocket(clientFd, reuseAddress: false)

        let connectResult = withUnsafePointer(to: &targetAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(clientFd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        var clientConnected = false
        if connectResult == 0 {
            clientConnected = true
        } else if errno != EINPROGRESS {
            return false
        }

        var token: [UInt8] = [0x53, 0x54, 0x49, 0x4B] // "STIK"
        var part1 = UInt64.random(in: .min ... .max).bigEndian
        var part2 = UInt64.random(in: .min ... .max).bigEndian
        withUnsafeBytes(of: &part1) { token.append(contentsOf: $0) }
        withUnsafeBytes(of: &part2) { token.append(contentsOf: $0) }

        var clientSentBytes = 0
        var clientClosed = false
        var acceptedFd: Int32 = -1
        defer {
            if acceptedFd >= 0 {
                Darwin.close(acceptedFd)
            }
        }
        var receivedBytes: [UInt8] = []
        receivedBytes.reserveCapacity(token.count)

        let pollIn = Int16(POLLIN)
        let pollOut = Int16(POLLOUT)
        let pollErrMask = Int16(POLLERR | POLLHUP | POLLNVAL)
        let deadline = ProcessInfo.processInfo.systemUptime + max(timeout, 0.1)

        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 {
                return false
            }
            let remainingMs = max(Int32(1), Int32(ceil(remaining * 1000)))

            var pollFds: [pollfd] = []
            var clientIndex: Int?
            var listenerIndex: Int?
            var acceptedIndex: Int?

            if !clientConnected || clientSentBytes < token.count {
                clientIndex = pollFds.count
                pollFds.append(pollfd(fd: clientFd, events: pollOut, revents: 0))
            } else if !clientClosed {
                clientIndex = pollFds.count
                pollFds.append(pollfd(fd: clientFd, events: pollIn, revents: 0))
            }

            if acceptedFd < 0 {
                listenerIndex = pollFds.count
                pollFds.append(pollfd(fd: listenerFd, events: pollIn, revents: 0))
            } else {
                acceptedIndex = pollFds.count
                pollFds.append(pollfd(fd: acceptedFd, events: pollIn, revents: 0))
            }

            let ready = Darwin.poll(&pollFds, nfds_t(pollFds.count), remainingMs)
            if ready < 0 {
                if errno == EINTR { continue }
                return false
            }
            if ready == 0 {
                return false
            }

            if let idx = clientIndex {
                let revents = pollFds[idx].revents
                if revents != 0 {
                    if !clientConnected {
                        var soError: Int32 = 0
                        var soErrorLen = socklen_t(MemoryLayout<Int32>.size)
                        if Darwin.getsockopt(clientFd, SOL_SOCKET, SO_ERROR, &soError, &soErrorLen) != 0 || soError != 0 {
                            return false
                        }
                        clientConnected = true
                    }

                    if clientConnected && clientSentBytes < token.count {
                        if (revents & pollErrMask) != 0 {
                            return false
                        }
                        let sent = token.withUnsafeBytes { rawBuffer -> Int in
                            guard let base = rawBuffer.baseAddress else { return -1 }
                            return Darwin.send(clientFd, base.advanced(by: clientSentBytes), token.count - clientSentBytes, 0)
                        }
                        if sent > 0 {
                            clientSentBytes += sent
                        } else if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                            // Wait for next writable notification.
                        } else {
                            return false
                        }
                    } else if clientSentBytes >= token.count {
                        if (revents & pollErrMask) != 0 {
                            clientClosed = true
                            if acceptedFd < 0 { return false }
                        } else if (revents & pollIn) != 0 {
                            var drain = [UInt8](repeating: 0, count: 16)
                            let n = drain.withUnsafeMutableBytes { rawBuffer -> Int in
                                guard let base = rawBuffer.baseAddress else { return -1 }
                                return Darwin.recv(clientFd, base, rawBuffer.count, 0)
                            }
                            if n <= 0 && !(n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                                clientClosed = true
                                if acceptedFd < 0 { return false }
                            }
                        }
                    }
                }
            }

            if let idx = listenerIndex, (pollFds[idx].revents & pollIn) != 0 {
                let fd = Darwin.accept(listenerFd, nil, nil)
                if fd >= 0 {
                    configureProbeSocket(fd, reuseAddress: false)
                    acceptedFd = fd
                    receivedBytes.removeAll(keepingCapacity: true)
                }
            }

            if let idx = acceptedIndex, acceptedFd >= 0 {
                let revents = pollFds[idx].revents
                if (revents & (pollIn | pollErrMask)) != 0 {
                    var chunk = [UInt8](repeating: 0, count: 64)
                    let received = chunk.withUnsafeMutableBytes { rawBuffer -> Int in
                        guard let base = rawBuffer.baseAddress else { return -1 }
                        return Darwin.recv(acceptedFd, base, rawBuffer.count, 0)
                    }
                    if received > 0 {
                        receivedBytes.append(contentsOf: chunk.prefix(received))
                        if receivedBytes.count >= token.count {
                            if Array(receivedBytes.prefix(token.count)) == token {
                                return true
                            }
                            Darwin.close(acceptedFd)
                            acceptedFd = -1
                            receivedBytes.removeAll(keepingCapacity: true)
                        }
                    } else if received == 0 || (received < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
                        Darwin.close(acceptedFd)
                        acceptedFd = -1
                        receivedBytes.removeAll(keepingCapacity: true)
                    }
                }
            }
        }
    }

    private nonisolated static func configureProbeSocket(_ fd: Int32, reuseAddress: Bool) {
        var yes: Int32 = 1
        if reuseAddress {
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        }
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }
}
