//
//  IdeviceFFIBridge.swift
//  StikDebug
//
//  Created by Stephen on 2026/3/30.
//

import Foundation
#if !targetEnvironment(simulator)
import idevice
#endif

enum LocationSimulationCommandQueue {
    static let shared = DispatchQueue(label: "com.stik.location-sim", qos: .userInitiated)
}

enum LocationSimulationDiagnosticsStore {
    private static let lock = NSLock()
    private static var lastErrorStorage: NSError?

    static var lastError: NSError? {
        lock.lock()
        defer { lock.unlock() }
        return lastErrorStorage
    }

    static func record(_ error: NSError?) {
        lock.lock()
        lastErrorStorage = error
        lock.unlock()
    }
}

#if targetEnvironment(simulator)
func simulate_location(_ deviceIP: String, _ latitude: Double, _ longitude: Double, _ pairingFile: String) -> Int32 {
    LocationSimulationDiagnosticsStore.record(nil)
    return 0
}

func clear_simulated_location() -> Int32 {
    LocationSimulationDiagnosticsStore.record(nil)
    return 0
}

func reset_location_simulation_connection() {}

extension JITEnableContext {
    func developerDiskImage(for configuration: DeviceConnectionContext.Configuration) throws -> DeveloperDiskImage {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return try DeveloperDiskImage(
            productType: "iPhone16,1",
            majorVersion: version.majorVersion,
            minorVersion: version.minorVersion
        )
    }

    func isDeveloperDiskImageMounted(
        _ image: DeveloperDiskImage,
        configuration: DeviceConnectionContext.Configuration
    ) throws -> Bool {
        true
    }

    func mountDeveloperDiskImage(
        _ image: DeveloperDiskImage,
        from directory: URL,
        configuration: DeviceConnectionContext.Configuration
    ) throws {}
}
#else

