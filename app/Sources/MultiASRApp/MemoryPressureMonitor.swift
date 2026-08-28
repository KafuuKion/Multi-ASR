import Foundation

@MainActor
final class MemoryPressureMonitor: ObservableObject {
    @Published private(set) var label = "正常"
    @Published private(set) var isElevated = false

    private let source: DispatchSourceMemoryPressure

    init() {
        source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
        source.resume()
    }

    private func refresh() {
        let event = source.data
        if event.contains(.critical) {
            label = "严重：请停止新任务"
            isElevated = true
        } else if event.contains(.warning) {
            label = "偏高：建议使用 0.6B"
            isElevated = true
        } else {
            label = "正常"
            isElevated = false
        }
    }
}
