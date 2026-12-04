import AppKit
import SwiftUI

/// 文件预览和改动对比共用等宽字体与行高。
enum PreviewCodeStyle {
    static let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
    static let lineHeight: CGFloat = 21.7
}

struct PreviewThemeStyle {
    let chrome: WindowChrome
    let syntaxColors: [NSColor]
    var background: NSColor { NSColor(chrome.background) }
    var foreground: NSColor { NSColor(chrome.text) }
    var bright: NSColor { foreground }
    var selection: NSColor { NSColor(chrome.selection) }
    var accent: NSColor { NSColor(chrome.accent) }
    var gutter: NSColor { NSColor(chrome.secondary) }
    var activeGutter: NSColor { accent.withAlphaComponent(0.10) }
    var activeLine: NSColor { accent.withAlphaComponent(0.06) }
    var hoverLine: NSColor { accent.withAlphaComponent(0.04) }
    var occurrence: NSColor { accent.withAlphaComponent(0.18) }
    var bracket: NSColor { accent.withAlphaComponent(0.25) }
    /// Built once per theme: a large file asks for these tens of thousands of times.
    private let scopeAttributes: [String: [NSAttributedString.Key: Any]]
    private let plainAttributes: [NSAttributedString.Key: Any]
    private static let italic = NSFontManager.shared.convert(PreviewCodeStyle.font, toHaveTrait: .italicFontMask)

    init(chrome: WindowChrome) {
        self.chrome = chrome
        let base = NSColor(chrome.background).usingColorSpace(.sRGB)!
        let background = RGBColor(red: base.redComponent, green: base.greenComponent, blue: base.blueComponent)
        let ink = NSColor(chrome.text).usingColorSpace(.sRGB)!
        let target = RGBColor(red: ink.redComponent, green: ink.greenComponent, blue: ink.blueComponent)
        let colors = (chrome.syntaxPalette ?? AppTheme.colors(isDark: chrome.isDark).ansi).map {
            NSColor(RGBColor.ensureContrast(RGBColor(ghosttyHex: $0)!, against: background,
                                           toward: target, minimum: 4.5).color)
        }
        syntaxColors = colors
        let comment: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor(chrome.secondary), .font: PreviewThemeStyle.italic]
        var scopes = ["comment": comment, "quote": comment]
        for (roots, color) in [(["keyword", "selector-tag", "literal", "deletion"], colors[1]),
                               (["section", "attribute", "attr", "built_in", "type"], colors[4]),
                               (["string", "title", "name"], colors[3]), (["number", "meta"], colors[5]),
                               (["addition"], colors[2])] {
            for root in roots { scopes[root] = [.foregroundColor: color] }
        }
        scopeAttributes = scopes
        plainAttributes = [.foregroundColor: NSColor(chrome.text)]
    }

    func attributes(for scope: String) -> [NSAttributedString.Key: Any] {
        let root = String(scope[..<(scope.firstIndex(of: ".") ?? scope.endIndex)])
        return scopeAttributes[root] ?? plainAttributes
    }
}

struct NativeTextPreview: NSViewRepresentable {
    @Environment(\.windowChrome) private var chrome
    let text: String
    let path: String
    let findRequest: Int
    var onClose: () -> Void

    final class Coordinator {
        var text: String?, path: String?, findRequest = 0
        var highlighting: Task<Void, Never>?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PreviewCodeContainer {
        let container = PreviewCodeContainer()
        container.code.onClose = onClose
        return container
    }

    func updateNSView(_ container: PreviewCodeContainer, context: Context) {
        let view = container.code
        view.applySyntaxPalette(chrome.syntaxPalette)
        view.onClose = onClose
        if context.coordinator.text != text || context.coordinator.path != path {
            context.coordinator.text = text
            context.coordinator.path = path
            context.coordinator.highlighting?.cancel()
            view.load(text)
            context.coordinator.highlighting = Task { @MainActor [weak view] in
                let tokens = await PreviewSyntax.shared.tokens(in: text, path: path)
                guard !Task.isCancelled, !tokens.isEmpty, let view, view.string == text else { return }
                view.apply(tokens: tokens)
            }
        }
        if context.coordinator.findRequest != findRequest {
            context.coordinator.findRequest = findRequest
            let item = NSMenuItem()
            item.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
            view.performFindPanelAction(item)
        }
    }

