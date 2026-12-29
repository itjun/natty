import AppKit
import SwiftUI

/// Spotlight-style minimal host picker: type to filter, ↑↓ to move, ⏎ to connect,
/// ⌘⏎ to return to an existing terminal, ⌘-click to multi-select into a workspace.
/// Non-interactive Git aliases (such as `git@github.com`) are excluded.
struct HostPicker: View {
    @Environment(\.windowChrome) private var chrome
    @Environment(\.workspaceGradientStyle) private var gradientStyle
    @Environment(\.controlActiveState) private var controlActiveState
    @ObservedObject var model: AppModel
    @ObservedObject var window: WindowState
    @State private var query = ""
    @State private var highlighted: String?
    /// Set only by ↑↓, so hovering never scrolls the list under the mouse.
    @State private var keyboardTarget: String?
    @State private var hoveredAlias: String?
    @State private var ticked: [String] = []
    @State private var focusRequest = 0

    private var forFiles: Bool {
        window.hostPickerPurpose != .terminal
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var availableHosts: [SSHHost] {
        model.hosts.filter { !$0.isGitHost }
    }

    private var filtered: [SSHHost] {
        HostSearch.filter(availableHosts, query: query)
    }

    private func openCount(for alias: String) -> Int {
        let owned = Set(model.sidebarOrder(in: window))
        return model.tabs.filter { owned.contains($0.id) && $0.alias == alias && $0.hasTerminal && !$0.exited }.count
    }

    private func activeRank(for alias: String) -> Int? {
        if forFiles {
            return model.browsedDirectory(for: alias, in: window) != nil ? 0 : nil
        }
        guard let tab = model.existingTerminal(for: alias, in: window) else { return nil }
        return window.terminalMRU.firstIndex(of: tab.id) ?? Int.max
    }

    /// One list entry: a subtle divider, a config.d group header, or a host row.
    private enum PickerRow: Identifiable {
        case divider(String)
        case header(String)
        case host(SSHHost)

        var id: String {
            switch self {
            case .divider(let name): return "divider:\(name)"
            case .header(let title): return "header:\(title)"
            case .host(let host): return "host:\(host.alias)"
            }
        }
    }

    /// Without a search query, currently open/browsed hosts float to the top (ordered by MRU),
    /// separated by a hairline from the remaining hosts (preserving `config.d` group headers when present).
    /// With a query, matches stay in `HostSearch` relevance order.
    private var rows: [PickerRow] {
        let hosts = filtered
        guard trimmedQuery.isEmpty else {
            return hosts.map { .host($0) }
        }
        var active: [(host: SSHHost, rank: Int, index: Int)] = []
        var inactive: [SSHHost] = []
        for (index, host) in hosts.enumerated() {
            if let rank = activeRank(for: host.alias) {
                active.append((host, rank, index))
            } else {
                inactive.append(host)
            }
        }
        active.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            return lhs.index < rhs.index
        }

        var result: [PickerRow] = active.map { .host($0.host) }
        if !active.isEmpty && !inactive.isEmpty {
            result.append(.divider("active"))
        }

        var order: [String] = []
        var grouped: [String: [SSHHost]] = [:]
        for host in inactive {
            let key = host.source ?? ""
            if grouped[key] == nil { order.append(key) }
            grouped[key, default: []].append(host)
        }
        for key in order {
            if !key.isEmpty {
                result.append(.header(key))
            }
            for host in grouped[key] ?? [] {
                result.append(.host(host))
            }
        }
        return result
    }

    private var orderedAliases: [String] {
        rows.compactMap { row in
            if case .host(let host) = row { return host.alias }
            return nil
        }
    }

