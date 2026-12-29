import AppKit
import SwiftUI

/// Command text must reach argv byte-for-byte. The controls below own their editors;
/// disabling macOS prose substitutions never changes the user's shared field editor.
final class CommandLiteralTextView: NSTextView {
    private var ownedStorage: NSTextStorage?
    var onFocusChange: ((Bool) -> Void)?

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer? = nil) {
        let resolvedContainer: NSTextContainer
        if let container {
            resolvedContainer = container
        } else {
            let storage = NSTextStorage()
            let manager = NSLayoutManager()
            resolvedContainer = NSTextContainer(size: NSSize(width: max(frameRect.width, 1), height: CGFloat.greatestFiniteMagnitude))
            storage.addLayoutManager(manager)
            manager.addTextContainer(resolvedContainer)
            ownedStorage = storage
        }
        super.init(frame: frameRect, textContainer: resolvedContainer)
        configureLiteralInput()
        allowsUndo = true
        font = .monospacedSystemFont(ofSize: 14, weight: .regular)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configureLiteralInput() {
        isRichText = false
        importsGraphics = false
        smartInsertDeleteEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticTextCompletionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        enabledTextCheckingTypes = 0
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        configureLiteralInput()
        if accepted, let onFocusChange { DispatchQueue.main.async { onFocusChange(true) } }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted, let onFocusChange { DispatchQueue.main.async { onFocusChange(false) } }
        return accepted
    }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        configureLiteralInput()
        let plain = (insertString as? NSAttributedString)?.string ?? insertString
        super.insertText(plain, replacementRange: replacementRange)
    }

    func updateFromModel(_ text: String) {
        guard string != text, !hasMarkedText() else { return }
        let ranges = selectedRanges
        string = text
        restoreSelection(ranges)
    }

    func restoreSelection(_ ranges: [NSValue]) {
        let count = (string as NSString).length
        selectedRanges = ranges.map {
            let range = $0.rangeValue
            let location = min(range.location, count)
            return NSValue(range: NSRange(location: location, length: min(range.length, count - location)))
        }
    }
}

struct CommandLiteralEditor: NSViewRepresentable {
    @Binding var text: String
    @Environment(\.isEnabled) private var isEnabled
    var textColor: NSColor
    var backgroundColor: NSColor
    var identifier: String
    var editor: CommandLiteralTextView? = nil
    var isReadOnly = false
    var fontSize: CGFloat = 13.5
    var syntaxPalette: QuickCommandCodePalette? = nil
    var onFocusChange: ((Bool) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, fontSize: fontSize, syntaxPalette: syntaxPalette) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let editor = editor ?? CommandLiteralTextView(frame: .zero)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.minSize = .zero
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainerInset = NSSize(width: 6, height: 6)
        editor.delegate = context.coordinator
        editor.string = text
        editor.setAccessibilityIdentifier(identifier)
        scroll.documentView = editor
        updateNSView(scroll, context: context)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.text = $text
        context.coordinator.fontSize = fontSize
        context.coordinator.syntaxPalette = syntaxPalette
        guard let editor = scroll.documentView as? CommandLiteralTextView else { return }
        editor.isEditable = isEnabled && !isReadOnly
        editor.onFocusChange = onFocusChange
        editor.updateFromModel(text)
        editor.textColor = textColor
        editor.insertionPointColor = textColor
        editor.backgroundColor = backgroundColor
        editor.drawsBackground = backgroundColor.alphaComponent > 0
        scroll.backgroundColor = backgroundColor
        scroll.drawsBackground = backgroundColor.alphaComponent > 0
        if let palette = syntaxPalette {
            Self.applySyntaxHighlighting(to: editor, palette: palette, fontSize: fontSize)
        }
    }

    static func applySyntaxHighlighting(to editor: NSTextView, palette: QuickCommandCodePalette, fontSize: CGFloat) {
        guard !editor.hasMarkedText(), let storage = editor.textStorage else { return }
        let content = editor.string
        let baseFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let mediumFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .medium)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        let plainColor = NSColor(palette.plain)

        editor.typingAttributes = [
            .font: baseFont,
            .foregroundColor: plainColor,
            .paragraphStyle: paragraph,
        ]

        let fullRange = NSRange(location: 0, length: (content as NSString).length)
        storage.beginEditing()
        storage.setAttributes([
            .font: baseFont,
            .foregroundColor: plainColor,
            .paragraphStyle: paragraph,
        ], range: fullRange)

        if content.utf8.count <= QuickCommandLexer.highlightByteLimit {
            let nsContent = content as NSString
            var lineStart = 0
            while lineStart < nsContent.length {
                let lineRange = nsContent.lineRange(for: NSRange(location: lineStart, length: 0))
                let lineText = nsContent.substring(with: lineRange)
                let trimmedLine: String
                if lineText.hasSuffix("\r\n") {
                    trimmedLine = String(lineText.dropLast(2))
                } else if lineText.hasSuffix("\n") || lineText.hasSuffix("\r") {
                    trimmedLine = String(lineText.dropLast())
                } else {
                    trimmedLine = lineText
                }
                var offset = lineRange.location
                for token in QuickCommandLexer.tokenizeLine(trimmedLine) {
                    let length = (token.text as NSString).length
                    if length > 0, offset + length <= nsContent.length {
                        let range = NSRange(location: offset, length: length)
                        let color = NSColor(palette.color(for: token.role))
                        let font = (token.role == .command || token.role == .flagValue) ? mediumFont : baseFont
                        storage.addAttributes([
                            .foregroundColor: color,
                            .font: font,
                        ], range: range)
                    }
                    offset += length
                }
                lineStart = NSMaxRange(lineRange)
            }
        }
        storage.endEditing()
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var fontSize: CGFloat
        var syntaxPalette: QuickCommandCodePalette?
        init(text: Binding<String>, fontSize: CGFloat, syntaxPalette: QuickCommandCodePalette?) {
            self.text = text
            self.fontSize = fontSize
            self.syntaxPalette = syntaxPalette
        }
        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, !editor.hasMarkedText() else { return }
            text.wrappedValue = editor.string
            if let palette = syntaxPalette {
                CommandLiteralEditor.applySyntaxHighlighting(to: editor, palette: palette, fontSize: fontSize)
            }
        }
    }
}