private enum IdeviceBridge {
    static func makeError(
        domain: String = "StikDebug",
        code: Int = -1,
        message: String
    ) -> NSError {
        NSError(
            domain: domain,
            code: code,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }

    static func string(from cString: UnsafePointer<CChar>?) -> String? {
        guard let cString else { return nil }
        return String(validatingUTF8: cString)
    }

    static func consumeFFIError(
        _ ffiError: UnsafeMutablePointer<IdeviceFfiError>?,
        fallback: String,
        domain: String = "StikDebug"
    ) -> NSError {
        guard let ffiError else {
            return makeError(domain: domain, message: fallback)
        }
        let code = Int(ffiError.pointee.code)
        let detail = string(from: ffiError.pointee.message) ?? fallback
        let message = detail == fallback ? fallback : "\(fallback): \(detail)"
        idevice_error_free(ffiError)
        return makeError(domain: domain, code: code, message: message)
    }

    static func mappedFileData(atPath path: String, description: String) throws -> Data {
        let url = URL(fileURLWithPath: path)
        do {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard !data.isEmpty else {
                throw makeError(message: "\(description) 为空")
            }
            return data
        } catch let error as NSError {
            throw makeError(code: error.code, message: "读取 \(description) 失败：\(error.localizedDescription)")
        }
    }

    static func uint64Value(from plist: plist_t?, fieldName: String) throws -> UInt64 {
        guard let plist else {
            throw makeError(message: "lockdownd 未返回 \(fieldName)")
        }
        var value: UInt64 = 0
        plist_get_uint_val(plist, &value)
        guard value != 0 else {
            throw makeError(message: "解析 \(fieldName) 失败")
        }
        return value
    }

    static func connectClient(
        fallback: String,
        missingClientMessage: String,
        domain: String = "StikDebug",
        connect: (UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    ) throws -> OpaquePointer {
        var client: OpaquePointer?
        if let ffiError = connect(&client) {
            throw consumeFFIError(ffiError, fallback: fallback, domain: domain)
        }
        guard let client else {
            throw makeError(domain: domain, message: missingClientMessage)
        }
        return client
    }

    static func withConnectedClient<T>(
        fallback: String,
        missingClientMessage: String,
        domain: String = "StikDebug",
        connect: (UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?,
        cleanup: (OpaquePointer) -> Void,
        _ body: (OpaquePointer) throws -> T
    ) throws -> T {
        let client = try connectClient(
            fallback: fallback,
            missingClientMessage: missingClientMessage,
            domain: domain,
            connect: connect
        )
        defer { cleanup(client) }
        return try body(client)
    }
}

// MARK: - Location Simulation

private enum LocationSimulationStatus {
    static let ok: Int32 = 0
    static let invalidIP: Int32 = 1
    static let pairingRead: Int32 = 2
    static let providerCreate: Int32 = 3
    static let remoteServer: Int32 = 9
    static let locationSimulation: Int32 = 10
    static let locationSet: Int32 = 11
    static let locationClear: Int32 = 12
}

private enum LocationSimulationState {
    static var adapter: OpaquePointer?
    static var handshake: OpaquePointer?
    static var remoteServer: OpaquePointer?
    static var locationSimulation: OpaquePointer?
    static var configuration: DeviceConnectionContext.Configuration?

    static func cleanup() {
        if let locationSimulation {
            location_simulation_free(locationSimulation)
            self.locationSimulation = nil
        }
        if let remoteServer {
            remote_server_free(remoteServer)
            self.remoteServer = nil
        }
        if let handshake {
            rsd_handshake_free(handshake)
            self.handshake = nil
        }
        if let adapter {
            adapter_free(adapter)
            self.adapter = nil
        }
        configuration = nil
    }
}

func reset_location_simulation_connection() {
    LocationSimulationCommandQueue.shared.async {
        LocationSimulationState.cleanup()
    }
}

func simulate_location(_ deviceIP: String, _ latitude: Double, _ longitude: Double, _ pairingFile: String) -> Int32 {
    guard FileManager.default.fileExists(atPath: pairingFile) else {
        let err = ConnectionDiagnostics.annotate(
            IdeviceBridge.makeError(code: -17, message: "未找到配对文件"),
            stage: .pairingFile,
            targetIP: deviceIP
        )
        LocationSimulationDiagnosticsStore.record(err)
        LocationSimulationState.cleanup()
        return LocationSimulationStatus.pairingRead
    }

    let currentConfig = DeviceConnectionContext.Configuration()
    if LocationSimulationState.configuration != currentConfig {
        LocationSimulationState.cleanup()
    }

    if let locationSimulation = LocationSimulationState.locationSimulation {
        if let ffiError = location_simulation_set(locationSimulation, latitude, longitude) {
            let err = IdeviceBridge.consumeFFIError(ffiError, fallback: "设置模拟位置失败")
            LocationSimulationDiagnosticsStore.record(
                ConnectionDiagnostics.annotate(err, stage: .locationSet, targetIP: deviceIP)
            )
            LocationSimulationState.cleanup()
        } else {
            LocationSimulationDiagnosticsStore.record(nil)
            return LocationSimulationStatus.ok
        }
    }

    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)

    let inetResult = deviceIP.withCString { inet_pton(AF_INET, $0, &address.sin_addr) }
    guard inetResult == 1 else {
        LocationSimulationDiagnosticsStore.record(
            ConnectionDiagnostics.annotate(
                IdeviceBridge.makeError(code: -18, message: "无法解析目标 IP 地址"),
                stage: .targetAddress,
                targetIP: deviceIP
            )
        )
        return LocationSimulationStatus.invalidIP
    }

    var pairingHandle: OpaquePointer?
    let pairingError = pairingFile.withCString { rp_pairing_file_read($0, &pairingHandle) }
    if let pairingError {
        let err = IdeviceBridge.consumeFFIError(pairingError, fallback: "读取配对文件失败")
        LocationSimulationDiagnosticsStore.record(
            ConnectionDiagnostics.annotate(err, stage: .pairingFile, targetIP: deviceIP)
        )
        return LocationSimulationStatus.pairingRead
    }

    guard let pairingHandle else {
        LocationSimulationDiagnosticsStore.record(
            ConnectionDiagnostics.annotate(
                IdeviceBridge.makeError(code: -17, message: "读取配对文件失败"),
                stage: .pairingFile,
                targetIP: deviceIP
            )
        )
        return LocationSimulationStatus.pairingRead
    }

    defer { rp_pairing_file_free(pairingHandle) }

    var resolvedPort: UInt16 = RemotePairingPortResolver.fallback
    var retries = 0
    while true {
        resolvedPort = RemotePairingPortResolver.resolve(
            targetIPAddress: deviceIP,
            portOverride: currentConfig.portOverride
        )
        address.sin_port = resolvedPort.bigEndian

        let providerError = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                tunnel_create_rppairing(
                    $0,
                    socklen_t(MemoryLayout<sockaddr_in>.stride),
                    "StikDebugLocation",
                    pairingHandle,
                    nil,
                    nil,
                    &LocationSimulationState.adapter,
                    &LocationSimulationState.handshake
                )
            }
        }

        if let providerError {
            LocationSimulationState.cleanup()
            let err = ConnectionDiagnostics.annotate(
                IdeviceBridge.consumeFFIError(providerError, fallback: "建立定位远程配对隧道失败"),
                stage: .tunnel,
                targetIP: deviceIP,
                port: resolvedPort
            )
            LocationSimulationDiagnosticsStore.record(err)
            if let delay = ConnectionDiagnostics.loopbackRetryDelay(for: err, targetIP: deviceIP, retries: retries) {
                retries += 1
                LogManager.shared.addWarningLog("定位隧道抖动，\(delay)s 后第 \(retries) 次重试…")
                Thread.sleep(forTimeInterval: delay)
                continue
            }
            return LocationSimulationStatus.providerCreate
        }
        break
    }