    private var placeholder: String {
        forFiles
            ? String(localized: "Search server to browse files…")
            : String(localized: "Search server name, group or IP…")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            searchBar
            chrome.hairline.frame(height: 1)

            if model.configFailed {
                emptyNotice(
                    primary: String(localized: "Could not read SSH config."),
                    secondary: String(localized: "Check SSH Config Access")
                )
            } else if filtered.isEmpty {
                if availableHosts.isEmpty {
                    emptyNotice(primary: String(localized: "SSH config has no hosts to connect to."), secondary: nil)
                } else {
                    VStack(spacing: Theme.Space.s) {
                        Text("No matching hosts")
                            .font(Theme.Font.rowMeta)
                            .foregroundStyle(chrome.secondary)
                        Button("Clear search") {
                            query = ""
                            focusRequest += 1
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(chrome.accent)
                        .clickableCursor()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(rows) { row in
                                switch row {
                                case .divider:
                                    chrome.hairline
                                        .frame(height: 1)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 5)
                                case .header(let title):
                                    Text(verbatim: title)
                                        .font(Theme.Font.sidebarSection)
                                        .foregroundStyle(chrome.tertiary)
                                        .padding(.horizontal, 12)
                                        .padding(.top, 8)
                                        .padding(.bottom, 3)
                                case .host(let host):
                                    hostRow(host)
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, 8)
                        .padding(.bottom, 10)
                    }
                    .onChange(of: keyboardTarget) { _, alias in
                        guard let alias else { return }
                        proxy.scrollTo("host:\(alias)", anchor: .center)
                    }
                }
            }

            if ticked.count >= 2 {
                multiSelectBar
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(gradientStyle == .solid ? chrome.background : Color.clear)
        .background {
            // ⌘↩ returns to an existing terminal (or confirms multi-select); Esc closes.
            Button("") { returnToExistingOrOpen() }
                .keyboardShortcut(.return, modifiers: .command)
                .labelsHidden()
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
            Button("") { window.hostPickerPresented = false }
                .keyboardShortcut(.cancelAction)
                .labelsHidden()
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .onAppear {
            highlighted = orderedAliases.first
            focusRequest += 1
        }
        .onChange(of: query) { _, _ in
            ticked = []
            highlighted = orderedAliases.first
        }
    }

    private func emptyNotice(primary: String, secondary: String?) -> some View {
        VStack(spacing: Theme.Space.xs) {
            Text(verbatim: primary)
                .font(Theme.Font.body)
                .foregroundStyle(chrome.secondary)
            if let secondary {
                Text(verbatim: secondary)
                    .font(Theme.Font.rowMeta)
                    .foregroundStyle(chrome.tertiary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var searchBar: some View {
        HStack(spacing: 11) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(chrome.tertiary)
            NativeSearchField(
                text: $query,
                placeholder: placeholder,
                identifier: "hosts.search",
                onMoveSelection: moveHighlight,
                textColor: NSColor(chrome.text),
                showsNativeChrome: false,
                font: .systemFont(ofSize: 15),
                onCommand: handleSearchCommand,
                focusRequest: focusRequest
            )
            .frame(maxWidth: .infinity)
            if !query.isEmpty {
                Button {
                    query = ""
                    focusRequest += 1
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(chrome.tertiary)
                }
                .buttonStyle(FamilyPlainButtonStyle())
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 18)
        .frame(height: SheetLayout.searchFieldHeight)
    }

    private var multiSelectBar: some View {
        HStack(spacing: Theme.Space.m) {
            Button {
                ticked = []
                focusRequest += 1
            } label: {
                Text(verbatim: String(format: String(localized: "%lld Selected · Clear"), ticked.count))
                    .font(Theme.Font.rowMeta)
                    .foregroundStyle(chrome.secondary)
            }
            .buttonStyle(FamilyPlainButtonStyle())
            .clickableCursor()
            Spacer()
            Button(String(format: forFiles ? String(localized: "Open %lld as Tabs") : String(localized: "Open %lld as Workspace"), ticked.count)) {
                openTicked()
            }
            .accessibilityIdentifier("hosts.connect")
            .buttonStyle(FamilyButtonStyle(kind: .primary))
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .overlay(alignment: .top) { chrome.hairline.frame(height: 1) }
    }

    private func hostRow(_ host: SSHHost) -> some View {
        let isHighlighted = highlighted == host.alias
        let isTicked = ticked.contains(host.alias)
        let isSelected = isHighlighted || isTicked
        let isActive = controlActiveState != .inactive
        let rowChrome = isTicked
            ? chrome.categoryRowChrome(isSelected: true, isActive: isActive)
            : chrome.sessionRowChrome(isSelected: isHighlighted, isActive: isActive)
        let selectedFill = isTicked ? chrome.categorySelection(isActive: isActive) : chrome.sessionSelection(isActive: isActive)
        let count = forFiles ? 0 : openCount(for: host.alias)
        let browsedDirectory = forFiles ? model.browsedDirectory(for: host.alias, in: window) : nil
        let isOpen = forFiles ? browsedDirectory != nil : count > 0
        let trailingText = (forFiles && isHighlighted && browsedDirectory?.isEmpty == false)
            ? browsedDirectory!
            : host.subtitle

        return HStack(spacing: 10) {
            Group {
                if isTicked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(chrome.selectionText)
                        .frame(width: 14, height: 14)
                        .background(chrome.accentFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                } else if isOpen {
                    Circle()
                        .fill(chrome.success)
                        .frame(width: 6, height: 6)
                } else {
                    Color.clear
                        .frame(width: 6, height: 6)
                }
            }
            .frame(width: 14, height: 14)

            highlight(host.alias, accent: rowChrome.accent)
                .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(rowChrome.text)
                .lineLimit(1)

            if count > 1 {
                Text(verbatim: "×\(count)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(chrome.tertiary)
                    .fixedSize()
            }

            Spacer(minLength: 12)

            if !trailingText.isEmpty {
                highlight(trailingText, accent: rowChrome.accent)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(rowChrome.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: SheetLayout.pickerRowHeight)
        .background(
            RowHighlight(isSelected: isSelected,
                         fill: isSelected ? selectedFill
                             : (hoveredAlias == host.alias ? chrome.hoverFill : .clear),
                         shape: RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous),
                         isKeyboardTarget: keyboardTarget == host.alias)
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("hosts.row." + host.alias)
        .accessibilityLabel(Text(verbatim: host.alias))
        .accessibilityValue(Text(verbatim: trailingText))
        .accessibilityAddTraits(isTicked || isHighlighted ? [.isButton, .isSelected] : [.isButton])
        .accessibilityAction {
            ticked = []
            highlighted = host.alias
            open([host.alias])
        }
        .clickableCursor()
        .onHover { hovering in
            if hovering { hoveredAlias = host.alias }
            else if hoveredAlias == host.alias { hoveredAlias = nil }
        }
        .onTapGesture(count: 2) {
            if !forFiles, NSEvent.modifierFlags.contains(.command),
               model.existingTerminal(for: host.alias, in: window) != nil {
                model.returnToExistingTerminal(for: host.alias, in: window)
            } else {
                open([host.alias])
            }
        }
        .onTapGesture {
            keyboardTarget = nil
            if NSEvent.modifierFlags.contains(.command) {
                toggleTick(host.alias)
                highlighted = host.alias
            } else {
                ticked = []
                highlighted = host.alias
            }
            focusRequest += 1
        }
    }

    private func highlight(_ value: String, accent: Color) -> Text {
        let words = trimmedQuery.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return Text(verbatim: value) }
        var label = AttributedString(value)
        for word in words {
            var searchStart = label.startIndex
            while searchStart < label.endIndex,
                  let range = label[searchStart...].range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) {
                label[range].foregroundColor = accent
                label[range].inlinePresentationIntent = .stronglyEmphasized
                searchStart = range.upperBound
            }
        }
        return Text(label)
    }

    private func handleSearchCommand(_ selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return true }
            if NSEvent.modifierFlags.contains(.command) {
                returnToExistingOrOpen()
            } else {
                openHighlighted()
            }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            window.hostPickerPresented = false
            return true
        default:
            return false
        }
    }

    private func toggleTick(_ alias: String) {
        if let index = ticked.firstIndex(of: alias) {
            ticked.remove(at: index)
        } else {
            ticked.append(alias)
        }
    }

    private func moveHighlight(_ delta: Int) {
        let aliases = orderedAliases
        guard !aliases.isEmpty else { return }
        guard let current = highlighted, let index = aliases.firstIndex(of: current) else {
            highlighted = delta > 0 ? aliases.first : aliases.last
            keyboardTarget = highlighted
            return
        }
        let next = (index + delta + aliases.count) % aliases.count
        highlighted = aliases[next]
        keyboardTarget = highlighted
    }

    /// ⌘⏎: multi-select opens as workspace/tabs; single open host returns to existing terminal; otherwise connects.
    private func returnToExistingOrOpen() {
        if ticked.count >= 2 {
            openTicked()
            return
        }
        guard let alias = ticked.first ?? highlighted ?? orderedAliases.first else { return }
        if !forFiles, model.existingTerminal(for: alias, in: window) != nil {
            model.returnToExistingTerminal(for: alias, in: window)
        } else {
            open([alias])
        }
    }

    /// ⏎: the ticked set when there are several, otherwise the highlighted host.
    private func openHighlighted() {
        if ticked.count >= 2 {
            openTicked()
            return
        }
        guard let alias = ticked.first ?? highlighted ?? orderedAliases.first else { return }
        open([alias])
    }

    private func openTicked() {
        let order = availableHosts.map(\.alias)
        let chosen = order.filter { ticked.contains($0) }
        guard !chosen.isEmpty else { return }
        open(chosen)
    }

    private func open(_ aliases: [String]) {
        if forFiles {
            model.openFilesTabs(hosts: aliases, in: window)
        } else {
            model.openHosts(aliases, in: window)
        }
    }
}