final class CommandLiteralTextField: NSTextField {
    override init(frame: NSRect) {
        super.init(frame: frame)
        cell = CommandLiteralFieldCell(textCell: "")
        isBezeled = true
        bezelStyle = .roundedBezel
        isEditable = true
        isSelectable = true
        drawsBackground = true
        focusRingType = .default
        font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        usesSingleLineMode = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func updateFromModel(_ text: String) {
        guard stringValue != text else { return }
        let editor = currentEditor() as? CommandLiteralTextView
        guard editor?.hasMarkedText() != true else { return }
        let ranges = editor?.selectedRanges
        stringValue = text
        if let editor {
            editor.string = text
            if let ranges { editor.restoreSelection(ranges) }
        }
    }
}

private final class CommandLiteralFieldCell: NSTextFieldCell {
    private let literalEditor = CommandLiteralTextView(frame: .zero)

    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        literalEditor.isFieldEditor = true
        literalEditor.configureLiteralInput()
        return literalEditor
    }


}

extension NSTextField {
    func applyInputColors(text: NSColor, background: NSColor) {
        // 圆角边框会自行绘制底色；无边框透明模式下由外层统一绘制圆角底色与焦点态，避免出现贴字方的系统蓝框。
        let isOpaqueField = background.alphaComponent > 0
        if isBezeled != isOpaqueField { isBezeled = isOpaqueField }
        focusRingType = isOpaqueField ? .default : .none
        textColor = text
        backgroundColor = background
        drawsBackground = isOpaqueField
        if let editor = currentEditor() as? NSTextView {
            editor.textColor = text
            editor.insertionPointColor = text
            editor.backgroundColor = background
            editor.drawsBackground = isOpaqueField
        }
    }
}

