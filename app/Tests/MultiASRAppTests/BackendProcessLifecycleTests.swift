import Foundation
import XCTest
@testable import MultiASRApp

private struct BackendLifecycleFixture {
    let root: URL
    let client: BackendClient

    init(firstEvent: String, terminationDelay: Double = 0.05, terminationOutputBytes: Int = 0) throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        root = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-lifecycle-tests", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let package = root.appending(path: "src/multi_asr_backend", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data().write(to: package.appending(path: "__init__.py"))
        let encodedEvent = try JSONEncoder().encode(firstEvent)
        let eventLiteral = String(decoding: encodedEvent, as: UTF8.self)
        let script = """
        import signal
        import sys
        import time
        from pathlib import Path

        root = Path(__file__).resolve().parents[2]
        def cancel(_signal, _frame):
            if \(terminationOutputBytes):
                sys.stdout.write("x" * \(terminationOutputBytes) + "\\n")
                sys.stdout.flush()
            time.sleep(\(terminationDelay))
            (root / "exited").write_text("canceled", encoding="utf-8")
            raise SystemExit(130)

        signal.signal(signal.SIGTERM, cancel)
        signal.alarm(3)
        print(\(eventLiteral), flush=True)
        (root / "ready").write_text("ready", encoding="utf-8")
        time.sleep(2)
        (root / "exited").write_text("natural", encoding="utf-8")
        """
        try Data(script.utf8).write(to: package.appending(path: "__main__.py"))
        client = BackendClient(configuration: BackendConfiguration(
            projectRoot: root,
            pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"),
            pythonPath: root.appending(path: "src").path
        ))
    }

    var didExit: Bool {
        FileManager.default.fileExists(atPath: root.appending(path: "exited").path)
    }

    func exitReason() throws -> String {
        try String(contentsOf: root.appending(path: "exited"), encoding: .utf8)
    }
}

@MainActor
final class BackendProcessLifecycleTests: XCTestCase {
    func testMalformedJSONTerminatesRegularProcessBeforeFinishingStream() async throws {
        let fixture = try BackendLifecycleFixture(firstEvent: "not-json")
        let invocation = fixture.client.start(arguments: ["transcription.start"])
        do {
            for try await _ in invocation.events {}
            XCTFail("Malformed JSON must fail the stream")
        } catch BackendClientError.invalidJSON(let line) {
            XCTAssertEqual(line, "not-json")
            XCTAssertTrue(fixture.didExit)
        }
        await invocation.waitUntilExit()
        XCTAssertEqual(try fixture.exitReason(), "canceled")
    }

    func testMalformedJSONTerminatesInteractiveProcessBeforeFinishingStream() async throws {
        let fixture = try BackendLifecycleFixture(firstEvent: "not-json")
        let invocation = fixture.client.startInteractive(arguments: ["realtime.start"])
        do {
            for try await _ in invocation.events {}
            XCTFail("Malformed JSON must fail the stream")
        } catch BackendClientError.invalidJSON(let line) {
            XCTAssertEqual(line, "not-json")
            XCTAssertTrue(fixture.didExit)
        }
        await invocation.waitUntilExit()
        XCTAssertEqual(try fixture.exitReason(), "canceled")
    }

    func testMalformedJSONDrainsCancellationOutputLargerThanPipeCapacity() async throws {
        let fixture = try BackendLifecycleFixture(
            firstEvent: "not-json",
            terminationOutputBytes: 262_144
        )
        let invocation = fixture.client.start(arguments: ["transcription.start"])
        do {
            for try await _ in invocation.events {}
            XCTFail("Malformed JSON must fail the stream")
        } catch BackendClientError.invalidJSON(_) {
            XCTAssertTrue(fixture.didExit)
        }
        XCTAssertEqual(try fixture.exitReason(), "canceled")
    }

    func testCanceledConsumerCanWaitForActualProcessExit() async throws {
        let fixture = try BackendLifecycleFixture(
            firstEvent: #"{"event":"transcription.started"}"#,
            terminationDelay: 0.2
        )
        let invocation = fixture.client.start(arguments: ["transcription.start"])
        let consumer = Task {
            for try await _ in invocation.events {}
        }
        try await waitUntil {
            FileManager.default.fileExists(atPath: fixture.root.appending(path: "ready").path)
        }
        consumer.cancel()
        _ = try? await consumer.value
        await invocation.waitUntilExit()
        XCTAssertEqual(try fixture.exitReason(), "canceled")
    }