    let remoteServerError = remote_server_connect_rsd(
        LocationSimulationState.adapter,
        LocationSimulationState.handshake,
        &LocationSimulationState.remoteServer
    )
    if let remoteServerError {
        let err = ConnectionDiagnostics.annotate(
            IdeviceBridge.consumeFFIError(remoteServerError, fallback: "连接远程开发服务失败"),
            stage: .remoteServer,
            targetIP: deviceIP,
            port: resolvedPort
        )
        LocationSimulationDiagnosticsStore.record(err)
        LocationSimulationState.cleanup()
        return LocationSimulationStatus.remoteServer
    }

    let locationSimulationError = location_simulation_new(
        LocationSimulationState.remoteServer,
        &LocationSimulationState.locationSimulation
    )
    if let locationSimulationError {
        let err = ConnectionDiagnostics.annotate(
            IdeviceBridge.consumeFFIError(locationSimulationError, fallback: "初始化定位模拟服务失败"),
            stage: .locationSimulation,
            targetIP: deviceIP,
            port: resolvedPort
        )
        LocationSimulationDiagnosticsStore.record(err)
        LocationSimulationState.cleanup()
        return LocationSimulationStatus.locationSimulation
    }

    LocationSimulationState.remoteServer = nil

    let locationSetError = location_simulation_set(
        LocationSimulationState.locationSimulation,
        latitude,
        longitude
    )
    if let locationSetError {
        let err = ConnectionDiagnostics.annotate(
            IdeviceBridge.consumeFFIError(locationSetError, fallback: "注入模拟坐标失败"),
            stage: .locationSet,
            targetIP: deviceIP,
            port: resolvedPort
        )
        LocationSimulationDiagnosticsStore.record(err)
        LocationSimulationState.cleanup()
        return LocationSimulationStatus.locationSet
    }

    LocationSimulationState.configuration = currentConfig
    LocationSimulationDiagnosticsStore.record(nil)
    NotificationCenter.default.post(name: .locationTunnelConnected, object: nil)
    return LocationSimulationStatus.ok
}

func clear_simulated_location() -> Int32 {
    guard let locationSimulation = LocationSimulationState.locationSimulation else {
        return LocationSimulationStatus.locationClear
    }

    let ffiError = location_simulation_clear(locationSimulation)
    LocationSimulationState.cleanup()

    if let ffiError {
        let err = IdeviceBridge.consumeFFIError(ffiError, fallback: "清除模拟位置失败")
        LocationSimulationDiagnosticsStore.record(err)
        return LocationSimulationStatus.locationClear
    }

    LocationSimulationDiagnosticsStore.record(nil)
    return LocationSimulationStatus.ok
}

