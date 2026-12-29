import Foundation
import Darwin

enum SSHNetworkPath {
    enum Route: Equatable, Codable {
        case unknown, unreachable, direct(String), tunnel(String)
        var isTunnel: Bool { if case .tunnel = self { return true }; return false }
        var title: String {
            switch self {
            case .unknown: String(localized: "Default SSH route")
            case .unreachable: String(localized: "No route to host")
            case .direct(let name): name
            case .tunnel(let name): "VPN " + name
            }
        }
    }

    /// 仅查询本机路由表。代理、跳板、域名均交给 ssh，不解析 DNS，也不发探测包。
    static func address(for configuration: ResolvedSSHConfiguration) -> String? {
        guard !configuration.usesProxy else { return nil }
        return SSHNetworkPath.numericAddress(configuration.hostName)
    }

    static func numericAddress(_ host: String) -> String? {
        var v4 = in_addr(), v6 = in6_addr()
        return inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1 ? host : nil
    }

    static func lookup(_ address: String) async -> Route {
        await Task.detached(priority: .utility) {
            let route = Process(), pipe = Pipe()
            route.executableURL = URL(fileURLWithPath: "/sbin/route")
            route.arguments = ["-n", "get", address.contains(":") ? "-inet6" : "-inet", address]
            route.standardInput = FileHandle.nullDevice
            route.standardOutput = pipe
            route.standardError = FileHandle.nullDevice
            do { try route.run() } catch { return Route.unknown }
            let timeout = DispatchWorkItem { if route.isRunning { route.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: timeout)
            defer { timeout.cancel() }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            route.waitUntilExit()
            guard route.terminationStatus == 0 else { return .unknown }
            let text = String(decoding: data, as: UTF8.self)
            if text.contains("REJECT") || text.contains("BLACKHOLE") { return .unreachable }
            for line in text.split(separator: "\n") {
                let parts = line.split(whereSeparator: \.isWhitespace)
                guard parts.first == "interface:", parts.count == 2 else { continue }
                let name = String(parts[1])
                return ["utun", "tun", "ppp", "ipsec"].contains(where: name.hasPrefix) ? .tunnel(name) : .direct(name)
            }
            return .unknown
        }.value
    }
}
