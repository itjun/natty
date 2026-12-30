import SwiftUI

@MainActor
final class TerminalProgramStatus: ObservableObject {
    static let shared = TerminalProgramStatus()
    @Published private(set) var programs: [String: TerminalProgram] = [:]
    /// 前台程序自己报告正在干活的会话。
    @Published private(set) var workingSessions: Set<String> = []

    func update(_ program: TerminalProgram?, sessionID: String) {
        if programs[sessionID] != program { programs[sessionID] = program }
    }

    func setWorking(_ isWorking: Bool, sessionID: String) {
        guard workingSessions.contains(sessionID) != isWorking else { return }
        if isWorking { workingSessions.insert(sessionID) } else { workingSessions.remove(sessionID) }
    }
}

struct TerminalProgramIcon: View {
    @Environment(\.windowChrome) private var chrome
    @ObservedObject private var shell = RemoteShellStatus.shared
    @ObservedObject private var local = TerminalProgramStatus.shared
    let tab: TerminalTab
    var isSelected = false
    var tint: Color? = nil

    static func program(for tab: TerminalTab) -> TerminalProgram {
        let shell = RemoteShellStatus.shared
        let local = TerminalProgramStatus.shared
        if tab.exited { return .init(kind: .shell, name: tab.isLocal ? (LocalTerminal.shellExecutable as NSString).lastPathComponent : "SSH") }
        if let state = shell.states[tab.sessionID], state.isRunning,
           let command = state.runningCommand, let identified = TerminalProgram.identify(command: command),
           identified.kind != .command { return identified }
        if let identified = local.programs[tab.sessionID] { return identified }
        if let state = shell.states[tab.sessionID], state.isRunning, let command = state.runningCommand,
           let identified = TerminalProgram.identify(command: command) { return identified }
        return .init(kind: .shell, name: tab.isLocal ? (LocalTerminal.shellExecutable as NSString).lastPathComponent : "SSH")
    }

    var body: some View {
        let current = Self.program(for: tab)
        Group {
            switch current.kind {
            case .shell, .command: Image(systemName: "terminal")
            case .claude: Image(systemName: "asterisk")
            case .htop: Image(systemName: "chart.bar.xaxis")
            case .btop: Image(systemName: "gauge.with.dots.needle.33percent")
            default: Image("ProgramIcon-" + current.kind.rawValue).renderingMode(.template).resizable().scaledToFit()
            }
        }
        .font(.system(size: 16, weight: .regular))
        .frame(width: 18, height: 18)
        .foregroundStyle(tint ?? (isSelected ? chrome.accent : chrome.secondary))
        .help(String(format: String(localized: "Current program: %@"), current.name))
        .accessibilityLabel(Text(verbatim: String(format: String(localized: "Current program: %@"), current.name)))
    }
}
