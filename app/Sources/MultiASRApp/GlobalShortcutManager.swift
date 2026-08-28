import Carbon
import Foundation

struct GlobalShortcutDefinition: Codable, Equatable, Sendable {
    let keyCode: UInt32
    let modifiers: UInt32
    let displayLabel: String
}

enum GlobalShortcutAction: UInt32, CaseIterable, Identifiable, Sendable {
    case toggleRealtime = 1
    case toggleQuickPanel = 2

    var id: UInt32 { rawValue }

    var label: String {
        switch self {
        case .toggleRealtime: "开始或停止实时转录"
        case .toggleQuickPanel: "显示或隐藏菜单栏面板"
        }
    }

    var defaultsKey: String {
        switch self {
        case .toggleRealtime: "globalShortcut.toggleRealtime"
        case .toggleQuickPanel: "globalShortcut.toggleQuickPanel"
        }
    }
}

@MainActor
final class GlobalShortcutManager: ObservableObject {
    struct KeyChoice: Identifiable, Sendable {
        let keyCode: UInt32
        let label: String
        var id: UInt32 { keyCode }
    }

    struct ModifierChoice: Identifiable, Sendable {
        let flags: UInt32
        let label: String
        var id: UInt32 { flags }
    }

    static let keyChoices: [KeyChoice] = [
        .init(keyCode: 122, label: "F1"), .init(keyCode: 120, label: "F2"),
        .init(keyCode: 99, label: "F3"), .init(keyCode: 118, label: "F4"),
        .init(keyCode: 96, label: "F5"), .init(keyCode: 97, label: "F6"),
        .init(keyCode: 98, label: "F7"), .init(keyCode: 100, label: "F8"),
        .init(keyCode: 101, label: "F9"), .init(keyCode: 109, label: "F10"),
        .init(keyCode: 103, label: "F11"), .init(keyCode: 111, label: "F12"),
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

    static let modifierChoices: [ModifierChoice] = [
        .init(flags: UInt32(controlKey | optionKey), label: "⌃⌥"),
        .init(flags: UInt32(controlKey | shiftKey), label: "⌃⇧"),
        .init(flags: UInt32(optionKey | cmdKey), label: "⌥⌘"),
        .init(flags: UInt32(shiftKey | cmdKey), label: "⇧⌘"),
        .init(flags: UInt32(controlKey | optionKey | cmdKey), label: "⌃⌥⌘"),
        .init(flags: UInt32(controlKey | shiftKey | cmdKey), label: "⌃⇧⌘"),
    ]

    @Published private(set) var definitions: [GlobalShortcutAction: GlobalShortcutDefinition] = [:]
    @Published private(set) var errorMessage: String?

    var onToggleRealtime: (() -> Void)?
    var onToggleQuickPanel: (() -> Void)?

    private static weak var activeManager: GlobalShortcutManager?
    private static let signature: OSType = 0x4D415352 // MASR
    private var references: [GlobalShortcutAction: EventHotKeyRef] = [:]
    private var eventHandler: EventHandlerRef?

    init() {
        Self.activeManager = self
        installEventHandler()
        for action in GlobalShortcutAction.allCases {
            guard let data = UserDefaults.standard.data(forKey: action.defaultsKey),
                  let definition = try? JSONDecoder().decode(GlobalShortcutDefinition.self, from: data) else {
                continue
            }
            if register(definition, for: action) == noErr {
                definitions[action] = definition
            }
        }
    }

    func definition(for action: GlobalShortcutAction) -> GlobalShortcutDefinition? {
        definitions[action]
    }

    @discardableResult
    func update(
        _ action: GlobalShortcutAction,
        definition newDefinition: GlobalShortcutDefinition?
    ) -> Bool {
        errorMessage = nil
        let oldDefinition = definitions[action]
        if oldDefinition == newDefinition { return true }
        unregister(action)

        if let newDefinition {
            let status = register(newDefinition, for: action)
            guard status == noErr else {
                if let oldDefinition { _ = register(oldDefinition, for: action) }
                let reason = status == eventHotKeyExistsErr
                    ? "该组合已被系统或其他应用占用。"
                    : "系统拒绝注册该组合（错误码 \(status)）。"
                errorMessage = "无法保存「\(action.label)」：\(reason)原快捷键保持不变。"
                return false
            }
            definitions[action] = newDefinition
            if let data = try? JSONEncoder().encode(newDefinition) {
                UserDefaults.standard.set(data, forKey: action.defaultsKey)
            }
        } else {
            definitions[action] = nil
            UserDefaults.standard.removeObject(forKey: action.defaultsKey)
        }
        objectWillChange.send()
        return true
    }

    private func register(
        _ definition: GlobalShortcutDefinition,
        for action: GlobalShortcutAction
    ) -> OSStatus {
        var reference: EventHotKeyRef?
        let identifier = EventHotKeyID(signature: Self.signature, id: action.rawValue)
        let status = RegisterEventHotKey(
            definition.keyCode,
            definition.modifiers,
            identifier,
            GetApplicationEventTarget(),
            0,
            &reference
        )
        if status == noErr, let reference { references[action] = reference }
        return status
    }

    private func unregister(_ action: GlobalShortcutAction) {
        guard let reference = references.removeValue(forKey: action) else { return }
        UnregisterEventHotKey(reference)
    }

    private func installEventHandler() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ in
                guard let event else { return OSStatus(eventNotHandledErr) }
                var identifier = EventHotKeyID(signature: 0, id: 0)
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &identifier
                )
                guard status == noErr,
                      identifier.signature == GlobalShortcutManager.signature,
                      let action = GlobalShortcutAction(rawValue: identifier.id) else {
                    return OSStatus(eventNotHandledErr)
                }
                Task { @MainActor in
                    GlobalShortcutManager.activeManager?.perform(action)
                }
                return noErr
            },
            1,
            &eventType,
            nil,
            &eventHandler
        )
    }

    private func perform(_ action: GlobalShortcutAction) {
        switch action {
        case .toggleRealtime: onToggleRealtime?()
        case .toggleQuickPanel: onToggleQuickPanel?()
        }
    }
}
