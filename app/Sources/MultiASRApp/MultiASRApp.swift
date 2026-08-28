import SwiftUI

@main
struct MultiASRApp: App {
    var body: some Scene {
        WindowGroup("Multi-ASR") {
            ContentView()
                .frame(minWidth: 1_080, minHeight: 720)
        }
        .defaultSize(width: 1_360, height: 840)
    }
}
