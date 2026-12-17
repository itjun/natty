import SwiftUI

/// 系统控件负责绘制、键盘操作和辅助功能。
struct FamilyToggleStyle: ToggleStyle {
    var checkbox = false
    var showsLabel = true

    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        if checkbox {
            nativeToggle(configuration).toggleStyle(.checkbox).clickableCursor()
        } else {
            nativeToggle(configuration).toggleStyle(.switch).clickableCursor()
        }
    }

    @ViewBuilder private func nativeToggle(_ configuration: Configuration) -> some View {
        if showsLabel { Toggle(configuration) }
        else { Toggle(configuration).labelsHidden() }
    }
}

struct FamilySegments<Value: Hashable>: View {
    @Binding var value: Value
    var options: [(Value, String)]
    var isFullWidth = false

    var body: some View {
        if isFullWidth {
            FamilyNativeSegments(value: $value, options: options).clickableCursor()
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Picker(selection: $value) {
                ForEach(options, id: \.0) { item in
                    Text(verbatim: item.1).tag(item.0)
                }
            } label: { EmptyView() }
            .labelsHidden()
            .pickerStyle(.segmented).clickableCursor()
        }
    }
}

private struct FamilyNativeSegments<Value: Hashable>: NSViewRepresentable {
    @Binding var value: Value
    var options: [(Value, String)]
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl()
        control.trackingMode = .selectOne
        control.segmentDistribution = .fillEqually
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.target = context.coordinator
        control.action = #selector(Coordinator.changed(_:))
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.parent = self
        control.segmentCount = options.count
        for (index, option) in options.enumerated() { control.setLabel(option.1, forSegment: index) }
        control.selectedSegment = options.firstIndex { $0.0 == value } ?? -1
        control.isEnabled = isEnabled
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    final class Coordinator: NSObject {
        var parent: FamilyNativeSegments
        init(_ parent: FamilyNativeSegments) { self.parent = parent }
        @objc func changed(_ control: NSSegmentedControl) {
            guard parent.options.indices.contains(control.selectedSegment) else { return }
            parent.value = parent.options[control.selectedSegment].0
        }
    }
}