struct CommandLiteralField: NSViewRepresentable {
    @Binding var text: String
    @Environment(\.isEnabled) private var isEnabled
    var placeholder: String
    var textColor: NSColor
    var backgroundColor: NSColor
    var identifier: String
    var font: NSFont = .monospacedSystemFont(ofSize: 14, weight: .regular)
    var fillsProposedHeight = false
    var onFocusChange: ((Bool) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, onFocusChange: onFocusChange) }

    func makeNSView(context: Context) -> CommandLiteralTextField {
        let field = CommandLiteralTextField(frame: .zero)
        field.delegate = context.coordinator
        field.setAccessibilityIdentifier(identifier)
        updateNSView(field, context: context)
        return field
    }

    func updateNSView(_ field: CommandLiteralTextField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.onFocusChange = onFocusChange
        field.isEnabled = isEnabled
        field.updateFromModel(text)
        field.placeholderString = placeholder
        field.applyInputColors(text: textColor, background: backgroundColor)
        field.font = font
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: CommandLiteralTextField, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width, height: nsView.intrinsicContentSize.height)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        var onFocusChange: ((Bool) -> Void)?
        init(text: Binding<String>, onFocusChange: ((Bool) -> Void)?) {
            self.text = text
            self.onFocusChange = onFocusChange
        }
        func controlTextDidBeginEditing(_ notification: Notification) {
            onFocusChange?(true)
        }
        func controlTextDidEndEditing(_ notification: Notification) {
            onFocusChange?(false)
        }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            text.wrappedValue = field.stringValue
        }
    }
}

/// 系统搜索框，查询变化立即同步到列表。
final class FocusAwareSearchField: NSSearchField {
    var onFocusChange: ((Bool) -> Void)?
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted, let onFocusChange { DispatchQueue.main.async { onFocusChange(true) } }
        return accepted
    }
}

struct NativeSearchField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var identifier: String
    var onMoveSelection: ((Int) -> Void)?
    var textColor: NSColor = .labelColor
    var backgroundColor: NSColor = .textBackgroundColor
    var showsNativeChrome = true
    var font: NSFont = .systemFont(ofSize: 13)
    var onFocusChange: ((Bool) -> Void)? = nil
    var onCommand: ((Selector) -> Bool)? = nil
    var focusRequest: Int? = nil
    @Environment(\.isEnabled) private var isEnabled
    func makeCoordinator() -> Coordinator { Coordinator(text: $text, onFocusChange: onFocusChange) }
    func makeNSView(context: Context) -> FocusAwareSearchField {
        let field = FocusAwareSearchField()
        field.sendsSearchStringImmediately = true
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        field.setAccessibilityIdentifier(identifier)
        return field
    }
    func updateNSView(_ field: FocusAwareSearchField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.onMoveSelection = onMoveSelection
        context.coordinator.onCommand = onCommand
        if let focusRequest, context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            DispatchQueue.main.async { [weak field] in
                guard let field, let window = field.window, window.isKeyWindow, field.currentEditor() == nil else { return }
                window.makeFirstResponder(field)
            }
        }
        context.coordinator.onFocusChange = onFocusChange
        field.onFocusChange = onFocusChange
        if field.stringValue != text, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            field.stringValue = text
        }
        field.placeholderString = placeholder
        field.font = font
        field.isEnabled = isEnabled
        if !showsNativeChrome {
            if let cell = field.cell as? NSSearchFieldCell {
                cell.searchButtonCell = nil
                cell.cancelButtonCell = nil
            }
            field.applyInputColors(text: textColor, background: .clear)
        } else {
            field.applyInputColors(text: textColor, background: backgroundColor)
        }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: FocusAwareSearchField, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width, height: nsView.intrinsicContentSize.height)
    }
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        var onMoveSelection: ((Int) -> Void)?
        var onCommand: ((Selector) -> Bool)?
        var focusRequest: Int?
        var onFocusChange: ((Bool) -> Void)?
        init(text: Binding<String>, onFocusChange: ((Bool) -> Void)?) {
            self.text = text
            self.onFocusChange = onFocusChange
        }
        func controlTextDidBeginEditing(_ notification: Notification) {
            onFocusChange?(true)
        }
        func controlTextDidEndEditing(_ notification: Notification) {
            onFocusChange?(false)
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            if onCommand?(commandSelector) == true { return true }
            guard let onMoveSelection else { return false }
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)): onMoveSelection(-1)
            case #selector(NSResponder.moveDown(_:)): onMoveSelection(1)
            default: return false
            }
            return true
        }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField,
                  (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            text.wrappedValue = field.stringValue
        }
    }
}
