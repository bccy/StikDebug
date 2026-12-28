//
//  ConnectionDiagnostics.swift
//  StikDebug
//

import Darwin
import Foundation
import Network

struct ConnectionDiagnosis: Equatable {
    enum Problem {
        case pairingFile
        case invalidAddress
        case pairingRejected
        case deviceLocked
        case developerMode
        case developerService
        case cellular
        case networkUnavailable
        case noVPN
        case vpnUnresponsive
        case loopbackInterrupted
        case serviceUnreachable
        case connectionRefused
        case unknown
    }

    let problem: Problem
    let isLocal: Bool

    var title: String {
        switch problem {
        case .pairingFile: return "未找到有效配对文件"
        case .invalidAddress: return "目标地址无效"
        case .pairingRejected: return "配对凭证已失效或被拒绝"
        case .deviceLocked: return "设备已锁定"
        case .developerMode: return "开发者模式未开启"
        case .developerService: return "开发服务 / DDI 不可用"
        case .cellular: return "蜂窝网络下需短暂开启飞行模式"
        case .networkUnavailable: return "当前无可用网络连接"
        case .noVPN: return "回环服务未启动"
        case .vpnUnresponsive: return "回环隧道无响应"
        case .loopbackInterrupted: return "本机回环连接中断"
        case .serviceUnreachable: return "无法访问本机配对服务"
        case .connectionRefused: return "连接被本机拒绝"
        case .unknown: return "无法连接本机定位服务"
        }
    }

    var message: String {
        switch problem {
        case .pairingFile, .pairingRejected:
            if DeviceConnectionContext.isOnDevicePairingSupported {
                return "当前配对凭证缺失、已过期或系统升级后失效。请前往「设置 → 设备配对文件」使用「本机免电脑配对」重新生成，或重新导入配对文件。"
            }
            return "当前配对凭证缺失或已失效，请在电脑端重新生成 RPPairing 配对文件后前往「设置」重新导入。"
        case .invalidAddress:
            return "本机回环目标地址格式无效（预期为 10.7.0.1）。"
        case .deviceLocked:
            return "请先解锁手机屏幕后再试。"
        case .developerMode:
            return "请在系统「设置 → 隐私与安全性 → 开发者模式」中开启开发者模式并按提示重启手机。"
        case .developerService:
            return "定位模拟依赖开发者磁盘镜像（DDI）。请确认开发者模式已开启；若刚重启设备，请等待 DDI 自动挂载完成，或在「设置 → DDI」中重新挂载后重试。"
        case .cellular:
            return "移动数据下无法直接建立本机回环握手。请保持回环 VPN 开启，从右上角下拉控制中心短暂开启飞行模式，启动定位成功后再关闭飞行模式。"
        case .networkUnavailable:
            return "当前无 Wi-Fi 或移动网络，请关闭飞行模式或连接 Wi-Fi 后重试。"
        case .noVPN:
            return "本机回环 VPN 未连接。请前往「设置」启动内置定位服务，或开启第三方回环 VPN（如 Clash Mi / StosVPN）。"
        case .vpnUnresponsive:
            return "检测到 VPN 接口但 10.7.0.1 回环不通。请断开后重新启动内置定位服务，或核对第三方 VPN 的 10.7.0.1 回环规则。"
        case .loopbackInterrupted:
            return "本机回环连接已断开。请检查内置定位服务或第三方 VPN 是否仍保持连接，若有其他代理冲突请先切换规则后重试。"
        case .serviceUnreachable:
            return "无法连通本机远程配对端口（\(RemotePairingPortResolver.lastAttemptDescription)）。请检查「设置」中的端口配置或重启手机后重连回环服务。"
        case .connectionRefused:
            return "本机远程配对服务拒绝了连接，请重启手机后再尝试连接回环服务。"
        case .unknown:
            return "连接本机定位服务失败（\(RemotePairingPortResolver.lastAttemptDescription)）。请确认已解锁屏幕、回环服务正常且开发者模式已开启，必要时重新配对或重启设备。"
        }
    }

    var suggestsRepairing: Bool {
        problem == .pairingFile || problem == .pairingRejected
    }