/// A plain native slider supplies tracking and keyboard/VoiceOver, while its cell draws the
/// same 4px rail and 16px thumb in every app appearance.
struct FamilySlider: NSViewRepresentable {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double = 0
    var onEditingChanged: (Bool) -> Void = { _ in }
    @Environment(\.isEnabled) private var enabled
    @Environment(\.windowChrome) private var chrome
    @Environment(\.settingsControlTitle) private var settingsControlTitle
    func makeNSView(context: Context) -> FamilySliderControl {
        let slider = FamilySliderControl()
        slider.cell = FamilySliderCell()
        slider.target = context.coordinator
        slider.action = #selector(Coordinator.changed(_:))
        slider.isContinuous = true
        slider.focusRingType = chrome.isSystem ? .default : .none
        slider.onEditingChanged = { [weak coordinator = context.coordinator] in coordinator?.parent.onEditingChanged($0) }
        return slider
    }
    func updateNSView(_ slider: FamilySliderControl, context: Context) {
        context.coordinator.parent = self
        slider.minValue = range.lowerBound; slider.maxValue = range.upperBound
        slider.doubleValue = value
        slider.step = step
        slider.isEnabled = enabled
        slider.focusRingType = chrome.isSystem ? .default : .none
        (slider.cell as? FamilySliderCell)?.chrome = chrome
        slider.setAccessibilityLabel(settingsControlTitle)
        slider.needsDisplay = true
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    final class Coordinator: NSObject {
        var parent: FamilySlider
        init(_ parent: FamilySlider) { self.parent = parent }
        @objc func changed(_ slider: NSSlider) {
            let step = parent.step
            let number = step > 0 ? parent.range.lowerBound + ((slider.doubleValue - parent.range.lowerBound) / step).rounded() * step : slider.doubleValue
            parent.value = min(max(number, parent.range.lowerBound), parent.range.upperBound)
        }
    }
}

final class FamilySliderControl: NSSlider {
    var onEditingChanged: (Bool) -> Void = { _ in }
    var step: Double = 0
    override var acceptsFirstResponder: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 160, height: 32) }
    override func mouseDown(with event: NSEvent) {
        onEditingChanged(true)
        super.mouseDown(with: event)
        onEditingChanged(false)
    }
    override func keyDown(with event: NSEvent) {
        let delta = step > 0 ? step : (maxValue - minValue) / 100
        switch event.keyCode {
        case 123, 125: doubleValue = max(minValue, doubleValue - delta)
        case 124, 126: doubleValue = min(maxValue, doubleValue + delta)
        case 116: doubleValue = min(maxValue, doubleValue + delta * 10)
        case 121: doubleValue = max(minValue, doubleValue - delta * 10)
        case 115: doubleValue = minValue
        case 119: doubleValue = maxValue
        default: super.keyDown(with: event); return
        }
        sendAction(action, to: target)
        needsDisplay = true
    }
    override func becomeFirstResponder() -> Bool { let result = super.becomeFirstResponder(); needsDisplay = true; return result }
    override func resignFirstResponder() -> Bool { let result = super.resignFirstResponder(); needsDisplay = true; return result }
}
private final class FamilySliderCell: NSSliderCell {
    var chrome = WindowChrome(isDark: false)
    override var knobThickness: CGFloat { chrome.isSystem ? super.knobThickness : 16 }
    override func drawBar(inside rect: NSRect, flipped: Bool) {
        if chrome.isSystem {
            super.drawBar(inside: rect, flipped: flipped)
            return
        }
        let track = NSRect(x: rect.minX, y: rect.midY - 2, width: rect.width, height: 4)
        NSColor(chrome.hairline).setFill(); NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
        let fraction = (doubleValue - minValue) / max(0.00001, maxValue - minValue)
        let filled = NSRect(x: track.minX, y: track.minY, width: track.width * fraction, height: 4)
        NSColor(chrome.accent).setFill(); NSBezierPath(roundedRect: filled, xRadius: 2, yRadius: 2).fill()
    }
    override func drawKnob(_ rect: NSRect) {
        if chrome.isSystem {
            super.drawKnob(rect)
            return
        }
        let knob = NSRect(x: rect.midX - 7, y: rect.midY - 7, width: 14, height: 14)
        if controlView?.window?.firstResponder === controlView {
            NSColor(chrome.focus).setFill(); NSBezierPath(ovalIn: knob.insetBy(dx: -3, dy: -3)).fill()
        }
        NSColor(chrome.accent).setFill()
        NSBezierPath(ovalIn: knob).fill()
    }
}

struct FamilyNumberInput: View {
    @Environment(\.workspaceGradientStyle) private var gradientStyle
    @Environment(\.settingsControlTitle) private var settingsControlTitle
    @Binding var value: Int
    var range: ClosedRange<Int>
    @Environment(\.windowChrome) private var chrome
    @FocusState private var focused: Bool
    @State private var draft = ""
    var body: some View {
        HStack(spacing: 0) {
            Button { commit(value - 1) } label: { Image(systemName: "minus").frame(width: 28, height: 32) }
                .disabled(value <= range.lowerBound).accessibilityLabel(Text("Decrease"))
            TextField("", text: $draft).textFieldStyle(.plain).multilineTextAlignment(.center)
                .accessibilityLabel(Text(verbatim: settingsControlTitle ?? ""))
                .font(.system(size: 14, design: .monospaced)).frame(width: 40)
                .focused($focused).onSubmit { commitDraft() }
                .onMoveCommand { direction in commit(value + (direction == .up ? 1 : direction == .down ? -1 : 0)) }
            Button { commit(value + 1) } label: { Image(systemName: "plus").frame(width: 28, height: 32) }
                .disabled(value >= range.upperBound).accessibilityLabel(Text("Increase"))
        }
        .buttonStyle(FamilyButtonStyle()).foregroundStyle(chrome.text)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.control).fill(
            chrome.gradientControlFill(for: gradientStyle, isFocused: focused) ?? (focused ? chrome.sidebarBackground : chrome.elevated)))
        .familyFocusRing(focused)
        .onAppear { draft = String(value) }.onChange(of: value) { _, number in draft = String(number) }
        .onChange(of: focused) { _, active in if !active { commitDraft() } }
    }
    private func commitDraft() { commit(Int(draft) ?? value) }
    private func commit(_ number: Int) { value = min(max(number, range.lowerBound), range.upperBound); draft = String(value) }
}
