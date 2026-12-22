import AppKit
import SwiftUI

/// One pane's find bar. Memory only; never saved with the session.
@MainActor
final class TerminalFindState: ObservableObject {
    let sessionID: String
    @Published var query = ""
    /// Changed only through `TerminalFind`, which also keeps `openSessionIDs` in step.
    @Published fileprivate(set) var isOpen = false
    /// Ghostty refused `search:` for the current query.
    @Published var failed = false
    /// Total matches from Ghostty (`search_total`). Nil when there is no active search result.
    @Published var matchTotal: Int?
    /// 0-based selected match from Ghostty (`search_selected`), newest first.
    @Published var matchSelected: Int?
    /// Set to move the keyboard into the field and select its text; the field clears it.
    @Published var wantsFieldFocus = false
    weak var terminal: SSHTerminalNSView?
    fileprivate var pendingSearch: DispatchWorkItem?
    /// After a new query, jump to the newest match once Ghostty reports any hits.
    fileprivate var wantsInitialSelection = false

    init(sessionID: String) {
        self.sessionID = sessionID
    }

    /// Chrome-style `1/5`. Empty query or no report yet shows nothing; no hits show `0/0`.
    var matchLabel: String? {
        guard !query.isEmpty, !failed else { return nil }
        guard let total = matchTotal else { return nil }
        if total == 0 { return "0/0" }
        if let selected = matchSelected {
            return "\(selected + 1)/\(total)"
        }
        return "-/\(total)"
    }
}

/// Find bars keyed by terminal session. The engine keeps the matches and highlights; the bar sends
/// `search:` / `navigate_search:` / `end_search`, and Ghostty reports `search_total` /
/// `search_selected` for the Chrome-style counter.
@MainActor
final class TerminalFind: ObservableObject {
    static let shared = TerminalFind()

    /// Typing pauses this long before the terminal searches again.
    static let searchDelay: TimeInterval = 0.12

    @Published private(set) var states: [String: TerminalFindState] = [:]
    /// Panes whose bar is showing. The canvas moves those terminals down so the bar hides no rows;
    /// Ghostty scrolls the current match to the top row.
    @Published private(set) var openSessionIDs: Set<String> = []

    /// The find field that has the keyboard in the key window, if any.
    static var editingField: TerminalFindTextField? {
        guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isFieldEditor,
              let delegate = editor.delegate else { return nil }
        // The field editor's delegate is the NSTextField being edited; Swift does not see that conformance.
        return (delegate as AnyObject) as? TerminalFindTextField
    }

    /// ⌘F. Opens the focused pane's bar, or selects the field's text when it is already open.
    func showFindBar() {
        guard let state = focusedState(creating: true) else { return }
        let wasOpen = state.isOpen
        setOpen(state, true)
        state.wantsFieldFocus = true
        if !wasOpen, !state.query.isEmpty {
            runSearch(state)
        }
    }

    /// ⌘G / ⇧⌘G. A closed bar with an earlier query opens again without taking the keyboard.
    func navigate(forward: Bool) {
        guard let state = focusedState(creating: false), !state.query.isEmpty else { return }
        if !state.isOpen {
            setOpen(state, true)
            // This call already ends with navigate_search; do not also auto-select
            // on the first total, or ⌘G would skip ahead by one.
            runSearch(state, selectFirst: false)
        } else if state.pendingSearch != nil {
            runSearch(state, selectFirst: false)
        }
        let direction: String
        if forward {
            direction = "next"
        } else {
            direction = "previous"
        }
        state.terminal?.performBindingAction("navigate_search:\(direction)")
    }

    /// ⌘E. Searches for the first line of the terminal's selection. `readSelection()` is used instead of
    /// the engine's `search_selection`, which would not tell the bar what it searched for.
    func useSelectionForFind() {
        guard let state = focusedState(creating: true),
              let selection = state.terminal?.attachedSurface?.readSelection() else { return }
        let trimmed = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = trimmed.components(separatedBy: .newlines).first ?? ""
        guard !firstLine.isEmpty else { return }
        state.query = firstLine
        setOpen(state, true)
        runSearch(state)
    }

    /// Esc or the close button: clears the highlights and gives the keyboard back to the terminal.
    func close(_ state: TerminalFindState) {
        state.pendingSearch?.cancel()
        state.pendingSearch = nil
        setOpen(state, false)
        state.failed = false
        clearMatchCounts(state)
        state.wantsInitialSelection = false
        state.wantsFieldFocus = false
        guard let terminal = state.terminal else { return }
        terminal.performBindingAction("end_search")
        terminal.window?.makeFirstResponder(terminal)
    }

