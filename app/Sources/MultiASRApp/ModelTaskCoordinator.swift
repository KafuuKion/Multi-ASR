import Foundation

@MainActor
final class ModelTaskCoordinator: ObservableObject {
    enum TaskKind: String, Sendable {
        case fileTranscription
        case alignment
        case realtime
        case modelDownload
        case modelDelete
        case recordingConversion
        case playbackPreparation
    }

    @Published private(set) var activeTask: TaskKind?

    @discardableResult
    func acquire(_ task: TaskKind) -> Bool {
        guard activeTask == nil else { return false }
        activeTask = task
        return true
    }

    func release(_ task: TaskKind) {
        guard activeTask == task else { return }
        activeTask = nil
    }

    var isIdle: Bool { activeTask == nil }
}
