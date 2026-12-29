import Foundation

/// 只保存标签 UUID、时间、固定类别、数值和系统接口名。禁止保存地址、账号、命令和终端文本。
struct SSHDiagnostic: Codable, Identifiable {
    enum Event: String, Codable {
        case started, attached, interrupted, networkChanged, routeObserved, routeChanged
        case retry, paused, recovered, failed, stopped
        var title: String {
            switch self {
            case .started: String(localized: "Connecting…")
            case .attached: String(localized: "Reattached to terminal host")
            case .interrupted: String(localized: "SSH connection interrupted")
            case .networkChanged: String(localized: "Network path changed")
            case .routeObserved: String(localized: "SSH route")
            case .routeChanged: String(localized: "SSH route changed")
            case .retry: String(localized: "Reconnecting…")
            case .paused: String(localized: "Automatic reconnect paused")
            case .recovered: String(localized: "Reconnected")
            case .failed: String(localized: "Connection closed")
            case .stopped: String(localized: "Reconnect cancelled")
            }
        }
    }

    // 系统默认接口与目标地址的路由分开记录。分流 VPN 可以只改变后者。
    enum Path: Codable, Equatable {
        case system(primary: [String], interfaces: [String])
        case offline
        case route(SSHNetworkPath.Route)

        private static func isInterfaceName(_ name: String) -> Bool {
            name.utf8.count < 16 && name.range(
                of: #"^(en|utun|tun|tap|ppp|ipsec|bridge|bond|vlan|awdl|llw|anpi|ap|lo|gif|stf|vnic|p2p|vmnet)[0-9]+\z"#,
                options: .regularExpression) != nil
        }

        init(network: NetworkRecoveryMonitor.State) {
            guard network.isAvailable else { self = .offline; return }
            self = .system(primary: network.primaryInterfaces.filter(Path.isInterfaceName),
                           interfaces: network.interfaces.filter(Path.isInterfaceName))
        }

        init(route: SSHNetworkPath.Route) {
            switch route {
            case .direct(let name), .tunnel(let name):
                self = .route(Path.isInterfaceName(name) ? route : .unknown)
            case .unknown, .unreachable: self = .route(route)
            }
        }

        var title: String {
            switch self {
            case .system(let primary, _):
                primary.isEmpty ? String(localized: "Network available")
                    : String(localized: "Default interface") + " " + primary.joined(separator: ", ")
            case .offline: String(localized: "Network unavailable")
            case .route(.unknown): String(localized: "Unknown")
            case .route(let route): route.title
            }
        }

        func change(from previous: Path?) -> String {
            guard let previous else { return title }
            var parts = [previous.title == title ? title : previous.title + " → " + title]
            if case .system(_, let before) = previous, case .system(_, let after) = self {
                parts += before.filter { !after.contains($0) }.map { "−" + $0 }
                parts += after.filter { !before.contains($0) }.map { "+" + $0 }
            }
            return parts.joined(separator: "  ")
        }
    }
    let id: UUID
    let tab: UUID
    let time: Date
    let event: Event
    let failure: SSHFailure?
    let exit: Int32?
    let signal: Int32?
    let attempt: Int?
    let elapsed: Int?
    let path: Path?
    let previousPath: Path?
    var line: String {
        var parts = [time.formatted(date: .abbreviated, time: .standard)]
        if event == .interrupted, let failure, failure.isSharedConnectionClosed || failure == .reset {
            parts.append(failure.title)
        } else {
            parts.append(event.title)
            if let failure { parts.append(failure.title) }
        }
        if let exit { parts.append("exit \(exit)") }
        if let signal { parts.append("signal \(signal)") }
        if let attempt, attempt > 0 { parts.append("#\(attempt)") }
        if let elapsed { parts.append("\(elapsed) s") }
        if let path {
            if case .route = path, event != .routeObserved && event != .routeChanged {
                parts.append(String(localized: "SSH route") + " " + path.title)
            } else {
                parts.append(path.change(from: previousPath))
            }
        }
        return parts.joined(separator: "  ")
    }
}

@MainActor
final class SSHConnectionDiagnostics: ObservableObject {
    @Published private(set) var entries: [SSHDiagnostic]
    private var pendingSave: Task<Void, Never>?
    private let storage: UserDefaults
    private let key = "ssh.connectionHistory"
    private static func retained(_ entries: [SSHDiagnostic]) -> [SSHDiagnostic] {
        let cutoff = Date().addingTimeInterval(-7 * 86400)
        return Array(entries.filter { $0.time >= cutoff }.suffix(512))
    }

    init(storage: UserDefaults = .standard) {
        self.storage = storage
        let data = storage.data(forKey: key)
        let saved = data.flatMap { try? JSONDecoder().decode([SSHDiagnostic].self, from: $0) } ?? []
        entries = Self.retained(saved)
        if entries.count != saved.count { save() }
    }

    func recordRoute(_ tab: UUID, _ route: SSHNetworkPath.Route, previous: SSHNetworkPath.Route?) {
        let path = SSHDiagnostic.Path(route: route)
        let previousPath = previous.map { SSHDiagnostic.Path(route: $0) }
        guard path != previousPath else { return }
        let isChange = previousPath != nil && previousPath != .route(.unknown) && path != .route(.unknown)
        record(tab, isChange ? .routeChanged : .routeObserved, path: path, previousPath: previousPath)
    }

    func record(_ tab: UUID, _ event: SSHDiagnostic.Event, failure: SSHFailure? = nil,
                exit: Int32? = nil, signal: Int32? = nil, attempt: Int? = nil, elapsed: Int? = nil,
                path: SSHDiagnostic.Path? = nil, previousPath: SSHDiagnostic.Path? = nil) {
        let entry = SSHDiagnostic(id: UUID(), tab: tab, time: Date(), event: event, failure: failure,
                                  exit: exit, signal: signal, attempt: attempt, elapsed: elapsed,
                                  path: path, previousPath: previousPath)
        entries = Self.retained(entries + [entry])
        guard pendingSave == nil else { return }
        pendingSave = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            self?.save()
        }
    }

    func save() {
        pendingSave?.cancel()
        pendingSave = nil
        if let data = try? JSONEncoder().encode(entries) { storage.set(data, forKey: key) }
    }
}
