import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private lazy var terminationCoordinator = ApplicationTerminationCoordinator {
        await AppRuntime.shared.prepareForTermination()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        _ = sender.keyWindow?.makeFirstResponder(nil)
        return terminationCoordinator.requestTermination { allowed in
            sender.reply(toApplicationShouldTerminate: allowed)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        AppRuntime.shared.installApplicationServices()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        AppRuntime.shared.showMainWindow()
        return true
    }
}

private struct MainWindowSceneBridge: View {
    @Environment(\.openWindow) private var openWindow
    let runtime: AppRuntime

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                runtime.registerMainWindowOpener {
                    openWindow(id: "main")
                }
            }
    }
}

private struct MultiASRCommands: Commands {
    let runtime: AppRuntime

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("设置…") {
                runtime.perform(.openSettings)
            }
            .keyboardShortcut(",", modifiers: .command)
        }

        CommandGroup(replacing: .saveItem) {
            Button("保存工程") {
                runtime.perform(.saveProject)
            }
            .keyboardShortcut("s", modifiers: .command)
            Button("工程另存为…") {
                runtime.perform(.saveProjectAs)
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            Button("导出…") {
                runtime.perform(.export)
            }
            .keyboardShortcut("s", modifiers: [.command, .option])
        }

        CommandMenu("工作区") {
            Button("文件转录") { runtime.perform(.selectWorkspace(.fileTranscription)) }
                .keyboardShortcut("1", modifiers: .command)
            Button("实时转录") { runtime.perform(.selectWorkspace(.realtime)) }
                .keyboardShortcut("2", modifiers: .command)
            Button("历史记录") { runtime.perform(.selectWorkspace(.history)) }
                .keyboardShortcut("3", modifiers: .command)
            Button("模型管理") { runtime.perform(.selectWorkspace(.models)) }
                .keyboardShortcut("4", modifiers: .command)
            Button("设置") { runtime.perform(.selectWorkspace(.settings)) }
                .keyboardShortcut("5", modifiers: .command)
            Button("歌词打轴") { runtime.perform(.selectWorkspace(.karaoke)) }
                .keyboardShortcut("6", modifiers: .command)
        }

        CommandMenu("条目") {
            Button("选择上一个条目") {
                runtime.perform(.selectPreviousItem)
            }
            .keyboardShortcut(.leftArrow, modifiers: .command)
            Button("选择下一个条目") {
                runtime.perform(.selectNextItem)
            }
            .keyboardShortcut(.rightArrow, modifiers: .command)
            Divider()
            Button("向后插入条目") {
                runtime.perform(.insertItemAfter)
            }
            .keyboardShortcut("i", modifiers: .command)
        }
    }
}

@main
struct MultiASRApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Multi-ASR", id: "main") {
            ContentView()
                .frame(minWidth: 360, minHeight: 560)
                .background(MainWindowSceneBridge(runtime: .shared))
        }
        .defaultSize(width: 1_360, height: 840)
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands {
            MultiASRCommands(runtime: .shared)
        }
    }
}
