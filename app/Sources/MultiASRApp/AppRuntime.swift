import AppKit
import Combine
import SwiftUI

enum WorkspaceSection: String, CaseIterable, Identifiable, Sendable {
    case fileTranscription
    case realtime
    case karaoke
    case history
    case models
    case settings

    var id: String { rawValue }
}

enum ApplicationCommandEvent: Equatable, Sendable {
    case selectWorkspace(WorkspaceSection)
    case openSettings
    case saveProject
    case saveProjectAs
    case export
    case selectPreviousItem
    case selectNextItem
    case insertItemAfter
    case undo
    case redo
}

@MainActor
final class AppRuntime: ObservableObject {
    static let shared = AppRuntime()

    let modelTasks: ModelTaskCoordinator
    let preferences: AppPreferences
    let fileViewModel: AppViewModel
    let karaokeViewModel: KaraokeViewModel
    let realtimeViewModel: RealtimeViewModel
    let memoryPressure: MemoryPressureMonitor
    let shortcuts: GlobalShortcutManager
    let applicationShortcuts: ApplicationShortcutManager
    let commandShortcuts: ApplicationCommandShortcutManager
    let undoManager: UndoManager
    let commandEvents = PassthroughSubject<ApplicationCommandEvent, Never>()

    @Published var selectedSection = WorkspaceSection.fileTranscription
    @Published private(set) var catalogDownloadingModelID: String?
    @Published private(set) var isPreparingToTerminate = false

    private weak var mainWindow: NSWindow?
    private var openMainWindowAction: (() -> Void)?
    private var menuBarController: MenuBarController?
    private var servicesInstalled = false
    private var subscriptions = Set<AnyCancellable>()

    private init() {
        let tasks = ModelTaskCoordinator()
        let appPreferences = AppPreferences()
        let sharedUndoManager = UndoManager()
        modelTasks = tasks
        preferences = appPreferences
        undoManager = sharedUndoManager
        let files = AppViewModel(
            modelTasks: tasks,
            preferences: appPreferences,
            undoManager: sharedUndoManager
        )
        fileViewModel = files
        karaokeViewModel = KaraokeViewModel(
            fileViewModel: files,
            undoManager: sharedUndoManager
        )
        realtimeViewModel = RealtimeViewModel(modelTasks: tasks, preferences: appPreferences)
        memoryPressure = MemoryPressureMonitor()
        shortcuts = GlobalShortcutManager()
        applicationShortcuts = ApplicationShortcutManager()
        commandShortcuts = ApplicationCommandShortcutManager()
        files.$models.sink { [weak realtimeViewModel] models in
            realtimeViewModel?.models = models
        }.store(in: &subscriptions)
        memoryPressure.$level.sink { [weak files, weak realtimeViewModel] level in
            files?.modelMemoryPressure = level
            realtimeViewModel?.modelMemoryPressure = level
        }.store(in: &subscriptions)
        tasks.objectWillChange.sink { [weak files, weak realtimeViewModel] in
            files?.objectWillChange.send()
            realtimeViewModel?.objectWillChange.send()
        }.store(in: &subscriptions)
        appPreferences.objectWillChange.sink { [weak files, weak realtimeViewModel] in
            files?.objectWillChange.send()
            realtimeViewModel?.objectWillChange.send()
        }.store(in: &subscriptions)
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
        commandShortcuts.onAction = { [weak self] action in
            self?.perform(action.commandEvent)
        }
        commandShortcuts.install()
    }

    func prepareForTermination() async -> Bool {
        isPreparingToTerminate = true
        defer { isPreparingToTerminate = false }
        guard await realtimeViewModel.prepareForTermination() else {
            showMainWindow(section: .realtime)
            return false
        }
        if let reason = terminationBlockReason {
            fileViewModel.errorMessage = reason
            showMainWindow(section: karaokeViewModel.isOutputting ? .karaoke : .fileTranscription)
            return false
        }
        guard await fileViewModel.flushForTermination() else {
            showMainWindow(section: .fileTranscription)
            return false
        }
        guard await karaokeViewModel.flushForTermination() else {
            showMainWindow(section: .karaoke)
            return false
        }
        // A shortcut can arrive while awaiting SQLite. Never quit if it started
        // another task after the first check.
        if let reason = terminationBlockReason {
            fileViewModel.errorMessage = reason
            showMainWindow()
            return false
        }
        return true
    }

