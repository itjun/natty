import Combine
import Foundation

enum CommandFollowReason: Equatable {
    case next
    case retry
}

struct CommandFollowSuggestion: Equatable {
    var commandID: UUID
    var reason: CommandFollowReason
}

enum CommandFollowOutcome: Equatable {
    case running(UUID)
    case succeeded(UUID)
    case failed(UUID)

    var commandID: UUID {
        switch self {
        case .running(let id), .succeeded(let id), .failed(let id):
            return id
        }
    }
}

/// 同一终端里，一条命令结束后用户接着跑过哪些命令。只记命令 ID，不记命令正文。
struct CommandFollowMemory: Codable, Equatable {
    struct Edge: Codable, Equatable {
        var from: UUID
        var to: UUID
        var count: Int
    }

    static let storageKey = "CommandFollow.v1"
    /// Shell 标题最多保留这么多字符，更长的命令只能对上前缀。
    static let reportedCommandLimit = 200
    static let edgeLimit = 400

    var edges: [Edge] = []

    mutating func note(from: UUID, to: UUID) {
        guard from != to else { return }
        if let index = edges.firstIndex(where: { $0.from == from && $0.to == to }) {
            edges[index].count = min(edges[index].count + 1, 99)
        } else {
            edges.append(Edge(from: from, to: to, count: 1))
        }
        if edges.count > Self.edgeLimit {
            edges.sort { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.from.uuidString < rhs.from.uuidString
            }
            edges.removeLast(edges.count - Self.edgeLimit)
        }
    }

    /// 次数高的优先；次数相同则保留当前列表里更靠前的那条，避免每次打开跳动。
    func next(after commandID: UUID, visible: [UUID]) -> UUID? {
        let visibleIndex = Dictionary(uniqueKeysWithValues: visible.enumerated().map { ($0.element, $0.offset) })
        return edges
            .filter { $0.from == commandID && visibleIndex[$0.to] != nil }
            .max { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count < rhs.count }
                return (visibleIndex[lhs.to] ?? 0) > (visibleIndex[rhs.to] ?? 0)
            }?.to
    }
}

enum CommandFollow {
    static func deliver(previous: CommandFollowOutcome?, memory: CommandFollowMemory, commandID: UUID) -> (memory: CommandFollowMemory, outcome: CommandFollowOutcome) {
        var memory = memory
        // 退出码可能晚于下一次运行才到达，所以按送出顺序记。重复多次的那条会排到前面。
        if let previous, previous.commandID != commandID {
            memory.note(from: previous.commandID, to: commandID)
        }
        return (memory, .running(commandID))
    }

    /// 标题对不上这次送出的命令时返回 nil，避免把用户手打的命令记成快捷命令。
    static func finish(pendingID: UUID?, pendingText: String?, reportedText: String?, exitCode: Int?) -> CommandFollowOutcome? {
        guard let pendingID else { return nil }
        if let reportedText, !Self.matches(reportedText, command: pendingText) { return nil }
        if (exitCode ?? 1) != 0 { return .failed(pendingID) }
        return .succeeded(pendingID)
    }

    static func suggestion(outcome: CommandFollowOutcome?, visible: [UUID], memory: CommandFollowMemory) -> CommandFollowSuggestion? {
        guard let outcome, visible.contains(outcome.commandID) else { return nil }
        switch outcome {
        case .failed:
            return CommandFollowSuggestion(commandID: outcome.commandID, reason: .retry)
        case .running, .succeeded:
            guard let next = memory.next(after: outcome.commandID, visible: visible) else { return nil }
            return CommandFollowSuggestion(commandID: next, reason: .next)
        }
    }

    /// 成功落在用户正在看的那条命令上时，把选择移到下一条。失败和旁人的会话都不改选择。
    static func selectionAfterFinish(current: UUID?, outcome: CommandFollowOutcome?, suggestion: CommandFollowSuggestion?) -> UUID? {
        guard case .succeeded(let finished) = outcome, current == finished,
              suggestion?.reason == .next, let commandID = suggestion?.commandID else { return nil }
        return commandID
    }

    static func matches(_ reported: String, command: String?) -> Bool {
        let reported = reported.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reported.isEmpty, let command = command?.trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty else {
            return false
        }
        if reported == command { return true }
        let firstLine = command.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? command
        if reported == firstLine.trimmingCharacters(in: .whitespaces) { return true }
        return reported.count >= CommandFollowMemory.reportedCommandLimit && command.hasPrefix(reported)
    }
}

@MainActor
final class CommandFollowTracker: ObservableObject {
    static let shared = CommandFollowTracker()

    @Published private(set) var revision = 0
    @Published private(set) var lastEventSessionID: String?
    private var memory: CommandFollowMemory
    private var outcomes: [String: CommandFollowOutcome] = [:]
    private var pending: [String: (id: UUID, text: String)] = [:]
    private let defaults: UserDefaults
    private let storageKey: String

    init(defaults: UserDefaults = .standard, storageKey: String = CommandFollowMemory.storageKey) {
        self.defaults = defaults
        self.storageKey = storageKey
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode(CommandFollowMemory.self, from: data) {
            memory = decoded
        } else {
            memory = CommandFollowMemory()
        }
    }

    func suggestion(sessionID: String?, visibleIDs: [UUID]) -> CommandFollowSuggestion? {
        guard let sessionID else { return nil }
        return CommandFollow.suggestion(outcome: outcomes[sessionID], visible: visibleIDs, memory: memory)
    }

    func outcome(for sessionID: String) -> CommandFollowOutcome? {
        outcomes[sessionID]
    }

    func didDeliver(commandID: UUID, commandText: String, sessionID: String) {
        let delivered = CommandFollow.deliver(previous: outcomes[sessionID], memory: memory, commandID: commandID)
        memory = delivered.memory
        outcomes[sessionID] = delivered.outcome
        pending[sessionID] = (commandID, commandText)
        lastEventSessionID = sessionID
        save()
        revision += 1
    }

    func noteCommandStarted(sessionID: String, text: String?) {
        guard let pending = pending[sessionID], let text else { return }
        if !CommandFollow.matches(text, command: pending.text) {
            self.pending[sessionID] = nil
        }
    }

    func noteCommandFinished(sessionID: String, text: String?, exitCode: Int?) {
        let pending = pending.removeValue(forKey: sessionID)
        guard let outcome = CommandFollow.finish(pendingID: pending?.id, pendingText: pending?.text, reportedText: text, exitCode: exitCode) else { return }
        outcomes[sessionID] = outcome
        lastEventSessionID = sessionID
        revision += 1
    }

    func forget(sessionID: String) {
        pending[sessionID] = nil
        guard outcomes.removeValue(forKey: sessionID) != nil else { return }
        lastEventSessionID = sessionID
        revision += 1
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(memory) else { return }
        defaults.set(data, forKey: storageKey)
    }
}
