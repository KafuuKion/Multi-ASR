import AppKit
import Foundation

/// AppKit must wait for asynchronous draining and persistence. Repeated quit
/// requests share the first operation and receive one AppKit reply.
@MainActor
final class ApplicationTerminationCoordinator {
    private let prepare: @MainActor () async -> Bool
    private var task: Task<Void, Never>?
    var isPreparing: Bool { task != nil }

    init(prepare: @escaping @MainActor () async -> Bool) {
        self.prepare = prepare
    }

    func requestTermination(reply: @escaping @MainActor (Bool) -> Void) -> NSApplication.TerminateReply {
        guard task == nil else { return .terminateLater }
        task = Task { [self] in
            let allowed = await prepare()
            task = nil
            reply(allowed)
        }
        return .terminateLater
    }
}
