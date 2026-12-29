import Foundation

/// 仅保存标签 UUID、时间、固定事件类别及数值。禁止传入主机、路径、命令和终端文本。
struct SSHDiagnostic: Codable, Identifiable {
    enum Event: String, Codable {
        case started, attached, interrupted, networkChanged, retry, paused, recovered, failed, stopped
        var title: String {
            switch self {
            case .started: String(localized: "Connecting…")
            case .attached: String(localized: "Reattached to terminal host")
            case .interrupted: String(localized: "SSH connection interrupted")
            case .networkChanged: String(localized: "Network path changed")
            case .retry: String(localized: "Reconnecting…")
            case .paused: String(localized: "Automatic reconnect paused")
            case .recovered: String(localized: "Reconnected")
            case .failed: String(localized: "Connection closed")
            case .stopped: String(localized: "Reconnect cancelled")
            }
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

    func record(_ tab: UUID, _ event: SSHDiagnostic.Event, failure: SSHFailure? = nil,
                exit: Int32? = nil, signal: Int32? = nil, attempt: Int? = nil, elapsed: Int? = nil) {
        let entry = SSHDiagnostic(id: UUID(), tab: tab, time: Date(), event: event, failure: failure,
                                  exit: exit, signal: signal, attempt: attempt, elapsed: elapsed)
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
