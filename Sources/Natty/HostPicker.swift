import AppKit
import SwiftUI

/// Type to filter, ↑↓ to move, ⏎ to open. ⌘-click selects several hosts;
/// ⏎ then opens all of them as one workspace with independent panels. Hosts are grouped by the `config.d` file they came from.
/// Opened from the Files area, the chosen hosts become remote tabs there instead.
struct HostPicker: View {
    @Environment(\.windowChrome) private var chrome
    @Environment(\.workspaceGradientStyle) private var gradientStyle
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.accessibilityReduceMotion) private var isMotionReduced
    @Namespace private var hostSelection
    @State private var hasAppeared = false
    @ObservedObject var model: AppModel
    @ObservedObject var window: WindowState
    @State private var query = ""
    @State private var highlighted: String?
    /// Set only by ↑↓, so hovering never scrolls the list under the mouse.
    @State private var keyboardTarget: String?
    @State private var ticked: [String] = []
    @FocusState private var searchFocused: Bool

    /// Rows in display order: a header per source group, hosts underneath, config order inside a group.
    private struct Section: Identifiable {
        var id: String { title }
        var title: String
        var hosts: [SSHHost]
    }

    private var filtered: [SSHHost] {
        HostSearch.filter(model.hosts, query: query)
    }

    /// With a query, matches stay in score order under one flat list. Without one, the config
    /// groups are shown with their file names as headers.
    private var sections: [Section] {
        let hosts = filtered
        if !query.trimmingCharacters(in: .whitespaces).isEmpty {
            return [Section(title: "", hosts: hosts)]
        }
        var order: [String] = []
        var grouped: [String: [SSHHost]] = [:]
        for host in hosts {
            let key = host.source ?? ""
            if grouped[key] == nil {
                order.append(key)
            }
            grouped[key, default: []].append(host)
        }
        return order.map { Section(title: $0, hosts: grouped[$0] ?? []) }
    }

    /// One list entry: a group header or a host row.
    private enum PickerRow: Identifiable {
        case header(String)
        case host(SSHHost)

        var id: String {
            switch self {
            case .header(let title): return "header:\(title)"
            case .host(let host): return "host:\(host.alias)"
            }
        }
    }

    /// `sections` flattened into one list. A single `ForEach` keeps every row's identity stable
    /// when the search text turns the grouped list into a flat one; nested `ForEach`es reused row
    /// views across groups and some rows lost their highlight.
    private var rows: [PickerRow] {
        var rows: [PickerRow] = []
        for section in sections {
            if !section.title.isEmpty {
                rows.append(.header(section.title))
            }
            for host in section.hosts {
                rows.append(.host(host))
            }
        }
        return rows
    }

    private var orderedAliases: [String] {
        filtered.map(\.alias)
    }

    private var forFiles: Bool {
        window.hostPickerPurpose != .terminal
    }

    private var pickerTitle: String {
        switch window.hostPickerPurpose {
        case .terminal: return String(localized: "Servers")
        case .files: return String(localized: "Browse Server Files")
        }
    }

    private var openButtonTitle: String {
        switch window.hostPickerPurpose {
        case .terminal: return String(localized: "New Terminal")
        case .files: return String(localized: "Browse Files")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(pickerTitle)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(chrome.text)
                Spacer()
                Button { window.hostPickerPresented = false } label: {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .medium))
                }
                .buttonStyle(FamilyButtonStyle())
                .foregroundStyle(chrome.secondary)
                .help("Close")
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.top, Theme.Space.l)

            searchField
                .padding(Theme.Space.l)

            if model.configFailed {
                Text("Could not read SSH config.")
                    .font(Theme.Font.rowMeta)
                    .foregroundStyle(chrome.secondary)
                    .padding(.horizontal, Theme.Space.l + Theme.Space.m)
                    .padding(.top, Theme.Space.s)
                Text("Check SSH Config Access")
                    .font(Theme.Font.rowMeta)
                    .foregroundStyle(chrome.secondary)
                    .padding(.horizontal, Theme.Space.l + Theme.Space.m)
                    .padding(.top, Theme.Space.s)
                Spacer()
            } else if filtered.isEmpty {
                Group {
                    if model.hosts.isEmpty {
                        VStack(alignment: .leading, spacing: Theme.Space.s) {
                            Text("SSH config has no hosts to connect to.")
                        }
                    } else {
                        VStack(alignment: .leading, spacing: Theme.Space.s) {
                            Text("No matching hosts")
                            Button("Clear search") { query = "" }.buttonStyle(.borderless).clickableCursor()
                        }
                    }
                }
                .font(Theme.Font.rowMeta)
                .foregroundStyle(chrome.secondary)
                .padding(.horizontal, Theme.Space.l + Theme.Space.m)
                .padding(.top, Theme.Space.s)
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(rows) { row in
                                switch row {
                                case .header(let title):
                                    Text(title)
                                        .font(Theme.Font.sidebarSection)
                                        .foregroundStyle(chrome.secondary)
                                        .padding(.horizontal, Theme.Space.m)
                                        .padding(.top, Theme.Space.m)
                                        .padding(.bottom, Theme.Space.xs)
                                case .host(let host):
                                    hostRow(host)
                                }
                            }
                        }
                        .animation(isMotionReduced ? nil : Theme.Motion.glide(0.17), value: query)
                        .padding(.horizontal, Theme.Space.l)
                        .padding(.bottom, Theme.Space.l)
                    }
                    .onChange(of: keyboardTarget) { _, alias in
                        guard let alias else { return }
                        proxy.scrollTo("host:\(alias)", anchor: .center)
                    }
                }
            }
            HStack(spacing: Theme.Space.m) {
                if !forFiles, ticked.count < 2 {
                    Button("Return to Existing") {
                        if let alias = ticked.first ?? highlighted {
                            model.returnToExistingTerminal(for: alias, in: window)
                        }
                    }
                    .buttonStyle(FamilyButtonStyle(kind: .secondary))
                    .disabled((ticked.first ?? highlighted).flatMap { model.existingTerminal(for: $0, in: window) } == nil)
                }
                Spacer()
                if ticked.count >= 2 {
                    Button(String(format: forFiles ? String(localized: "Open %lld as Tabs") : String(localized: "Open %lld as Workspace"), ticked.count)) {
                        openTicked()
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(FamilyButtonStyle(kind: .primary))
                } else {
                    Button(openButtonTitle) { openHighlighted() }
                        .accessibilityIdentifier("hosts.connect")
                        .buttonStyle(FamilyButtonStyle(kind: .primary))
                        .disabled(highlighted == nil || model.configFailed)
                }
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.vertical, Theme.Space.m)
            .background(gradientStyle == .solid ? chrome.sidebarBackground : Color.clear)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(gradientStyle == .solid ? chrome.background : Color.clear)
        .opacity(hasAppeared || isMotionReduced ? 1 : 0.47)
        .scaleEffect(hasAppeared || isMotionReduced ? 1 : 0.988)
        .offset(y: hasAppeared || isMotionReduced ? 0 : -9)
        .animation(isMotionReduced ? nil : Theme.Motion.glide(0.215), value: hasAppeared)
        .onAppear {
            hasAppeared = true
            highlighted = orderedAliases.first
        }
    }

    /// Spotlight-style search at the top. Focus, ↑↓, ⏎ and filtering behave exactly as before.
    private var searchField: some View {
        HStack(spacing: Theme.Space.s) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14))
                .foregroundStyle(chrome.secondary)
            TextField("Search name, group or IP", text: $query)
                .accessibilityIdentifier("hosts.search")
                .textFieldStyle(.plain)
                .font(Theme.Font.body)
                .foregroundStyle(chrome.text)
                .focused($searchFocused)
                .onAppear { searchFocused = true }
                .onSubmit { openHighlighted() }
                .onKeyPress(.upArrow) {
                    moveHighlight(-1)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    moveHighlight(1)
                    return .handled
                }
                .onChange(of: query) { _, _ in
                    ticked = []
                    highlighted = orderedAliases.first
                }
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(chrome.secondary)
                }
                .buttonStyle(FamilyButtonStyle())
                .help("Clear search")
            }
        }
        .padding(.horizontal, Theme.Space.m)
        .frame(maxWidth: .infinity)
        .frame(height: SheetLayout.searchFieldHeight)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                .fill(chrome.gradientControlFill(for: gradientStyle, isFocused: searchFocused)
                      ?? (searchFocused ? chrome.sidebarBackground : chrome.elevated))
        )
        .familyFocusRing(searchFocused)
    }

    private func hostRow(_ host: SSHHost) -> some View {
        let isHighlighted = highlighted == host.alias
        let isTicked = ticked.contains(host.alias)
        let isSelected = isHighlighted || isTicked
        let isActive = controlActiveState != .inactive
        let rowChrome = isTicked
            ? chrome.categoryRowChrome(isSelected: true, isActive: isActive)
            : chrome.sessionRowChrome(isSelected: isHighlighted, isActive: isActive)
        let openCount = model.openSessionCount(alias: host.alias)
        let browsedDirectory = forFiles ? model.browsedDirectory(for: host.alias, in: window) : nil
        return HStack(spacing: Theme.Space.s) {
            Image(systemName: SidebarConnectionGroup.remote.symbol)
                .font(.system(size: 22))
                .foregroundStyle(isSelected ? rowChrome.accent : chrome.secondary)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(host.alias)
                    .font(Theme.Font.row.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(rowChrome.text)
                if !host.subtitle.isEmpty {
                    Text(host.subtitle)
                        .font(Theme.Font.rowMeta)
                        .foregroundStyle(rowChrome.secondary)
                        .lineLimit(1)
                }
                if let browsedDirectory, isHighlighted, !browsedDirectory.isEmpty {
                    Text(browsedDirectory)
                        .font(Theme.Font.rowMeta)
                        .foregroundStyle(rowChrome.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
            if forFiles ? browsedDirectory != nil : openCount > 0 {
                Text(forFiles ? String(localized: "Browsed") : (openCount == 1 ? String(localized: "Open") : String(format: String(localized: "Open ×%lld"), openCount)))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(chrome.auxiliaryRowChrome(isSelected: true, isActive: isActive).text)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: Theme.Radius.tag)
                            .fill(chrome.auxiliarySelection(isActive: isActive))
                    )
            }
        }
        .padding(.horizontal, Theme.Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minHeight: SheetLayout.pickerRowHeight)
        .padding(.vertical, Theme.Space.xs)
        .background(
            MovingSelection(namespace: hostSelection, isSelected: isHighlighted && !isTicked,
                            fill: rowFill(highlighted: isHighlighted, ticked: isTicked),
                            shape: RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous),
                            duration: 0.145)
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("hosts.row." + host.alias)
        .accessibilityLabel(Text(verbatim: host.alias))
        .accessibilityValue(Text(verbatim: host.subtitle))
        .accessibilityAddTraits(isTicked || isHighlighted ? [.isButton, .isSelected] : [.isButton])
        .accessibilityAction {
            ticked = []
            highlighted = host.alias
        }
        .clickableCursor()
        .onTapGesture(count: 2) { open([host.alias]) }
        .onTapGesture {
            if NSEvent.modifierFlags.contains(.command) {
                toggleTick(host.alias)
                highlighted = host.alias
            } else {
                ticked = []
                highlighted = host.alias
            }
        }
    }

    private func rowFill(highlighted: Bool, ticked: Bool) -> Color {
        if ticked {
            return chrome.categorySelection(isActive: controlActiveState != .inactive)
        }
        if highlighted {
            return chrome.sessionSelection(isActive: controlActiveState != .inactive)
        }
        return Color.clear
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
        var next = index + delta
        if next < 0 {
            next = aliases.count - 1
        } else if next >= aliases.count {
            next = 0
        }
        highlighted = aliases[next]
        keyboardTarget = highlighted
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
        let order = model.hosts.map(\.alias)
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
