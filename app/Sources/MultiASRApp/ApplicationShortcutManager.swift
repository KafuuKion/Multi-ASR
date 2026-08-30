import AppKit
import SwiftUI

enum ApplicationCommandShortcutAction: Equatable, Sendable {
    case selectPreviousItem
    case selectNextItem
    case insertItemAfter
    case undo
    case redo

    var commandEvent: ApplicationCommandEvent {
        switch self {
        case .selectPreviousItem: .selectPreviousItem
        case .selectNextItem: .selectNextItem
        case .insertItemAfter: .insertItemAfter
        case .undo: .undo
        case .redo: .redo
        }
    }
}

@MainActor
final class ApplicationCommandShortcutManager {
    var onAction: ((ApplicationCommandShortcutAction) -> Void)?

    private var eventMonitor: Any?

    func install() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let responder = NSApp.keyWindow?.firstResponder
            let isTextInputFocused = responder is NSTextView || responder is NSTextField
            guard let action = Self.action(
                keyCode: event.keyCode,
                modifiers: event.modifierFlags,
                isTextInputFocused: isTextInputFocused
            ) else { return event }
            onAction?(action)
            return nil
        }
    }

    static func action(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        isTextInputFocused: Bool
    ) -> ApplicationCommandShortcutAction? {
        let relevantModifiers = modifiers.intersection([.shift, .control, .option, .command])
        if keyCode == 6 {
            guard !isTextInputFocused else { return nil }
            if relevantModifiers == .command { return .undo }
            if relevantModifiers == [.command, .shift] { return .redo }
            return nil
        }
        guard relevantModifiers == .command else { return nil }
        if isTextInputFocused, keyCode == 123 || keyCode == 124 {
            return nil
        }
        switch keyCode {
        case 123: return .selectPreviousItem
        case 124: return .selectNextItem
        case 34 where !isTextInputFocused: return .insertItemAfter
        default: return nil
        }
    }
}

struct ApplicationShortcutDefinition: Codable, Equatable, Sendable {
    let keyCode: UInt16
    let modifiers: UInt
    let displayLabel: String
}

struct ApplicationShortcutKeyChoice: Identifiable, Sendable {
    let keyCode: UInt16
    let label: String
    var id: UInt16 { keyCode }
}

struct ApplicationShortcutModifierChoice: Identifiable, Sendable {
    let modifiers: UInt
    let label: String
    var id: UInt { modifiers }
}

enum ApplicationShortcutGroup: String, CaseIterable, Identifiable {
    case playback
    case navigation
    case speed
    case selection
    case waveform
    case filePosition

    var id: String { rawValue }

    var label: String {
        switch self {
        case .playback: "播放与快退快进"
        case .navigation: "结果导航"
        case .speed: "播放速度"
        case .selection: "转录选区"
        case .waveform: "波形缩放"
        case .filePosition: "文件位置"
        }
    }
}

enum ApplicationShortcutAction: String, CaseIterable, Identifiable {
    case togglePlayback
    case backward20
    case backward10
    case backward5
    case backward2
    case forward20
    case forward10
    case forward5
    case forward2
    case previousParagraph
    case nextParagraph
    case previousSentence
    case nextSentence
    case speedDownSmall
    case speedUpSmall
    case speedDownLarge
    case speedUpLarge
    case resetSpeed
    case setSelectionStart
    case setSelectionEnd
    case zoomOut
    case zoomIn
    case zoomOutLarge
    case zoomInLarge
    case zoomToSelection
    case jumpToFileStart
    case jump10
    case jump20
    case jump30
    case jump40
    case jump50
    case jump60
    case jump70
    case jump80
    case jump90

    var id: String { rawValue }