// MARK: - Developer Disk Image (DDI)

extension JITEnableContext {
    func developerDiskImage(for configuration: DeviceConnectionContext.Configuration) throws -> DeveloperDiskImage {
        try cachedDeveloperDiskImage(for: configuration) { adapter, handshake in
            try IdeviceBridge.withConnectedClient(
                fallback: "连接 lockdownd 失败",
                missingClientMessage: "未能创建 lockdownd 客户端",
                connect: { lockdownd_connect_rsd(adapter, handshake, $0) },
                cleanup: { lockdownd_client_free($0) }
            ) { client in
                func value(for key: String) throws -> String? {
                    var plist: plist_t?
                    defer { plist_free(plist) }
                    if let error = lockdownd_get_value(client, key, nil, &plist) {
                        throw IdeviceBridge.consumeFFIError(error, fallback: "查询 \(key) 失败")
                    }
                    guard let plist else { return nil }
                    return IdeviceBridge.string(from: plist_get_string_ptr(plist, nil))
                }

                guard let productType = try value(for: "ProductType") else {
                    throw DDIDownloadError.unsupportedDevice
                }
                let version = try value(for: "ProductVersion")?.split(separator: ".", omittingEmptySubsequences: false)
                guard let version,
                      let major = version.first.flatMap({ Int($0) }),
                      let minor = Int(version.dropFirst().first ?? "0") else {
                    throw DDIDownloadError.invalidDeviceVersion
                }
                return try DeveloperDiskImage(productType: productType, majorVersion: major, minorVersion: minor)
            }
        }
    }

    func isDeveloperDiskImageMounted(
        _ image: DeveloperDiskImage,
        configuration: DeviceConnectionContext.Configuration
    ) throws -> Bool {
        try withConnectedTunnel(configuration: configuration) { adapter, handshake in
            var cryptexQuerySucceeded = false
            var cryptexQueryError: NSError?

            if image.usesCryptex {
                var installed: UnsafeMutablePointer<InstalledCryptexC>?
                defer { cryptexd_free_installed_cryptex(installed) }
                if let ffiError = cryptexd_installed_ddi(adapter, handshake, &installed) {
                    cryptexQueryError = IdeviceBridge.consumeFFIError(ffiError, fallback: "查询已安装 DDI Cryptex 失败")
                } else {
                    cryptexQuerySucceeded = true
                    if installed != nil {
                        return true
                    }
                }
            }

            do {
                return try IdeviceBridge.withConnectedClient(
                    fallback: "连接镜像挂载服务失败",
                    missingClientMessage: "未能创建镜像挂载客户端",
                    connect: { image_mounter_connect_rsd(adapter, handshake, $0) },
                    cleanup: { image_mounter_free($0) }
                ) { client in
                    var devices: UnsafeMutablePointer<plist_t?>?
                    var deviceCount = 0
                    if let error = image_mounter_copy_devices(client, &devices, &deviceCount) {
                        let error = IdeviceBridge.consumeFFIError(error, fallback: "查询已挂载镜像失败")
                        // 未挂载镜像时系统可能返回 GetProhibited(14) 或 ImageNotMounted(29)
                        if error.code == 14 || error.code == 29 {
                            return false
                        }
                        throw error
                    }
                    if let devices {
                        for index in 0..<deviceCount {
                            plist_free(devices[index])
                        }
                        idevice_data_free(
                            UnsafeMutableRawPointer(devices).assumingMemoryBound(to: UInt8.self),
                            UInt(deviceCount * MemoryLayout<plist_t?>.stride)
                        )
                    }
                    return deviceCount > 0
                }
            } catch {
                if cryptexQuerySucceeded {
                    return false
                }
                throw cryptexQueryError ?? (error as NSError)
            }
        }
    }