    func testWaitUntilExitAlsoCompletesWhenProcessCannotLaunch() async throws {
        let fixture = try BackendLifecycleFixture(firstEvent: "unused")
        let client = BackendClient(configuration: BackendConfiguration(
            projectRoot: fixture.root,
            pythonURL: fixture.root.appending(path: "missing-python"),
            pythonPath: fixture.root.appending(path: "src").path
        ))
        let invocation = client.start(arguments: ["transcription.start"])
        do {
            for try await _ in invocation.events {}
            XCTFail("Missing executable must fail the stream")
        } catch {}
        await invocation.waitUntilExit()
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !condition() {
            guard Date() < deadline else { throw WaitError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private enum WaitError: Error { case timedOut }
}

@MainActor
final class RealtimeLifecycleTests: XCTestCase {
    func testCancelWhileIdleIsAnIdempotentNoOp() {
        let coordinator = ModelTaskCoordinator()
        let viewModel = RealtimeViewModel(
            backend: nil,
            store: nil,
            modelTasks: coordinator,
            requestMicrophonePermission: { true }
        )
        viewModel.cancel()
        XCTAssertEqual(viewModel.state, .idle)
        XCTAssertTrue(coordinator.isIdle)
    }

    func testCancelKeepsModelLockUntilInteractiveProcessHasExited() async throws {
        let fixture = try BackendLifecycleFixture(
            firstEvent: #"{"event":"realtime.loading","sessionId":"fixture-session"}"#,
            terminationDelay: 0.2
        )
        let coordinator = ModelTaskCoordinator()
        let viewModel = RealtimeViewModel(
            backend: fixture.client,
            store: nil,
            modelTasks: coordinator,
            requestMicrophonePermission: { true }
        )
        viewModel.models = [verifiedPolicyTestModel()]
        viewModel.start()
        let deadline = Date().addingTimeInterval(2)
        while viewModel.state != .loading || viewModel.sessionID == nil {
            guard Date() < deadline else { throw WaitError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
        viewModel.cancel()
        XCTAssertEqual(viewModel.state, .stopping)
        XCTAssertFalse(coordinator.isIdle)
        XCTAssertFalse(coordinator.acquire(.fileTranscription))
        while !coordinator.isIdle {
            guard Date() < deadline else { throw WaitError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(fixture.didExit)
        XCTAssertEqual(try fixture.exitReason(), "canceled")
        XCTAssertEqual(viewModel.state, .stopped)
        XCTAssertTrue(viewModel.canStart)
    }

    func testFailedSessionCannotBeClearedOrReplacedBeforeArchiveSnapshot() async throws {
        let events = [
            #"{"event":"realtime.loading","sessionId":"failed-session"}"#,
            #"{"event":"realtime.segment","segmentIndex":0,"startSeconds":0,"endSeconds":1,"text":"keep this","language":"English","audioSeconds":1}"#,
            #"{"event":"realtime.error","error":{"message":"fixture failure"}}"#,
        ].joined(separator: "\n")
        let fixture = try BackendLifecycleFixture(firstEvent: events, terminationDelay: 0.2)
        let store = try TranscriptStore(databaseURL: fixture.root.appending(path: "transcripts.sqlite3"))
        try await store.saveRealtimeSession(
            id: "older-session",
            modelID: "older-model",
            durationSeconds: 1,
            segments: [RealtimeTranscriptSegment(
                id: "older-segment", startSeconds: 0, endSeconds: 1,
                text: "older text", language: "English"
            )]
        )
        let previousSessions = try await store.loadRealtimeSessions()
        let oldHistory = try XCTUnwrap(previousSessions.first)
        let coordinator = ModelTaskCoordinator()
        let viewModel = RealtimeViewModel(
            backend: fixture.client,
            store: store,
            modelTasks: coordinator,
            requestMicrophonePermission: { true }
        )
        viewModel.models = [verifiedPolicyTestModel()]
        viewModel.start()
        let deadline = Date().addingTimeInterval(3)
        while viewModel.state != .failed {
            guard Date() < deadline else { throw WaitError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(viewModel.isSessionActive)
        XCTAssertFalse(coordinator.isIdle)
        viewModel.clearTranscript()
        viewModel.loadHistory(oldHistory)
        XCTAssertEqual(viewModel.segments.map(\.text), ["keep this"])
        XCTAssertEqual(viewModel.sessionID, "failed-session")
        XCTAssertEqual(viewModel.state, .failed)
        while !coordinator.isIdle {
            guard Date() < deadline else { throw WaitError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(fixture.didExit)
        XCTAssertFalse(viewModel.isSessionActive)
        var archived = try await store.loadRealtimeSession(id: "failed-session")
        while archived == nil {
            guard Date() < deadline else { throw WaitError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
            archived = try await store.loadRealtimeSession(id: "failed-session")
        }
        XCTAssertEqual(archived?.segments.map(\.text), ["keep this"])
        XCTAssertEqual(viewModel.errorMessage, "fixture failure")
    }

    private enum WaitError: Error { case timedOut }
}
