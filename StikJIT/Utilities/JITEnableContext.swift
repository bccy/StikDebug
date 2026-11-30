//
//  JITEnableContext.swift
//  StikDebug
//
//  Created by Stephen on 2026/3/30.
//

import Foundation
#if !targetEnvironment(simulator)
import idevice
#endif

#if targetEnvironment(simulator)
final class JITEnableContext {
    static let shared = JITEnableContext()
    var adapterHandle: OpaquePointer? { nil }
    var handshakeHandle: OpaquePointer? { nil }
    private init() {}
    func startTunnel() throws {}
    func ensureTunnel() throws {}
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

    private var adapter: OpaquePointer?
    private var handshake: OpaquePointer?

    private let tunnelLock = NSLock()
    private var tunnelConnecting = false
    private var tunnelSemaphore: DispatchSemaphore?
    private var lastTunnelError: NSError?
    // Written once in init; its backing storage stays valid for the app's
    // lifetime so pointers handed to the FFI logger remain valid.
    private var loggerPathStorage: [CChar] = []

    var adapterHandle: OpaquePointer? { adapter }
    var handshakeHandle: OpaquePointer? { handshake }

    private init() {
        let logURL = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("idevice_log.txt")

        // Keep the path storage alive for the singleton's lifetime so any
        // pointer retained by the FFI logger stays valid.
        loggerPathStorage = Array(logURL.path.utf8CString)
        loggerPathStorage.withUnsafeMutableBufferPointer { buffer in
            _ = idevice_init_logger(Info, Debug, buffer.baseAddress)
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
            domain: "StikJIT",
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
        let message = nsString(from: ffiError.pointee.message, fallback: fallback)
        let error = makeError(message, code: Int(ffiError.pointee.code))
        idevice_error_free(ffiError)
        return error
    }

    private func getPairingFile() throws -> OpaquePointer {
        let pairingFileURL = PairingFileStore.prepareURL()

        guard FileManager.default.fileExists(atPath: pairingFileURL.path) else {
            throw makeError("Pairing file not found!", code: -17)
        }

        var pairingFile: OpaquePointer?
        let ffiError = pairingFileURL.path.withCString { path in
            rp_pairing_file_read(path, &pairingFile)
        }

        if let ffiError {
            throw error(from: ffiError, fallback: "Failed to read pairing file!")
        }

        guard let pairingFile else {
            throw makeError("Failed to read pairing file!", code: -17)
        }

        return pairingFile
    }

    private func createTunnel(hostname: String) throws -> TunnelHandles {
        let pairingFile = try getPairingFile()
        defer { rp_pairing_file_free(pairingFile) }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(49152).bigEndian

        let deviceIP = DeviceConnectionContext.targetIPAddress
        let parseResult = deviceIP.withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
        guard parseResult == 1 else {
            throw makeError("无法解析目标 IP 地址。", code: -18)
        }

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
            var partialTunnel = tunnel
            partialTunnel.free()
            throw error(from: ffiError, fallback: "创建隧道失败")
        }

        guard tunnel.adapter != nil, tunnel.handshake != nil else {
            var incompleteTunnel = tunnel
            incompleteTunnel.free()
            throw makeError("隧道已创建，但未返回有效句柄")
        }

        return tunnel
    }

    private static let tunnelTimeout: TimeInterval = 30

    func startTunnel() throws {
        tunnelLock.lock()
        if tunnelConnecting {
            let waitSemaphore = tunnelSemaphore
            tunnelLock.unlock()

            if let waitSemaphore {
                if waitSemaphore.wait(timeout: .now() + Self.tunnelTimeout) == .timedOut {
                    throw makeError("连接设备超时，请确认配对文件、定位服务与设备状态。", code: -19)
                }
            }

            if let lastTunnelError {
                throw lastTunnelError
            }
            return
        }

        tunnelConnecting = true
        let completionSemaphore = DispatchSemaphore(value: 0)
        tunnelSemaphore = completionSemaphore
        tunnelLock.unlock()

        var newAdapter: OpaquePointer?
        var newHandshake: OpaquePointer?
        var finalError: NSError?

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let newTunnel = try self.createTunnel(hostname: "StikDebug")
                newAdapter = newTunnel.adapter
                newHandshake = newTunnel.handshake
            } catch let tunnelError as NSError {
                finalError = tunnelError
            }

            self.tunnelLock.lock()
            if let handshake = self.handshake {
                self.handshake = nil
                rsd_handshake_free(handshake)
            }
            if let adapter = self.adapter {
                self.adapter = nil
                adapter_free(adapter)
            }
            self.adapter = newAdapter
            self.handshake = newHandshake
            self.tunnelConnecting = false
            self.tunnelSemaphore = nil
            self.lastTunnelError = finalError
            self.tunnelLock.unlock()
            completionSemaphore.signal()
        }

        if completionSemaphore.wait(timeout: .now() + Self.tunnelTimeout) == .timedOut {
            // The background attempt keeps running; a later call retries.
            throw makeError("连接设备超时，请确认配对文件、定位服务与设备状态。", code: -19)
        }
        if let finalError {
            throw finalError
        }
    }

    func ensureTunnel() throws {
        if adapter == nil || handshake == nil {
            try startTunnel()
        }
    }
}
#endif