    func updateMatchTotal(_ total: Int?, for sessionID: String?) {
        guard let sessionID, let state = states[sessionID] else { return }
        state.matchTotal = total
        // Ghostty's `search:` only highlights; selection needs `navigate_search`.
        // Wait until the first non-zero total so scrollback hits are not missed.
        guard state.wantsInitialSelection, let total, total > 0, state.matchSelected == nil else { return }
        state.wantsInitialSelection = false
        state.terminal?.performBindingAction("navigate_search:next")
    }

    func updateMatchSelected(_ selected: Int?, for sessionID: String?) {
        guard let sessionID, let state = states[sessionID] else { return }
        state.matchSelected = selected
        if selected != nil {
            state.wantsInitialSelection = false
        }
    }

    /// Esc typed in a terminal whose bar is open. Ghostty would end its search on the same key.
    func closeForFocusedTerminal() -> Bool {
        guard let terminal = FocusedTerminal.current,
              let id = terminal.sessionID,
              let state = states[id], state.isOpen else { return false }
        close(state)
        return true
    }

    func queryChanged(_ state: TerminalFindState) {
        state.pendingSearch?.cancel()
        let work = DispatchWorkItem { [weak self, weak state] in
            MainActor.assumeIsolated {
                guard let self, let state else { return }
                self.runSearch(state)
            }
        }
        state.pendingSearch = work
        DispatchQueue.main.asyncAfter(deadline: .now() + TerminalFind.searchDelay, execute: work)
    }

    /// The pane closed.
    func forget(_ sessionID: String) {
        guard let state = states.removeValue(forKey: sessionID) else { return }
        state.pendingSearch?.cancel()
        state.pendingSearch = nil
        openSessionIDs.remove(sessionID)
    }

    private func setOpen(_ state: TerminalFindState, _ open: Bool) {
        state.isOpen = open
        if open {
            openSessionIDs.insert(state.sessionID)
        } else {
            openSessionIDs.remove(state.sessionID)
        }
    }

    private func runSearch(_ state: TerminalFindState, selectFirst: Bool = true) {
        state.pendingSearch?.cancel()
        state.pendingSearch = nil
        guard let terminal = state.terminal else { return }
        if state.query.isEmpty {
            terminal.performBindingAction("end_search")
            state.failed = false
            clearMatchCounts(state)
            state.wantsInitialSelection = false
            return
        }
        // Drop the previous counter until Ghostty reports the new totals, so a
        // shorter query does not keep showing the old "3/12" for a beat.
        clearMatchCounts(state)
        state.wantsInitialSelection = selectFirst
        let accepted = terminal.performBindingAction("search:\(state.query)")
        state.failed = !accepted
        if !accepted {
            state.wantsInitialSelection = false
        }
    }

    private func clearMatchCounts(_ state: TerminalFindState) {
        state.matchTotal = nil
        state.matchSelected = nil
    }

    /// The pane whose find field has the keyboard, else the focused terminal's pane.
    private func focusedState(creating: Bool) -> TerminalFindState? {
        if let state = TerminalFind.editingField?.findState {
            return state
        }
        guard let terminal = FocusedTerminal.current, let id = terminal.sessionID else { return nil }
        if let existing = states[id] {
            existing.terminal = terminal
            return existing
        }
        guard creating else { return nil }
        let state = TerminalFindState(sessionID: id)
        state.terminal = terminal
        states[id] = state
        return state
    }
}

/// Strip under a pane's title bar (and under the connection banner when both show).
struct TerminalFindBar: View {
    @Environment(\.workspaceGradientStyle) private var gradientStyle
    @Environment(\.windowChrome) private var chrome
    @ObservedObject var state: TerminalFindState
    /// Re-renders the button hints when a shortcut changes.
    @AppStorage(AppShortcuts.revisionKey) private var shortcutsRevision = 0
    /// The field took the keyboard; the pane becomes the selected one.
    var onFocus: () -> Void
    @State private var isFieldFocused = false