    static func dismantleNSView(_ view: PreviewCodeContainer, coordinator: Coordinator) { coordinator.highlighting?.cancel() }
}

/// Keep the gutter outside the scroll view. NSRulerView can float over text in a
/// full-size-content native window; explicit sibling frames prevent any overlap.
final class PreviewCodeContainer: NSView {
    let scroll = PreviewCodeScrollView()
    let code = PreviewTextView()
    private let gutter: PreviewLineGutter
    override var isFlipped: Bool { true }

    init() {
        gutter = PreviewLineGutter(textView: code, scrollView: scroll)
        super.init(frame: .zero)
        clipsToBounds = true
        appearance = SystemTheme.appearance(isDark: code.style.chrome.isDark)
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.findBarPosition = .aboveContent
        scroll.drawsBackground = true
        scroll.backgroundColor = code.style.background
        scroll.clipsToBounds = true
        scroll.documentView = code
        code.lineGutter = gutter
        addSubview(gutter)
        addSubview(scroll)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        code.style.background.setFill()
        dirtyRect.fill()
    }

    override func layout() {
        super.layout()
        let width = max(42, CGFloat(String(code.index.lineStarts.count).count) * 8.5 + 20)
        let origin = scroll.contentView.bounds.origin
        gutter.frame = NSRect(x: 0, y: 0, width: width, height: bounds.height)
        scroll.frame = NSRect(x: width, y: 0, width: max(0, bounds.width - width), height: bounds.height)
        scroll.tile()
        scroll.contentView.scroll(to: origin)
        scroll.reflectScrolledClipView(scroll.contentView)
        gutter.needsDisplay = true
    }
}

final class PreviewCodeScrollView: NSScrollView {
    override var findBarView: NSView? {
        didSet {
            if let findBarView { PreviewCodeScrollView.updateFindNavigation(in: findBarView) }
        }
    }

    private static func updateFindNavigation(in view: NSView) {
        // 只替换原生查找控件的图标，保留 AppKit 的操作、提示和布局。
        if let control = view as? NSSegmentedControl {
            for segment in 0..<control.segmentCount {
                let symbol: String
                switch control.tag(forSegment: segment) {
                case NSTextFinder.Action.previousMatch.rawValue: symbol = "chevron.up"
                case NSTextFinder.Action.nextMatch.rawValue: symbol = "chevron.down"
                default: continue
                }
                control.setImage(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), forSegment: segment)
            }
        }
        for child in view.subviews { PreviewCodeScrollView.updateFindNavigation(in: child) }
    }
}

/// TextKit keeps native copy, find, Unicode selection and keyboard navigation.
final class PreviewTextView: NSTextView, NSTextViewDelegate, NSLayoutManagerDelegate {
    override func menu(for event: NSEvent) -> NSMenu? {
        if let menu = super.menu(for: event) {
            FamilyMenuPresenter.shared.show(menu, with: event, for: self)
        }
        return nil
    }

