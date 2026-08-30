import AppKit
import Carbon.HIToolbox
import SwiftUI

protocol ShortcutRecordingResponder: AnyObject {}

/// A click-to-record control for application-local keyboard shortcuts.
///
/// The recorded value uses the same physical key code and modifier bit mask as
/// `ApplicationShortcutManager`.
struct ShortcutRecorderView: NSViewRepresentable {
    @Binding private var definition: ApplicationShortcutDefinition?
    private let tintColor: NSColor
    private let onCancel: () -> Void

    init(
        definition: Binding<ApplicationShortcutDefinition?>,
        tintColor: NSColor = .controlAccentColor,
        onCancel: @escaping () -> Void = {}
    ) {
        _definition = definition
        self.tintColor = tintColor
        self.onCancel = onCancel
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSView {
        let view = ShortcutRecorderNSView()
        view.definition = definition
        view.tintColor = tintColor
        view.onRecord = { [weak coordinator = context.coordinator] definition in
            coordinator?.record(definition)
        }
        view.onCancel = { [weak coordinator = context.coordinator] in
            coordinator?.cancel()
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.parent = self
        guard let recorder = nsView as? ShortcutRecorderNSView else { return }
        recorder.definition = definition
        recorder.tintColor = tintColor
    }

    @MainActor
    final class Coordinator {
        var parent: ShortcutRecorderView

        init(parent: ShortcutRecorderView) {
            self.parent = parent
        }

        func record(_ definition: ApplicationShortcutDefinition) {
            parent.definition = definition
        }

        func cancel() {
            parent.onCancel()
        }
    }
}

struct GlobalShortcutRecorderView: NSViewRepresentable {
    @Binding private var definition: GlobalShortcutDefinition?
    private let tintColor: NSColor
    private let onCancel: () -> Void

    init(
        definition: Binding<GlobalShortcutDefinition?>,
        tintColor: NSColor = .controlAccentColor,
        onCancel: @escaping () -> Void = {}
    ) {
        _definition = definition
        self.tintColor = tintColor
        self.onCancel = onCancel
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSView {
        let view = ShortcutRecorderNSView()
        view.tintColor = tintColor
        view.definition = definition.map {
            ApplicationShortcutDefinition(
                keyCode: UInt16($0.keyCode),
                modifiers: 0,
                displayLabel: $0.displayLabel
            )
        }
        view.onRecord = { [weak coordinator = context.coordinator] recorded in
            coordinator?.record(recorded)
        }
        view.onCancel = { [weak coordinator = context.coordinator] in
            coordinator?.cancel()
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.parent = self
        guard let recorder = nsView as? ShortcutRecorderNSView else { return }
        recorder.tintColor = tintColor
        recorder.definition = definition.map {
            ApplicationShortcutDefinition(
                keyCode: UInt16($0.keyCode),
                modifiers: 0,
                displayLabel: $0.displayLabel
            )
        }
    }

    @MainActor
    final class Coordinator {
        var parent: GlobalShortcutRecorderView

        init(parent: GlobalShortcutRecorderView) {
            self.parent = parent
        }

        func record(_ recorded: ApplicationShortcutDefinition) {
            let flags = NSEvent.ModifierFlags(rawValue: recorded.modifiers)
            var carbonModifiers: UInt32 = 0
            if flags.contains(.control) { carbonModifiers |= UInt32(controlKey) }
            if flags.contains(.option) { carbonModifiers |= UInt32(optionKey) }
            if flags.contains(.shift) { carbonModifiers |= UInt32(shiftKey) }
            if flags.contains(.command) { carbonModifiers |= UInt32(cmdKey) }
            parent.definition = GlobalShortcutDefinition(
                keyCode: UInt32(recorded.keyCode),
                modifiers: carbonModifiers,
                displayLabel: recorded.displayLabel
            )
        }

        func cancel() {
            parent.onCancel()
        }
    }
}

@MainActor
final class ShortcutRecorderNSView: NSView, ShortcutRecordingResponder {
    var definition: ApplicationShortcutDefinition? {
        didSet { updatePresentation() }
    }
    var onRecord: ((ApplicationShortcutDefinition) -> Void)?
    var onCancel: (() -> Void)?
    var tintColor: NSColor = .controlAccentColor {
        didSet { needsDisplay = true }
    }

    private let textField = NSTextField(labelWithString: "")
    private var isRecording = false {
        didSet { updatePresentation() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureTextField()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureTextField()
    }

    override var acceptsFirstResponder: Bool { true }
    override var focusRingType: NSFocusRingType {
        get { .exterior }
        set {}
    }
    override var intrinsicContentSize: NSSize { NSSize(width: 180, height: 28) }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
    }

    override func becomeFirstResponder() -> Bool {
        let becameFirstResponder = super.becomeFirstResponder()
        if becameFirstResponder {
            isRecording = true
        }
        return becameFirstResponder
    }

    override func resignFirstResponder() -> Bool {
        let resignedFirstResponder = super.resignFirstResponder()
        if resignedFirstResponder {
            isRecording = false
        }
        return resignedFirstResponder
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            window?.makeFirstResponder(nil)
            onCancel?()
            return
        }

        guard !Self.modifierKeyCodes.contains(event.keyCode) else { return }

        let modifiers = event.modifierFlags
            .intersection([.shift, .control, .option, .command])
        let definition = ApplicationShortcutDefinition(
            keyCode: event.keyCode,
            modifiers: modifiers.rawValue,
            displayLabel: Self.displayLabel(for: event, modifiers: modifiers)
        )
        onRecord?(definition)
        window?.makeFirstResponder(nil)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        let bounds = bounds.insetBy(dx: 0.5, dy: 0.5)
        let backgroundColor = isRecording
            ? tintColor.withAlphaComponent(0.16)
            : NSColor.controlBackgroundColor
        backgroundColor.setFill()

        let path = NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6)
        path.fill()
        (isRecording ? tintColor : NSColor.separatorColor).setStroke()
        path.lineWidth = isRecording ? 1.5 : 1
        path.stroke()
    }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
    }

    override var focusRingMaskBounds: NSRect { bounds }

    private func configureTextField() {
        textField.alignment = .center
        textField.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        textField.textColor = .labelColor
        textField.lineBreakMode = .byTruncatingTail
        textField.isEditable = false
        textField.isSelectable = false
        textField.isBordered = false
        textField.drawsBackground = false
        textField.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textField)
        NSLayoutConstraint.activate([
            textField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            textField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            textField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        updatePresentation()
    }

    private func updatePresentation() {
        textField.stringValue = isRecording
            ? "请按快捷键（Esc 取消）"
            : definition?.displayLabel ?? "点击录入快捷键"
        needsDisplay = true
    }

    private static let modifierKeyCodes: Set<UInt16> = [
        54, // right Command
        55, // Command
        56, // Shift
        57, // Caps Lock
        58, // Option
        59, // Control
        60, // right Shift
        61, // right Option
        62, // right Control
        63, // Function
    ]

    private static func displayLabel(
        for event: NSEvent,
        modifiers: NSEvent.ModifierFlags
    ) -> String {
        modifierLabel(for: modifiers) + keyLabel(for: event)
    }

    private static func modifierLabel(for modifiers: NSEvent.ModifierFlags) -> String {
        var label = ""
        if modifiers.contains(.control) { label += "⌃" }
        if modifiers.contains(.option) { label += "⌥" }
        if modifiers.contains(.shift) { label += "⇧" }
        if modifiers.contains(.command) { label += "⌘" }
        return label
    }

    private static func keyLabel(for event: NSEvent) -> String {
        if let knownChoice = ApplicationShortcutManager.keyChoices.first(where: {
            $0.keyCode == event.keyCode
        }) {
            return knownChoice.label
        }
        if let specialKey = specialKeyLabels[event.keyCode] {
            return specialKey
        }
        if let characters = event.charactersIgnoringModifiers,
           let character = characters.first,
           !character.unicodeScalars.allSatisfy({
               CharacterSet.controlCharacters.contains($0)
           }) {
            return String(character).uppercased()
        }
        return "Key \(event.keyCode)"
    }

    private static let specialKeyLabels: [UInt16: String] = [
        36: "Return",
        48: "Tab",
        51: "Delete",
        53: "Esc",
        71: "Clear",
        76: "Enter",
        117: "Forward Delete",
        115: "Home",
        119: "End",
        116: "Page Up",
        121: "Page Down",
        123: "←",
        124: "→",
        125: "↓",
        126: "↑",
        122: "F1",
        120: "F2",
        99: "F3",
        118: "F4",
        96: "F5",
        97: "F6",
        98: "F7",
        100: "F8",
        101: "F9",
        109: "F10",
        103: "F11",
        111: "F12",
        105: "F13",
        107: "F14",
        113: "F15",
        106: "F16",
        64: "F17",
        79: "F18",
        80: "F19",
        90: "F20",
    ]
}