    var body: some View {
        let _ = shortcutsRevision
        if state.isOpen {
            HStack(spacing: Theme.Space.s) {
                let surfaceFill = chrome.gradientControlFill(for: gradientStyle, isFocused: isFieldFocused)
                    ?? (isFieldFocused ? chrome.sidebarBackground : chrome.elevated)
                HStack(spacing: 6) {
                    TerminalFindField(state: state, onFocus: onFocus, onFocusChange: { isFieldFocused = $0 })
                    if !state.query.isEmpty {
                        Button {
                            state.query = ""
                            TerminalFind.shared.queryChanged(state)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(chrome.secondary)
                        }
                        .buttonStyle(FamilyPlainButtonStyle())
                        .accessibilityLabel(Text("Clear Search"))
                    }
                }
                .padding(.horizontal, 9)
                .frame(maxWidth: Theme.PaneStyle.findFieldMaxWidth)
                .frame(height: Theme.PaneStyle.findFieldHeight)
                .background(surfaceFill, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                .inputFocusRing(isFieldFocused)
                if let label = state.matchLabel {
                    Text(label)
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(chrome.secondary)
                        .lineLimit(1)
                        .accessibilityLabel(Text(label))
                }
                // Ghostty's `navigate_search:next` starts at the bottom match and walks up into older
                // output, so ↑ is Find Next and ↓ is Find Previous, as in Ghostty's own find bar.
                button(
                    "chevron.up",
                    help: TerminalFindBar.help(String(localized: "Find Next"), AppShortcuts.display(for: .findNext))
                ) {
                    TerminalFind.shared.navigate(forward: true)
                }
                button(
                    "chevron.down",
                    help: TerminalFindBar.help(String(localized: "Find Previous"), AppShortcuts.display(for: .findPrevious))
                ) {
                    TerminalFind.shared.navigate(forward: false)
                }
                Spacer(minLength: 0)
                button("xmark", help: TerminalFindBar.help(String(localized: "Hide Find Bar"), "Esc")) {
                    TerminalFind.shared.close(state)
                }
            }
            .padding(.horizontal, Theme.Space.m)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                chrome.hairline.frame(height: 1).allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
    }

    private static func help(_ title: String, _ shortcut: String) -> String {
        "\(title) (\(shortcut))"
    }

    private func button(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: Theme.PaneStyle.findIconSize, weight: .medium))
                .foregroundStyle(chrome.secondary)
                .frame(width: Theme.PaneStyle.findButtonSize, height: Theme.PaneStyle.findButtonSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(FamilyButtonStyle())
        .help(help)
        .accessibilityLabel(Text(help))
    }
}

/// The query field. AppKit rather than SwiftUI so ⏎ / ⇧⏎ / Esc and "take the keyboard now" are reliable.
final class TerminalFindTextField: NSTextField {
    weak var findState: TerminalFindState?
    var onFocus: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            onFocus?()
            if let onFocusChange { DispatchQueue.main.async { onFocusChange(true) } }
        }
        FocusedTerminal.shared.refreshSoon()
        return accepted
    }

}

struct TerminalFindField: NSViewRepresentable {
    @Environment(\.windowChrome) private var chrome
    @ObservedObject var state: TerminalFindState
    var onFocus: () -> Void
    var onFocusChange: ((Bool) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(onFocusChange: onFocusChange) }

    func makeNSView(context: Context) -> TerminalFindTextField {
        let field = TerminalFindTextField()
        field.isBezeled = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.font = .systemFont(ofSize: 13)
        field.placeholderString = String(localized: "Find in Terminal")
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: TerminalFindTextField, context: Context) {
        context.coordinator.onFocusChange = onFocusChange
        field.applyInputColors(text: NSColor(state.failed ? chrome.danger : chrome.text),
                               background: .clear)
        field.findState = state
        field.onFocus = onFocus
        field.onFocusChange = onFocusChange
        if field.stringValue != state.query {
            field.stringValue = state.query
        }
        if state.wantsFieldFocus {
            DispatchQueue.main.async { [weak field, weak state] in
                MainActor.assumeIsolated {
                    guard let field, let state, state.wantsFieldFocus else { return }
                    state.wantsFieldFocus = false
                    guard let window = field.window else { return }
                    window.makeFirstResponder(field)
                    field.currentEditor()?.selectAll(nil)
                }
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TerminalFindTextField, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width, height: nsView.intrinsicContentSize.height)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var onFocusChange: ((Bool) -> Void)?
        init(onFocusChange: ((Bool) -> Void)?) { self.onFocusChange = onFocusChange }
        func controlTextDidBeginEditing(_ notification: Notification) {
            onFocusChange?(true)
        }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? TerminalFindTextField,
                  let state = field.findState else { return }
            // Pinyin still being composed is not a query yet.
            if let editor = notification.userInfo?["NSFieldEditor"] as? NSTextView, editor.hasMarkedText() {
                return
            }
            state.query = field.stringValue
            TerminalFind.shared.queryChanged(state)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            onFocusChange?(false)
            FocusedTerminal.shared.refreshSoon()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard let field = control as? TerminalFindTextField, let state = field.findState else { return false }
            if selector == #selector(NSResponder.insertNewline(_:)) {
                let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
                TerminalFind.shared.navigate(forward: !shift)
                return true
            }
            if selector == #selector(NSResponder.cancelOperation(_:)) {
                TerminalFind.shared.close(state)
                return true
            }
            return false
        }
    }
}