    var onClose: (() -> Void)?
    weak var lineGutter: PreviewLineGutter?
    private(set) var index = PreviewTextIndex("")
    private(set) var occurrenceRanges: [NSRange] = []
    private(set) var matchedBrackets: [NSRange] = []
    private(set) var activeLine = 0
    private var hoveredLine: Int?
    private var hoverTracking: NSTrackingArea?
    private var replacingText = false
    private var syntaxTokens: [PreviewSyntaxToken] = []
    private var occurrenceSearch: Task<Void, Never>?
    private static let paragraph: NSParagraphStyle = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = PreviewCodeStyle.lineHeight
        paragraph.maximumLineHeight = PreviewCodeStyle.lineHeight
        paragraph.tabStops = []
        paragraph.defaultTabInterval = ("  " as NSString).size(withAttributes: [.font: PreviewCodeStyle.font]).width
        return paragraph
    }()
    private static let readingChrome: WindowChrome = {
        var chrome = WindowChrome(isDark: true)
        chrome.background = .black
        return chrome
    }()
    private(set) var style = PreviewThemeStyle(chrome: PreviewTextView.readingChrome)

    init() {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        layout.allowsNonContiguousLayout = true
        layout.delegate = self
        delegate = self
        isEditable = false
        isSelectable = true
        isRichText = false
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        isVerticallyResizable = true
        isHorizontallyResizable = true
        autoresizingMask = [.width]
        container.widthTracksTextView = false
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textContainerInset = NSSize(width: 10, height: 10)
        appearance = SystemTheme.appearance(isDark: style.chrome.isDark)
        drawsBackground = true
        backgroundColor = style.background
        textColor = style.foreground
        font = PreviewCodeStyle.font
        insertionPointColor = style.bright
        selectedTextAttributes = [.backgroundColor: style.selection, .foregroundColor: style.bright]
        setAccessibilityIdentifier("files.preview.code")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        FocusedTerminal.shared.refreshSoon()
        return result
    }
    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        FocusedTerminal.shared.refreshSoon()
        return result
    }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
                       lineFragmentUsedRect: UnsafeMutablePointer<NSRect>, baselineOffset: UnsafeMutablePointer<CGFloat>,
                       in textContainer: NSTextContainer, forGlyphRange glyphRange: NSRange) -> Bool {
        // 固定行高多出的留白上下均分；直接调整 TextKit 基线，让选区与光标一同对齐。
        let font = PreviewCodeStyle.font
        baselineOffset.pointee = (lineFragmentRect.pointee.height + font.ascender + font.descender) / 2
        return true
    }

    func applySyntaxPalette(_ palette: [String]?) {
        guard style.chrome.syntaxPalette != palette else { return }
        var chrome = PreviewTextView.readingChrome
        chrome.syntaxPalette = palette
        style = PreviewThemeStyle(chrome: chrome)
        paint(syntaxTokens, resetting: true)
    }

    func load(_ text: String) {
        occurrenceRanges = []; matchedBrackets = []; hoveredLine = nil
        replacingText = true
        textStorage?.setAttributedString(NSAttributedString(string: text, attributes: [
            .foregroundColor: style.foreground, .font: PreviewCodeStyle.font, .paragraphStyle: PreviewTextView.paragraph]))
        replacingText = false
        syntaxTokens = []
        index = PreviewTextIndex(text)
        paint([], resetting: false)
        sizeToFit()
        enclosingScrollView?.contentView.scroll(to: .zero)
        if let scroll = enclosingScrollView { scroll.reflectScrolledClipView(scroll.contentView) }
    }

    /// `load` already set the plain colors; only a repaint has earlier token colors to clear.
    func apply(tokens: [PreviewSyntaxToken]) {
        let isPainted = !syntaxTokens.isEmpty
        syntaxTokens = tokens
        index = PreviewTextIndex(index.text as String, tokens: tokens)
        paint(tokens, resetting: isPainted)
    }

    private func paint(_ tokens: [PreviewSyntaxToken], resetting: Bool) {
        guard let storage = textStorage else { return }
        let selection = selectedRanges
        let scrollOrigin = enclosingScrollView?.contentView.bounds.origin
        storage.beginEditing()
        if resetting {
            storage.addAttributes([.foregroundColor: style.foreground, .font: PreviewCodeStyle.font],
                                  range: NSRange(location: 0, length: storage.length))
        }
        for token in tokens { storage.addAttributes(style.attributes(for: token.scope), range: token.range) }
        storage.endEditing()
        if selectedRanges != selection { selectedRanges = selection }
        refreshHighlights()
        lineGutter?.superview?.needsLayout = true
        lineGutter?.superview?.layoutSubtreeIfNeeded()
        if let scroll = enclosingScrollView, let scrollOrigin {
            scroll.tile()
            scroll.contentView.scroll(to: scrollOrigin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    func textViewDidChangeSelection(_ notification: Notification) { refreshHighlights() }

    private func refreshHighlights() {
        guard !replacingText, let layoutManager else { return }
        for range in occurrenceRanges + matchedBrackets where NSMaxRange(range) <= (string as NSString).length {
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
        }
        let selection = selectedRange()
        activeLine = index.line(at: selection.location)
        occurrenceRanges = []
        matchedBrackets = selection.length == 0 ? index.matchingBrackets(at: selection.location) : []
        decorate()
        // 同名符号要扫全文，光标停下后再标，按住方向键时不卡。
        occurrenceSearch?.cancel()
        occurrenceSearch = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard let self, !Task.isCancelled else { return }
            occurrenceRanges = index.occurrences(for: selection)
            decorate()
        }
    }

    private func decorate() {
        guard let layoutManager else { return }
        for range in occurrenceRanges { layoutManager.addTemporaryAttribute(.backgroundColor, value: style.occurrence, forCharacterRange: range) }
        for range in matchedBrackets { layoutManager.addTemporaryAttribute(.backgroundColor, value: style.bracket, forCharacterRange: range) }
        needsDisplay = true
        lineGutter?.needsDisplay = true
    }

    func lineRect(_ line: Int) -> NSRect? {
        guard index.lineStarts.indices.contains(line), let layoutManager, let textContainer else { return nil }
        let position = index.lineStarts[line]
        let length = index.text.length
        let rect: NSRect
        if position == length {
            // 末尾空行没有字符，靠布局最后一个字符生成它的行片段。
            if length > 0 { layoutManager.ensureLayout(forCharacterRange: NSRange(location: length - 1, length: 1)) }
            else { layoutManager.ensureLayout(for: textContainer) }
            rect = layoutManager.extraLineFragmentRect
        } else {
            let end = line + 1 < index.lineStarts.count ? index.lineStarts[line + 1] : length
            layoutManager.ensureLayout(forCharacterRange: NSRange(location: position, length: end - position))
            let glyph = layoutManager.glyphIndexForCharacter(at: position)
            rect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        }
        return NSRect(x: visibleRect.minX, y: rect.minY + textContainerOrigin.y,
                      width: visibleRect.width, height: max(rect.height, PreviewCodeStyle.lineHeight))
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        if let hoveredLine, hoveredLine != activeLine, let line = lineRect(hoveredLine), line.intersects(rect) {
            style.hoverLine.setFill(); line.fill()
        }
        if let line = lineRect(activeLine), line.intersects(rect) {
            style.activeLine.setFill(); line.fill()
        }
    }

    override var shouldDrawInsertionPoint: Bool { window?.firstResponder === self && window?.isKeyWindow == true }

    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {
        super.drawInsertionPoint(in: NSRect(x: rect.minX, y: rect.minY, width: 2, height: rect.height),
                                 color: style.bright, turnedOn: flag)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverTracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let line = index.line(at: characterIndexForInsertion(at: point))
        guard line != hoveredLine else { return }
        for changed in [hoveredLine, line].compactMap({ $0 }) {
            if let rect = lineRect(changed) { setNeedsDisplay(rect) }
        }
        hoveredLine = line
    }

    override func mouseExited(with event: NSEvent) {
        if let hoveredLine, let rect = lineRect(hoveredLine) { setNeedsDisplay(rect) }
        hoveredLine = nil
    }

    override func cancelOperation(_ sender: Any?) {
        if enclosingScrollView?.isFindBarVisible == true { enclosingScrollView?.isFindBarVisible = false }
        else { onClose?() }
    }
}

final class PreviewLineGutter: NSView {
    private weak var textView: PreviewTextView?
    override var isFlipped: Bool { true }
    init(textView: PreviewTextView, scrollView: NSScrollView) {
        self.textView = textView
        super.init(frame: .zero)
        setAccessibilityElement(false)
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { NotificationCenter.default.removeObserver(self) }
    @objc private func scrolled() { needsDisplay = true }

    override func draw(_ rect: NSRect) {
        guard let view = textView else { return }
        let first = view.index.line(at: view.characterIndexForInsertion(at: view.visibleRect.origin))
        for line in first..<view.index.lineStarts.count {
            guard let source = view.lineRect(line) else { continue }
            let row = convert(source, from: view)
            if row.minY > rect.maxY { break }
            if row.maxY < rect.minY { continue }
            let active = line == view.activeLine
            if active {
                view.style.activeGutter.setFill()
                NSRect(x: 0, y: row.minY, width: bounds.width, height: row.height).fill()
            }
            let label = String(line + 1) as NSString
            let attributes: [NSAttributedString.Key: Any] = [.font: PreviewCodeStyle.font,
                                                             .foregroundColor: active ? view.style.bright : view.style.gutter]
            let size = label.size(withAttributes: attributes)
            label.draw(at: NSPoint(x: bounds.width - size.width - 10, y: row.minY + (row.height - size.height) / 2), withAttributes: attributes)
        }
    }
}
