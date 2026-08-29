import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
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

@main
struct MultiASRApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Multi-ASR", id: "main") {
            ContentView()
                .frame(minWidth: 1_080, minHeight: 720)
                .background(MainWindowSceneBridge(runtime: .shared))
        }
        .defaultSize(width: 1_360, height: 840)
        .windowToolbarStyle(.unified(showsTitle: true))
    }
}
