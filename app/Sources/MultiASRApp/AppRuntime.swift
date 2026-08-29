import AppKit
import SwiftUI

enum WorkspaceSection: String, CaseIterable, Identifiable {
    case fileTranscription
    case realtime
    case history
    case models
    case settings

    var id: String { rawValue }
}

@MainActor
final class AppRuntime: ObservableObject {
    static let shared = AppRuntime()

    let modelTasks: ModelTaskCoordinator
    let preferences: AppPreferences
    let fileViewModel: AppViewModel
    let realtimeViewModel: RealtimeViewModel
    let memoryPressure: MemoryPressureMonitor
    let shortcuts: GlobalShortcutManager
    let applicationShortcuts: ApplicationShortcutManager

    @Published var selectedSection = WorkspaceSection.fileTranscription

    private weak var mainWindow: NSWindow?
    private var openMainWindowAction: (() -> Void)?
    private var menuBarController: MenuBarController?
    private var servicesInstalled = false

    private init() {
        let tasks = ModelTaskCoordinator()
        let appPreferences = AppPreferences()
        modelTasks = tasks
        preferences = appPreferences
        fileViewModel = AppViewModel(modelTasks: tasks, preferences: appPreferences)
        realtimeViewModel = RealtimeViewModel(modelTasks: tasks)
        memoryPressure = MemoryPressureMonitor()
        shortcuts = GlobalShortcutManager()
        applicationShortcuts = ApplicationShortcutManager()
    }

    func installApplicationServices() {
        guard !servicesInstalled else { return }
        servicesInstalled = true
        let panel = MenuBarPanelView(
            realtime: realtimeViewModel,
            fileViewModel: fileViewModel,
            memoryPressure: memoryPressure,
            preferences: preferences,
            openMainWindow: { [weak self] in self?.showMainWindow(section: .realtime) }
        )
        menuBarController = MenuBarController(content: panel)
        shortcuts.onToggleRealtime = { [weak self] in self?.toggleRealtimeFromShortcut() }
        shortcuts.onToggleQuickPanel = { [weak self] in self?.menuBarController?.togglePopover() }
        applicationShortcuts.install()
    }

    func registerMainWindowOpener(_ action: @escaping () -> Void) {
        openMainWindowAction = action
    }

    func registerMainWindow(_ window: NSWindow?) {
        guard let window else { return }
        mainWindow = window
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .windowBackgroundColor
    }

    func showMainWindow(section: WorkspaceSection? = nil) {
        if let section { selectedSection = section }
        menuBarController?.closePopover()
        NSApp.setActivationPolicy(.regular)
        if let mainWindow {
            mainWindow.makeKeyAndOrderFront(nil)
        } else {
            openMainWindowAction?()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func toggleRealtimeFromShortcut() {
        if realtimeViewModel.isSessionActive {
            realtimeViewModel.stop()
            return
        }
        if let selected = fileViewModel.selectedModel,
           selected.isAvailable, selected.supportsStreaming {
            realtimeViewModel.selectedModelID = selected.id
        } else if let available = fileViewModel.models.first(where: {
            $0.kind == "asr" && $0.isAvailable && $0.supportsStreaming
        }) {
            realtimeViewModel.selectedModelID = available.id
        }
        realtimeViewModel.start()
    }
}

final class WindowObservingView: NSView {
    var onWindowChange: ((NSWindow?) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChange?(window)
    }
}

struct MainWindowAccessor: NSViewRepresentable {
    let runtime: AppRuntime

    func makeNSView(context: Context) -> WindowObservingView {
        let view = WindowObservingView(frame: .zero)
        view.onWindowChange = { [weak runtime] window in
            runtime?.registerMainWindow(window)
        }
        return view
    }

    func updateNSView(_ view: WindowObservingView, context: Context) {
        runtime.registerMainWindow(view.window)
    }
}