    var suggestsMountDDI: Bool {
        problem == .developerService
    }
}

enum ConnectionDiagnostics {
    struct NetworkConditions {
        let wifi: Bool
        let cellular: Bool
    }

    enum Stage: String {
        case pairingFile
        case targetAddress
        case tunnel
        case remoteServer
        case locationSimulation
        case locationSet
    }

    static func annotate(_ error: NSError, stage: Stage, targetIP: String, port: UInt16? = nil) -> NSError {
        var info = error.userInfo
        info["ConnectionStage"] = stage.rawValue
        info["ConnectionTargetIP"] = targetIP
        if let port {
            info["ConnectionPort"] = Int(port)
        }
        return NSError(domain: error.domain, code: error.code, userInfo: info)
    }

    static func diagnose(_ error: NSError, targetIP: String = DeviceConnectionContext.targetIPAddress) -> ConnectionDiagnosis {
        let target = error.userInfo["ConnectionTargetIP"] as? String ?? targetIP
        let isLocal = target == DeviceConnectionContext.defaultTargetIPAddress

        if let problem = knownProblem(error) {
            return ConnectionDiagnosis(problem: problem, isLocal: isLocal)
        }

        let port = (error.userInfo["ConnectionPort"] as? Int).flatMap(UInt16.init(exactly:))
        let conditions = isLocal ? networkConditions() : nil
        let usesCellular = conditions.map { $0.cellular && !$0.wifi } ?? false
        let reachable = port.map { testService(targetIP: target, port: $0) }
        let hasVPN = isLocal ? hasActiveTunnel() : nil
        let loopback = (hasVPN == true && reachable != true)
            ? BuiltInVPNManager.probeLoopbackReachability(targetIP: target, timeout: 0.8)
            : nil

        let diagnosis = assessment(
            isLocal: isLocal,
            cellular: usesCellular,
            hasVPN: hasVPN,
            loopback: loopback,
            reachable: reachable,
            networkUnavailable: conditions.map { !$0.wifi && !$0.cellular } ?? false
        )
        if isLocal, diagnosis.problem == .unknown, isDeviceSocketFailure(error) {
            return ConnectionDiagnosis(problem: .loopbackInterrupted, isLocal: true)
        }
        return diagnosis
    }

    static func diagnoseLocationError(code: Int32, lastError: NSError?, targetIP: String = DeviceConnectionContext.targetIPAddress) -> ConnectionDiagnosis {
        if let lastError {
            let diagnosis = diagnose(lastError, targetIP: targetIP)
            if diagnosis.problem != .unknown {
                return diagnosis
            }
        }

        switch code {
        case 1:
            return ConnectionDiagnosis(problem: .invalidAddress, isLocal: true)
        case 2:
            return ConnectionDiagnosis(problem: .pairingFile, isLocal: true)
        case 3:
            if let lastError {
                return diagnose(lastError, targetIP: targetIP)
            }
            return ConnectionDiagnosis(problem: .pairingRejected, isLocal: true)
        case 9, 10:
            return ConnectionDiagnosis(problem: .developerService, isLocal: true)
        default:
            return ConnectionDiagnosis(problem: .unknown, isLocal: true)
        }
    }

    static func knownProblem(_ error: NSError) -> ConnectionDiagnosis.Problem? {
        let stage = error.userInfo["ConnectionStage"] as? String
        let detail = error.localizedDescription.lowercased()

        if detail.contains("plist") && detail.contains("missing field") && detail.contains("public_key") {
            return .pairingRejected
        }
        if stage == Stage.pairingFile.rawValue {
            return .pairingFile
        }
        if stage == Stage.targetAddress.rawValue {
            return .invalidAddress
        }
        if stage == Stage.tunnel.rawValue && detail.contains("socket(os") &&
            detail.contains("code: 54,") && detail.contains("connection reset by peer") {
            return .pairingRejected
        }
        if detail.contains("invalidhostid") || detail.contains("invalid host id") || detail.contains("pairverifyfailed") || error.code == -9 {
            return .pairingRejected
        }
        if detail.contains("devicelocked") || detail.contains("device locked") || detail.contains("passwordprotected") {
            return .deviceLocked
        }
        if detail.contains("developermodenotenabled") || detail.contains("developer mode is not enabled") {
            return .developerMode
        }
        if detail.contains("servicenotfound") || detail.contains("service not found") ||
            detail.contains("imagenotmounted") || detail.contains("image not mounted") {
            return .developerService
        }
        if (error.domain == NSPOSIXErrorDomain && error.code == Int(ECONNREFUSED)) ||
            (detail.contains("connection refused") && (detail.contains("(os error 61)") || detail.contains("code: 61,"))) {
            return .connectionRefused
        }
        if stage == Stage.remoteServer.rawValue || stage == Stage.locationSimulation.rawValue {
            return .developerService
        }
        return nil
    }