    var label: String {
        switch self {
        case .togglePlayback: "播放／暂停"
        case .backward20: "后退 20 秒"
        case .backward10: "后退 10 秒"
        case .backward5: "后退 5 秒"
        case .backward2: "后退 2 秒"
        case .forward20: "前进 20 秒"
        case .forward10: "前进 10 秒"
        case .forward5: "前进 5 秒"
        case .forward2: "前进 2 秒"
        case .previousParagraph: "上一段"
        case .nextParagraph: "下一段"
        case .previousSentence: "上一句"
        case .nextSentence: "下一句"
        case .speedDownSmall: "播放速度降低 0.05×"
        case .speedUpSmall: "播放速度增加 0.05×"
        case .speedDownLarge: "播放速度降低 0.25×"
        case .speedUpLarge: "播放速度增加 0.25×"
        case .resetSpeed: "播放速度恢复 1.00×"
        case .setSelectionStart: "当前位置设为选区开始"
        case .setSelectionEnd: "当前位置设为选区结束"
        case .zoomOut: "缩小波形"
        case .zoomIn: "放大波形"
        case .zoomOutLarge: "大幅缩小波形"
        case .zoomInLarge: "大幅放大波形"
        case .zoomToSelection: "放大到选区"
        case .jumpToFileStart: "跳转到文件开头"
        case .jump10: "跳转到文件 10%"
        case .jump20: "跳转到文件 20%"
        case .jump30: "跳转到文件 30%"
        case .jump40: "跳转到文件 40%"
        case .jump50: "跳转到文件 50%"
        case .jump60: "跳转到文件 60%"
        case .jump70: "跳转到文件 70%"
        case .jump80: "跳转到文件 80%"
        case .jump90: "跳转到文件 90%"
        }
    }

    var group: ApplicationShortcutGroup {
        switch self {
        case .togglePlayback, .backward20, .backward10, .backward5, .backward2,
             .forward20, .forward10, .forward5, .forward2:
            .playback
        case .previousParagraph, .nextParagraph, .previousSentence, .nextSentence:
            .navigation
        case .speedDownSmall, .speedUpSmall, .speedDownLarge, .speedUpLarge, .resetSpeed:
            .speed
        case .setSelectionStart, .setSelectionEnd:
            .selection
        case .zoomOut, .zoomIn, .zoomOutLarge, .zoomInLarge, .zoomToSelection:
            .waveform
        case .jumpToFileStart, .jump10, .jump20, .jump30, .jump40,
             .jump50, .jump60, .jump70, .jump80, .jump90:
            .filePosition
        }
    }

    var defaultDefinition: ApplicationShortcutDefinition {
        switch self {
        case .togglePlayback: Self.definition(49, "Space")
        case .backward20: Self.definition(12, "Q", shift: true)
        case .backward10: Self.definition(0, "A", shift: true)
        case .backward5: Self.definition(12, "Q")
        case .backward2: Self.definition(0, "A")
        case .forward20: Self.definition(14, "E", shift: true)
        case .forward10: Self.definition(2, "D", shift: true)
        case .forward5: Self.definition(14, "E")
        case .forward2: Self.definition(2, "D")
        case .previousParagraph: Self.definition(13, "W", shift: true)
        case .nextParagraph: Self.definition(1, "S", shift: true)
        case .previousSentence: Self.definition(13, "W")
        case .nextSentence: Self.definition(1, "S")
        case .speedDownSmall: Self.definition(43, ",")
        case .speedUpSmall: Self.definition(47, ".")
        case .speedDownLarge: Self.definition(43, ",", shift: true)
        case .speedUpLarge: Self.definition(47, ".", shift: true)
        case .resetSpeed: Self.definition(44, "/")
        case .setSelectionStart: Self.definition(33, "[")
        case .setSelectionEnd: Self.definition(30, "]")
        case .zoomOut: Self.definition(27, "-")
        case .zoomIn: Self.definition(24, "=")
        case .zoomOutLarge: Self.definition(27, "-", shift: true)
        case .zoomInLarge: Self.definition(24, "=", shift: true)
        case .zoomToSelection: Self.definition(29, "0")
        case .jumpToFileStart: Self.definition(50, "`")
        case .jump10: Self.definition(18, "1")
        case .jump20: Self.definition(19, "2")
        case .jump30: Self.definition(20, "3")
        case .jump40: Self.definition(21, "4")
        case .jump50: Self.definition(23, "5")
        case .jump60: Self.definition(22, "6")
        case .jump70: Self.definition(26, "7")
        case .jump80: Self.definition(28, "8")
        case .jump90: Self.definition(25, "9")
        }
    }