    func mountDeveloperDiskImage(
        _ image: DeveloperDiskImage,
        from directory: URL,
        configuration: DeviceConnectionContext.Configuration
    ) throws {
        guard configuration == .init() else { throw CancellationError() }
        try withFreshTunnel(hostname: "StikDebug", configuration: configuration) { adapter, handshake in
            if image.usesCryptex {
                try installCryptexDDI(from: directory.path, adapter: adapter, handshake: handshake)
            } else {
                try mountPersonalDDI(from: directory, adapter: adapter, handshake: handshake)
            }
        }
    }

    private func installCryptexDDI(from directoryPath: String, adapter: OpaquePointer, handshake: OpaquePointer) throws {
        var assets: OpaquePointer?
        if let ffiError = cryptex1_assets_load(directoryPath, &assets) {
            throw IdeviceBridge.consumeFFIError(ffiError, fallback: "加载 Cryptex DDI 资源失败")
        }
        guard let assets else {
            throw IdeviceBridge.makeError(message: "未能加载 Cryptex DDI 资源")
        }
        defer { cryptex1_assets_free(assets) }

        if let ffiError = cryptexd_install_ddi(adapter, handshake, assets, nil) {
            throw IdeviceBridge.consumeFFIError(ffiError, fallback: "安装 Cryptex DDI 失败")
        }
    }

    private func mountPersonalDDI(from directory: URL, adapter: OpaquePointer, handshake: OpaquePointer) throws {
        let imageData = try IdeviceBridge.mappedFileData(
            atPath: directory.appendingPathComponent("Image.dmg").path,
            description: "开发者磁盘镜像"
        )
        let trustcacheData = try IdeviceBridge.mappedFileData(
            atPath: directory.appendingPathComponent("Image.dmg.trustcache").path,
            description: "开发者镜像 TrustCache"
        )
        let manifestData = try IdeviceBridge.mappedFileData(
            atPath: directory.appendingPathComponent("BuildManifest.plist").path,
            description: "开发者镜像 BuildManifest"
        )

        let uniqueChipID = try IdeviceBridge.withConnectedClient(
            fallback: "连接 lockdownd 失败",
            missingClientMessage: "未能创建 lockdownd 客户端",
            connect: { lockdownd_connect_rsd(adapter, handshake, $0) },
            cleanup: { lockdownd_client_free($0) }
        ) { lockdownClient in
            var uniqueChipIDPlist: plist_t?
            if let ffiError = lockdownd_get_value(lockdownClient, "UniqueChipID", nil, &uniqueChipIDPlist) {
                throw IdeviceBridge.consumeFFIError(ffiError, fallback: "查询 UniqueChipID 失败")
            }
            defer { plist_free(uniqueChipIDPlist) }
            return try IdeviceBridge.uint64Value(from: uniqueChipIDPlist, fieldName: "UniqueChipID")
        }

        try IdeviceBridge.withConnectedClient(
            fallback: "连接镜像挂载服务失败",
            missingClientMessage: "未能创建镜像挂载客户端",
            connect: { image_mounter_connect_rsd(adapter, handshake, $0) },
            cleanup: { image_mounter_free($0) }
        ) { imageMounterClient in
            let ffiError = imageData.withUnsafeBytes { imageBuffer in
                trustcacheData.withUnsafeBytes { trustcacheBuffer in
                    manifestData.withUnsafeBytes { manifestBuffer in
                        image_mounter_mount_personalized_rsd(
                            imageMounterClient,
                            adapter,
                            handshake,
                            imageBuffer.bindMemory(to: UInt8.self).baseAddress,
                            imageData.count,
                            trustcacheBuffer.bindMemory(to: UInt8.self).baseAddress,
                            trustcacheData.count,
                            manifestBuffer.bindMemory(to: UInt8.self).baseAddress,
                            manifestData.count,
                            nil,
                            uniqueChipID
                        )
                    }
                }
            }

            if let ffiError {
                throw IdeviceBridge.consumeFFIError(ffiError, fallback: "挂载 Personalized DDI 失败")
            }
        }
    }
}
#endif
