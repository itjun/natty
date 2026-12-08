import Foundation

@main
struct CommandFollowTests {
    @MainActor
    static func main() {
        noHistoryStaysQuiet()
        learnsTheCommandThatActuallyFollowed()
        tieKeepsTheEarlierRow()
        failureOffersTheSameCommand()
        rerunDoesNotPointAtItself()
        titleMatchRejectsAShortPrefix()
        mismatchedFinishIsIgnored()
        selectionMovesOnlyAfterSuccessOnTheFinishedCommand()
        memorySurvivesANewTracker()
        print("Command follow tests passed")
    }

    static func noHistoryStaysQuiet() {
        let command = UUID()
        assert(CommandFollow.suggestion(outcome: nil, visible: [command], memory: CommandFollowMemory()) == nil)
        assert(CommandFollow.suggestion(outcome: .succeeded(command), visible: [command], memory: CommandFollowMemory()) == nil)
        assert(CommandFollow.suggestion(outcome: .running(command), visible: [command], memory: CommandFollowMemory()) == nil)
    }

    static func learnsTheCommandThatActuallyFollowed() {
        let first = UUID(), second = UUID(), other = UUID()
        var memory = CommandFollowMemory()
        let started = CommandFollow.deliver(previous: .succeeded(first), memory: memory, commandID: second)
        memory = started.memory
        let visible = [first, other, second]
        let suggestion = CommandFollow.suggestion(outcome: .succeeded(first), visible: visible, memory: memory)
        assert(suggestion == CommandFollowSuggestion(commandID: second, reason: .next))
        assert(CommandFollow.suggestion(outcome: .running(first), visible: visible, memory: memory)?.commandID == second)
        assert(CommandFollow.suggestion(outcome: .succeeded(first), visible: [first, other], memory: memory) == nil)
        let whileRunning = CommandFollow.deliver(previous: .running(first), memory: CommandFollowMemory(), commandID: second)
        assert(whileRunning.memory.next(after: first, visible: [first, second]) == second)
    }

    static func tieKeepsTheEarlierRow() {
        let first = UUID(), left = UUID(), right = UUID()
        var memory = CommandFollowMemory()
        memory.note(from: first, to: right)
        memory.note(from: first, to: left)
        assert(memory.next(after: first, visible: [first, left, right]) == left)
    }

    static func failureOffersTheSameCommand() {
        let first = UUID(), second = UUID()
        var memory = CommandFollowMemory()
        memory.note(from: first, to: second)
        let suggestion = CommandFollow.suggestion(outcome: .failed(first), visible: [first, second], memory: memory)
        assert(suggestion == CommandFollowSuggestion(commandID: first, reason: .retry))
        assert(CommandFollow.suggestion(outcome: .failed(first), visible: [second], memory: memory) == nil)
    }

    static func rerunDoesNotPointAtItself() {
        let command = UUID()
        let started = CommandFollow.deliver(previous: .succeeded(command), memory: CommandFollowMemory(), commandID: command)
        assert(started.memory.edges.isEmpty)
        assert(started.outcome == .running(command))
    }

    static func titleMatchRejectsAShortPrefix() {
        let script = "printf '%s\\n' 'sidebar fixture'\necho done"
        assert(CommandFollow.matches(script, command: script))
        assert(CommandFollow.matches("printf '%s\\n' 'sidebar fixture'", command: script))
        assert(!CommandFollow.matches("printf", command: script))
        let long = String(repeating: "a", count: CommandFollowMemory.reportedCommandLimit)
        assert(CommandFollow.matches(long, command: long + " tail"))
        assert(!CommandFollow.matches(String(repeating: "a", count: 199), command: String(repeating: "a", count: 220)))
        assert(CommandFollow.finish(pendingID: UUID(), pendingText: script, reportedText: "ls", exitCode: 0) == nil)
        let pending = UUID()
        assert(CommandFollow.finish(pendingID: pending, pendingText: script, reportedText: nil, exitCode: 0) == .succeeded(pending))
        assert(CommandFollow.finish(pendingID: pending, pendingText: script, reportedText: script, exitCode: nil) == .failed(pending))
        assert(CommandFollow.finish(pendingID: nil, pendingText: script, reportedText: script, exitCode: 0) == nil)
    }

    static func mismatchedFinishIsIgnored() {
        assert(CommandFollow.finish(pendingID: UUID(), pendingText: "make build", reportedText: "git status", exitCode: 0) == nil)
    }

    static func selectionMovesOnlyAfterSuccessOnTheFinishedCommand() {
        let finished = UUID(), next = UUID(), other = UUID()
        let suggestion = CommandFollowSuggestion(commandID: next, reason: .next)
        assert(CommandFollow.selectionAfterFinish(current: finished, outcome: .succeeded(finished), suggestion: suggestion) == next)
        assert(CommandFollow.selectionAfterFinish(current: other, outcome: .succeeded(finished), suggestion: suggestion) == nil)
        assert(CommandFollow.selectionAfterFinish(current: finished, outcome: .failed(finished), suggestion: CommandFollowSuggestion(commandID: finished, reason: .retry)) == nil)
        assert(CommandFollow.selectionAfterFinish(current: finished, outcome: .running(finished), suggestion: suggestion) == nil)
        assert(CommandFollow.selectionAfterFinish(current: finished, outcome: .succeeded(finished), suggestion: nil) == nil)
    }

    @MainActor
    static func memorySurvivesANewTracker() {
        let suite = "command-follow-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = UUID(), second = UUID()
        let session = "session"
        let tracker = CommandFollowTracker(defaults: defaults, storageKey: CommandFollowMemory.storageKey)
        tracker.didDeliver(commandID: first, commandText: "make build", sessionID: session)
        tracker.noteCommandFinished(sessionID: session, text: "make build", exitCode: 0)
        tracker.didDeliver(commandID: second, commandText: "make test", sessionID: session)
        let restored = CommandFollowTracker(defaults: defaults, storageKey: CommandFollowMemory.storageKey)
        let suggestion = restored.suggestion(sessionID: "another", visibleIDs: [first, second])
        assert(suggestion == nil, "另一台终端的会话不能用这条记录")
        let same = CommandFollowTracker(defaults: defaults, storageKey: CommandFollowMemory.storageKey)
        same.didDeliver(commandID: first, commandText: "make build", sessionID: "fresh")
        same.noteCommandFinished(sessionID: "fresh", text: "make build", exitCode: 0)
        assert(same.suggestion(sessionID: "fresh", visibleIDs: [first, second]) == CommandFollowSuggestion(commandID: second, reason: .next))
        same.noteCommandStarted(sessionID: "fresh", text: "ls")
        same.didDeliver(commandID: first, commandText: "make build", sessionID: "typed")
        same.noteCommandStarted(sessionID: "typed", text: "ls")
        same.noteCommandFinished(sessionID: "typed", text: "ls", exitCode: 0)
        assert(same.outcome(for: "typed") == .running(first), "手打的命令不能改写刚送出的快捷命令结果")
    }
}
