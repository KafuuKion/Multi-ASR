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

@main
struct MultiASRApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("Multi-ASR") {
            ContentView()
                .frame(minWidth: 1_080, minHeight: 720)
        }
        .defaultSize(width: 1_360, height: 840)
        .windowToolbarStyle(.unified(showsTitle: true))
    }
}