    private var terminationBlockReason: String? {
        if karaokeViewModel.isOutputting { return "歌词导出或成片仍在运行，已取消退出。请先取消当前任务或等待完成，再退出应用。" }
        if fileViewModel.isWorking || fileViewModel.isAligning || fileViewModel.isExporting {
            return "文件转录、对齐或导出仍在运行，已取消退出。请先取消当前任务或等待完成，再退出应用。"
        }
        if let task = modelTasks.activeTask {
            let name: String
            switch task {
            case .fileTranscription: name = "文件转录"
            case .alignment: name = "字词对齐"
            case .realtime: name = "实时转录"
            case .modelDownload: name = "模型下载"
            case .modelDelete: name = "模型删除"
            case .recordingConversion: name = "录音转换"
            case .playbackPreparation: name = "兼容播放准备"
            }
            return "\(name)仍在运行，已取消退出。请先取消当前任务或等待完成，再退出应用。"
        }
        return nil
    }

    func registerMainWindowOpener(_ action: @escaping () -> Void) {
        openMainWindowAction = action
    }

    func registerMainWindow(_ window: NSWindow?) {
        guard let window else { return }
        mainWindow = window
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("MultiASR.MainWindow")
        window.minSize = NSSize(width: 360, height: 560)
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

    func perform(_ command: ApplicationCommandEvent) {
        switch command {
        case let .selectWorkspace(section):
            showMainWindow(section: section)
        case .openSettings:
            showMainWindow(section: .settings)
        case .undo:
            if routeTextEditingUndo(redo: false) { return }
            undoManager.undo()
            return
        case .redo:
            if routeTextEditingUndo(redo: true) { return }
            undoManager.redo()
            return
        case .saveProject, .saveProjectAs, .export,
             .selectPreviousItem, .selectNextItem, .insertItemAfter:
            break
        }
        commandEvents.send(command)
    }

    private func routeTextEditingUndo(redo: Bool) -> Bool {
        guard let textView = mainWindow?.firstResponder as? NSTextView,
              textView.isEditable else { return false }
        if redo {
            if textView.undoManager?.canRedo == true { textView.undoManager?.redo() }
        } else if textView.undoManager?.canUndo == true {
            textView.undoManager?.undo()
        }
        return true
    }

    func downloadModelFromManagement(_ modelID: String) {
        guard let model = fileViewModel.models.first(where: { $0.id == modelID }),
              !model.isAvailable else { return }
        if model.canDownload {
            fileViewModel.downloadModel(modelID)
            return
        }
        guard catalogDownloadingModelID == nil,
              fileViewModel.downloadingModelID == nil,
              fileViewModel.deletingModelID == nil,
              modelTasks.acquire(.modelDownload) else { return }

        let backend: BackendClient
        do {
            backend = try BackendClient()
        } catch {
            modelTasks.release(.modelDownload)
            fileViewModel.errorMessage = error.localizedDescription
            return
        }

        catalogDownloadingModelID = modelID
        fileViewModel.errorMessage = nil
        Task {
            defer {
                catalogDownloadingModelID = nil
                modelTasks.release(.modelDownload)
            }
            do {
                for try await message in backend.events(arguments: ["model.download", modelID]) {
                    if message.event == "model.download.result" {
                        await fileViewModel.refreshModels()
                    } else if message.event == "model.download.error" {
                        fileViewModel.errorMessage = message.errorMessage ?? "模型下载失败。"
                    }
                }
            } catch {
                fileViewModel.errorMessage = error.localizedDescription
            }
        }
    }

    private func toggleRealtimeFromShortcut() {
        guard !isPreparingToTerminate else { return }
        if realtimeViewModel.isSessionActive {
            realtimeViewModel.stop()
            return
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
