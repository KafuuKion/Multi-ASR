import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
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