    static func loopbackRetryDelay(for error: NSError, targetIP: String, retries: Int) -> TimeInterval? {
        guard targetIP == DeviceConnectionContext.defaultTargetIPAddress,
              error.userInfo["ConnectionStage"] as? String == Stage.tunnel.rawValue else {
            return nil
        }
        if retries == 1, isDeviceSocketFailure(error) { return 1.5 }
        if retries == 2, isDeviceSocketFailure(error) { return 3.0 }
        guard retries == 0 else { return nil }
        let problem = knownProblem(error)
        if problem == nil || problem == .connectionRefused ||
            error.localizedDescription.localizedCaseInsensitiveContains("connection reset by peer") {
            return 0.6
        }
        return nil
    }

    private static func isDeviceSocketFailure(_ error: NSError) -> Bool {
        error.userInfo["ConnectionStage"] as? String == Stage.tunnel.rawValue &&
            error.localizedDescription.localizedCaseInsensitiveContains("connect: device socket io failed")
    }

    static func assessment(
        isLocal: Bool,
        cellular: Bool,
        hasVPN: Bool?,
        loopback: Bool?,
        reachable: Bool?,
        networkUnavailable: Bool = false
    ) -> ConnectionDiagnosis {
        let problem: ConnectionDiagnosis.Problem
        if reachable == true {
            problem = .unknown
        } else if !isLocal {
            problem = reachable == false ? .serviceUnreachable : .unknown
        } else if hasVPN == false || (hasVPN == true && loopback == false) {
            problem = networkUnavailable ? .networkUnavailable : (hasVPN == false ? .noVPN : .vpnUnresponsive)
        } else if cellular {
            problem = .cellular
        } else if loopback == true && reachable == false {
            problem = .serviceUnreachable
        } else {
            problem = .unknown
        }
        return ConnectionDiagnosis(problem: problem, isLocal: isLocal)
    }

    static func networkConditions() -> NetworkConditions? {
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "com.stik.connectionNetworkCheck")
        let completion = DispatchSemaphore(value: 0)
        var conditions: NetworkConditions?
        monitor.pathUpdateHandler = { path in
            conditions = NetworkConditions(
                wifi: path.usesInterfaceType(.wifi),
                cellular: path.usesInterfaceType(.cellular)
            )
            completion.signal()
        }
        monitor.start(queue: queue)
        _ = completion.wait(timeout: .now() + 0.5)
        monitor.cancel()
        return queue.sync { conditions }
    }

    private static func hasActiveTunnel() -> Bool? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return nil }
        defer { freeifaddrs(first) }
        var current = first
        while let interface = current {
            defer { current = interface.pointee.ifa_next }
            guard String(cString: interface.pointee.ifa_name).hasPrefix("utun"),
                  interface.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  let address = interface.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            return true
        }
        return false
    }

    private static func testService(targetIP: String, port: UInt16) -> Bool {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return false }
        let queue = DispatchQueue(label: "com.stik.connectionServiceCheck")
        let completion = DispatchSemaphore(value: 0)
        let connection = NWConnection(host: NWEndpoint.Host(targetIP), port: endpointPort, using: .tcp)
        var reachable = false
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                reachable = true
                completion.signal()
            case .failed:
                completion.signal()
            default:
                break
            }
        }
        connection.start(queue: queue)
        _ = completion.wait(timeout: .now() + 1.5)
        connection.cancel()
        return queue.sync { reachable }
    }
}
