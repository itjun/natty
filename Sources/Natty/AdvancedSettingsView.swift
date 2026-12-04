import AppKit
import SwiftUI

/// Settings → Advanced: custom Ghostty snippet and the config currently running.
struct AdvancedSettingsPage: View {
    var isActive = true
    @Environment(\.windowChrome) private var chrome
    @ObservedObject private var diagnostics = TerminalConfigDiagnostics.shared
    @State private var snippetDraft = ""
    @State private var storedSnippet = ""
    @State private var showsRenderedConfig = false
    @State private var renderedConfig = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xl) {
            snippetCard
            renderedConfigCard
        }
        .onAppear {
            reloadState()
            snippetDraft = storedSnippet
        }
    }

    private func reloadState() {
        storedSnippet = TerminalSettings.load().customConfig
        renderedConfig = AdvancedSettingsPage.appGeneratedConfig()
    }

    /// Only the lines the app writes. The engine's full text starts with the package's built-in defaults
    /// (such as `font-thicken = true`), which every page overrides further down and would only mislead here.
    private static func appGeneratedConfig() -> String {
        GhosttyRuntime.controller.terminalConfiguration.rendered
    }

    // MARK: Snippet

    private var snippetCard: some View {
        SettingsCard("Custom Configuration Snippet") {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                Text("One Ghostty setting per line, as key = value. Settings that have their own control are changed on their page.")
                    .font(Theme.Font.body)
                    .foregroundStyle(chrome.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                TextEditor(text: $snippetDraft)
                    .scrollIndicators(.never)
                    .accessibilityLabel(Text("Custom Configuration Snippet"))
                    .accessibilityIdentifier("settings.advanced.snippet")
                    .font(Theme.Font.paneTitle)
                    .foregroundStyle(chrome.text)
                    .autocorrectionDisabled()
                    .scrollContentBackground(.hidden)
                    .padding(Theme.Space.xs)
                    .frame(height: SettingsLayout.customConfigEditorHeight)
                    .background(
                        RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                            .fill(chrome.background)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                            .stroke(chrome.hairline, lineWidth: 1)
                    )
                HStack(spacing: Theme.Space.m) {
                    snippetDiagnostics
                    Spacer(minLength: Theme.Space.s)
                    Button("Apply") {
                        applySnippet()
                    }
                    .clickableCursor().disabled(snippetDraft == storedSnippet)
                }
            }
        }
    }

    private func applySnippet() {
        var settings = TerminalSettings.load()
        settings.customConfig = snippetDraft
        settings.save()
        GhosttyRuntime.applyTerminalSettings()
        reloadState()
    }

    private var snippetDiagnostics: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            let clean = diagnostics.skippedLines.isEmpty
                && diagnostics.invalidLines.isEmpty
                && diagnostics.rejectedLines.isEmpty
                && diagnostics.engineIssue == nil
            if clean {
                Label("Configuration OK", systemImage: "checkmark.circle")
                    .foregroundStyle(chrome.success)
            }
            ForEach(diagnostics.skippedLines, id: \.self) { line in
                Text(String(format: String(localized: "Skipped, managed by the app: %@"), line))
                    .foregroundStyle(chrome.warning)
            }
            ForEach(diagnostics.invalidLines, id: \.self) { line in
                Text(String(format: String(localized: "Invalid line, needs key = value: %@"), line))
                    .foregroundStyle(chrome.danger)
            }
            ForEach(diagnostics.rejectedLines, id: \.self) { rejection in
                Text(String(format: String(localized: "Left out, Ghostty rejected it: %@ (%@)"), rejection.line, rejection.issue))
                    .foregroundStyle(chrome.danger)
                    .textSelection(.enabled)
            }
            if let issue = diagnostics.engineIssue {
                Text(String(format: String(localized: "Ghostty rejected the configuration: %@"), issue))
                    .foregroundStyle(chrome.danger)
                    .textSelection(.enabled)
            }
        }
        .font(Theme.Font.rowMeta)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Rendered config

    private var renderedConfigCard: some View {
        SettingsCard("Current Configuration") {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                Text("What Ghostty is running with: settings from every page, then the custom snippet. Theme colors are applied separately.")
                    .font(Theme.Font.body)
                    .foregroundStyle(chrome.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if showsRenderedConfig {
                    ScrollView(showsIndicators: false) {
                        Text(verbatim: renderedConfig)
                            .font(Theme.Font.paneTitle)
                            .foregroundStyle(chrome.text)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(Theme.Space.s)
                    }
                    .frame(height: SettingsLayout.renderedConfigHeight)
                    .background(
                        RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                            .fill(chrome.background)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                            .stroke(chrome.hairline, lineWidth: 1)
                    )
                }
            }
        } accessory: {
            Button {
                if !showsRenderedConfig {
                    renderedConfig = AdvancedSettingsPage.appGeneratedConfig()
                }
                showsRenderedConfig.toggle()
            } label: {
                if showsRenderedConfig {
                    Label("Hide", systemImage: "chevron.up")
                } else {
                    Label("Show", systemImage: "chevron.down")
                }
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(chrome.accent)
            .buttonStyle(FamilyButtonStyle())
        }
    }
}
