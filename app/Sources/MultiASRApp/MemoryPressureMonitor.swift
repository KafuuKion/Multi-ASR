import Foundation
import Darwin

@MainActor
final class MemoryPressureMonitor: ObservableObject {
    @Published private(set) var label = "正常"
    @Published private(set) var isElevated = false
    @Published private(set) var level = ModelMemoryPressureLevel.unknown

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
        refreshInitialPressure()
        source.resume()
    }

    private func refresh() {
        let event = source.data
        if event.contains(.critical) {
            level = .critical
            label = "严重：请停止新任务"
            isElevated = true
        } else if event.contains(.warning) {
            level = .warning
            label = "偏高：建议使用 0.6B"
            isElevated = true
        } else {
            level = .normal
            label = "正常"
            isElevated = false
        }
    }

    private func refreshInitialPressure() {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &value, &size, nil, 0) == 0 else {
            label = "尚未获取系统状态"
            return
        }
        if value == Int32(DispatchSource.MemoryPressureEvent.critical.rawValue) {
            level = .critical
            label = "严重：请停止新任务"
            isElevated = true
        } else if value == Int32(DispatchSource.MemoryPressureEvent.warning.rawValue) {
            level = .warning
            label = "偏高：建议使用0.6B"
            isElevated = true
        } else if value == Int32(DispatchSource.MemoryPressureEvent.normal.rawValue) {
            level = .normal
        } else {
            label = "尚未获取系统状态"
        }
    }
}