    private static func definition(
        _ keyCode: UInt16,
        _ label: String,
        shift: Bool = false
    ) -> ApplicationShortcutDefinition {
        ApplicationShortcutDefinition(
            keyCode: keyCode,
            modifiers: shift ? NSEvent.ModifierFlags.shift.rawValue : 0,
            displayLabel: (shift ? "⇧" : "") + label
        )
    }
}

@MainActor
final class ApplicationShortcutManager: ObservableObject {
    static let keyChoices: [ApplicationShortcutKeyChoice] = [
        .init(keyCode: 49, label: "Space"),
        .init(keyCode: 50, label: "`"),
        .init(keyCode: 27, label: "-"), .init(keyCode: 24, label: "="),
        .init(keyCode: 43, label: ","), .init(keyCode: 47, label: "."),
        .init(keyCode: 44, label: "/"), .init(keyCode: 33, label: "["),
        .init(keyCode: 30, label: "]"),
        .init(keyCode: 29, label: "0"), .init(keyCode: 18, label: "1"),
        .init(keyCode: 19, label: "2"), .init(keyCode: 20, label: "3"),
        .init(keyCode: 21, label: "4"), .init(keyCode: 23, label: "5"),
        .init(keyCode: 22, label: "6"), .init(keyCode: 26, label: "7"),
        .init(keyCode: 28, label: "8"), .init(keyCode: 25, label: "9"),
        .init(keyCode: 0, label: "A"), .init(keyCode: 11, label: "B"),
        .init(keyCode: 8, label: "C"), .init(keyCode: 2, label: "D"),
        .init(keyCode: 14, label: "E"), .init(keyCode: 3, label: "F"),
        .init(keyCode: 5, label: "G"), .init(keyCode: 4, label: "H"),
        .init(keyCode: 34, label: "I"), .init(keyCode: 38, label: "J"),
        .init(keyCode: 40, label: "K"), .init(keyCode: 37, label: "L"),
        .init(keyCode: 46, label: "M"), .init(keyCode: 45, label: "N"),
        .init(keyCode: 31, label: "O"), .init(keyCode: 35, label: "P"),
        .init(keyCode: 12, label: "Q"), .init(keyCode: 15, label: "R"),
        .init(keyCode: 1, label: "S"), .init(keyCode: 17, label: "T"),
        .init(keyCode: 32, label: "U"), .init(keyCode: 9, label: "V"),
        .init(keyCode: 13, label: "W"), .init(keyCode: 7, label: "X"),
        .init(keyCode: 16, label: "Y"), .init(keyCode: 6, label: "Z"),
    ]

    static let modifierChoices: [ApplicationShortcutModifierChoice] = [
        .init(modifiers: 0, label: "无"),
        .init(modifiers: NSEvent.ModifierFlags.shift.rawValue, label: "⇧"),
        .init(modifiers: NSEvent.ModifierFlags.control.rawValue, label: "⌃"),
        .init(modifiers: NSEvent.ModifierFlags.option.rawValue, label: "⌥"),
        .init(modifiers: NSEvent.ModifierFlags.command.rawValue, label: "⌘"),
        .init(modifiers: NSEvent.ModifierFlags.shift.union(.command).rawValue, label: "⇧⌘"),
        .init(modifiers: NSEvent.ModifierFlags.shift.union(.option).rawValue, label: "⇧⌥"),
        .init(modifiers: NSEvent.ModifierFlags.shift.union(.control).rawValue, label: "⇧⌃"),
    ]

    @Published private(set) var definitions: [ApplicationShortcutAction: ApplicationShortcutDefinition] = [:]
    @Published private(set) var errorMessage: String?

    var onAction: ((ApplicationShortcutAction) -> Void)?
    var isEnabled: (() -> Bool)?

    private let defaults: UserDefaults
    private var eventMonitor: Any?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        for action in ApplicationShortcutAction.allCases {
            if defaults.bool(forKey: disabledKey(for: action)) {
                continue
            }
            if let data = defaults.data(forKey: defaultsKey(for: action)),
               let definition = try? JSONDecoder().decode(ApplicationShortcutDefinition.self, from: data) {
                definitions[action] = definition
            } else {
                definitions[action] = action.defaultDefinition
            }
        }
    }

    func install() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }

    func definition(for action: ApplicationShortcutAction) -> ApplicationShortcutDefinition? {
        definitions[action]
    }

    @discardableResult
    func update(
        _ action: ApplicationShortcutAction,
        definition: ApplicationShortcutDefinition?
    ) -> Bool {
        errorMessage = nil
        if let definition,
           let conflict = conflictingAction(for: definition, excluding: action) {
            errorMessage = "「\(definition.displayLabel)」已用于「\(conflict.label)」。"
            return false
        }
        if let definition {
            definitions[action] = definition
            defaults.set(try? JSONEncoder().encode(definition), forKey: defaultsKey(for: action))
            defaults.removeObject(forKey: disabledKey(for: action))
        } else {
            definitions[action] = nil
            defaults.removeObject(forKey: defaultsKey(for: action))
            defaults.set(true, forKey: disabledKey(for: action))
        }
        objectWillChange.send()
        return true
    }

    func resetToDefault(_ action: ApplicationShortcutAction) {
        let definition = action.defaultDefinition
        if let conflict = conflictingAction(for: definition, excluding: action) {
            errorMessage = "「\(definition.displayLabel)」已用于「\(conflict.label)」。"
            return
        }
        definitions[action] = definition
        defaults.removeObject(forKey: defaultsKey(for: action))
        defaults.removeObject(forKey: disabledKey(for: action))
        errorMessage = nil
        objectWillChange.send()
    }

    func resetAllToDefaults() {
        for action in ApplicationShortcutAction.allCases {
            definitions[action] = action.defaultDefinition
            defaults.removeObject(forKey: defaultsKey(for: action))
            defaults.removeObject(forKey: disabledKey(for: action))
        }
        errorMessage = nil
        objectWillChange.send()
    }

    private func conflictingAction(
        for definition: ApplicationShortcutDefinition,
        excluding action: ApplicationShortcutAction
    ) -> ApplicationShortcutAction? {
        definitions.first(where: { candidate, existing in
            candidate != action
                && existing.keyCode == definition.keyCode
                && existing.modifiers == definition.modifiers
        })?.key
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard isEnabled?() == true else { return event }
        let firstResponder = NSApp.keyWindow?.firstResponder
        if firstResponder is ShortcutRecordingResponder { return event }
        let isEditing = firstResponder is NSTextView || firstResponder is NSTextField
        if event.keyCode == 53, isEditing {
            NSApp.keyWindow?.makeFirstResponder(nil)
            return nil
        }
        guard !isEditing, let onAction else { return event }
        let modifiers = event.modifierFlags
            .intersection([.shift, .control, .option, .command])
            .rawValue
        guard let action = definitions.first(where: {
            $0.value.keyCode == event.keyCode && $0.value.modifiers == modifiers
        })?.key else { return event }
        onAction(action)
        return nil
    }

    private func defaultsKey(for action: ApplicationShortcutAction) -> String {
        "applicationShortcut.\(action.rawValue)"
    }

    private func disabledKey(for action: ApplicationShortcutAction) -> String {
        "applicationShortcutDisabled.\(action.rawValue)"
    }
}
