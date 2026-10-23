import Darwin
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

private struct MetadataProcessFixture {
    let root: URL
    let client: BackendClient

    init(delay: Double? = nil, ignoreTermination: Bool = false, timeout: Double = 0.05, grace: Double = 0.05, waitForMalformedJSON: Bool = false) throws {
        root = FileManager.default.temporaryDirectory.appending(path: "multi-asr-metadata-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let executable = root.appending(path: "fake-python")
        let pidPath = root.appending(path: "pid").path.replacingOccurrences(of: "'", with: "'\\''")
        let releasePath = root.appending(path: "release-invalid-json").path.replacingOccurrences(of: "'", with: "'\\''")
        let behavior: String
        if waitForMalformedJSON {
            behavior = """
            while [ ! -f '\(releasePath)' ]; do /bin/sleep 0.01; done
            printf '%s\\n' 'not-json'
            exec /bin/sleep 2
            """
        } else {
            behavior = delay.map { "exec /bin/sleep \($0)" } ?? #"printf '{"event":"%s.result"}\n' "$3""#
        }
        let script = """
        #!/bin/sh
        \(ignoreTermination ? "trap '' TERM" : "")
        printf '%s\\n' "$$" > '\(pidPath)'
        \(behavior)
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        client = BackendClient(
            configuration: BackendConfiguration(projectRoot: root, pythonURL: executable, pythonPath: root.path),
            metadataTimeoutSeconds: timeout,
            metadataTerminationGraceSeconds: grace
        )
    }

    func processID() throws -> Int32 {
        let value = try String(contentsOf: root.appending(path: "pid"), encoding: .utf8)
        return try XCTUnwrap(Int32(value.trimmingCharacters(in: .whitespacesAndNewlines)))
    }
}

@MainActor
final class BackendProcessLifecycleTests: XCTestCase {
    func testMetadataCommandsTimeoutWithoutReportingUserCancellation() async throws {
        for command in ["doctor", "model.list", "file.probe"] {
            let fixture = try MetadataProcessFixture(delay: 2)
            let invocation = fixture.client.start(arguments: [command])
            var eventNames: [String] = []
            do {
                for try await event in invocation.events { eventNames.append(event.event) }
                XCTFail("\(command) must time out")
            } catch BackendClientError.metadataTimeout(let timedOutCommand) {
                XCTAssertEqual(timedOutCommand, command)
            }
            await invocation.waitUntilExit()
            XCTAssertFalse(eventNames.contains(where: { $0.hasSuffix(".canceled") }))
        }
    }

    func testFastMetadataCommandsCompleteAndCancelTheirWatchdogs() async throws {
        let fixture = try MetadataProcessFixture(timeout: 1)
        for command in ["doctor", "model.list", "file.probe"] {
            let invocation = fixture.client.start(arguments: [command])
            var eventNames: [String] = []
            for try await event in invocation.events { eventNames.append(event.event) }
            await invocation.waitUntilExit()
            XCTAssertEqual(eventNames, ["\(command).result"])
        }
        try await Task.sleep(for: .milliseconds(1100))
    }

    func testMetadataTimeoutWaitsForKillGraceAndLeavesAnotherInvocationRunning() async throws {
        let companionFixture = try MetadataProcessFixture(delay: 10, timeout: 0.01)
        let companion = companionFixture.client.start(arguments: ["transcription.start"])
        defer { companion.cancel() }
        try await waitUntil { FileManager.default.fileExists(atPath: companionFixture.root.appending(path: "pid").path) }
        let companionPID = try companionFixture.processID()

        // Start the ignored-TERM child before arming this focused grace-period check.
        // Separate end-to-end tests cover deadlines that expire before the child is ready.
        let fixture = try MetadataProcessFixture(delay: 10, ignoreTermination: true)
        let process = Process()
        process.executableURL = fixture.root.appending(path: "fake-python")
        let handle = BackendProcessHandle()
        try process.run()
        handle.attach(process)
        let reap = Task.detached {
            process.waitUntilExit()
            handle.detach()
        }
        try await waitUntil { FileManager.default.fileExists(atPath: fixture.root.appending(path: "pid").path) }
        let started = Date()
        handle.scheduleMetadataTimeout(for: process, command: "file.probe", after: 0.05, terminationGrace: 0.15)
        await handle.waitUntilExit()
        await reap.value
        XCTAssertEqual(handle.timedOutMetadataCommand, "file.probe")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.18, "waitUntilExit must include the TERM grace and actual exit")
        XCTAssertFalse(isProcessRunning(try fixture.processID()))
        XCTAssertTrue(isProcessRunning(companionPID), "A metadata deadline must not terminate another invocation")
        companion.cancel()
        await companion.waitUntilExit()
    }

    func testLongRunningTasksDoNotReceiveMetadataDeadline() async throws {
        let fixture = try MetadataProcessFixture(delay: 0.12, timeout: 0.01, grace: 0.01)
        for command in ["waveform.extract", "transcription.start", "alignment.start", "model.download"] {
            let invocation = fixture.client.start(arguments: [command])
            for try await _ in invocation.events {}
            await invocation.waitUntilExit()
        }
        let realtime = fixture.client.startInteractive(arguments: ["realtime.start"])
        for try await _ in realtime.events {}
        await realtime.waitUntilExit()
    }

    func testUserCanceledMetadataRemainsAUserCancellation() async throws {
        let fixture = try MetadataProcessFixture(delay: 10, timeout: 15)
        let invocation = fixture.client.start(arguments: ["model.list"])
        try await waitUntil { FileManager.default.fileExists(atPath: fixture.root.appending(path: "pid").path) }
        invocation.cancel()
        var cancellationReason: String?
        for try await event in invocation.events {
            if event.event.hasSuffix(".canceled") { cancellationReason = event["reason"]?.stringValue }
        }
        await invocation.waitUntilExit()
        XCTAssertEqual(cancellationReason, "user")
    }

    func testIgnoredTERMMetadataUserCancellationHasBoundedCleanupWithoutBecomingATimeout() async throws {
        for command in ["doctor", "model.list", "file.probe"] {
            let fixture = try MetadataProcessFixture(delay: 2, ignoreTermination: true, timeout: 15)
            let invocation = fixture.client.start(arguments: [command])
            try await waitUntil { FileManager.default.fileExists(atPath: fixture.root.appending(path: "pid").path) }
            let pid = try fixture.processID()
            XCTAssertTrue(isProcessRunning(pid))
            let started = Date()
            invocation.cancel()
            var reasons: [String] = []
            for try await event in invocation.events {
                if event.event.hasSuffix(".canceled"), let reason = event["reason"]?.stringValue { reasons.append(reason) }
            }
            await invocation.waitUntilExit()
            XCTAssertEqual(reasons, ["user"], command)
            XCTAssertFalse(isProcessRunning(pid), command)
            XCTAssertLessThan(Date().timeIntervalSince(started), 1.5, "Cancellation must not wait for the fake's 2-second natural exit")
        }
    }

    func testIgnoredTERMMetadataProtocolFailureRetainsInvalidJSONAfterBoundedCleanup() async throws {
        for command in ["doctor", "model.list", "file.probe"] {
            let fixture = try MetadataProcessFixture(ignoreTermination: true, timeout: 15, waitForMalformedJSON: true)
            let invocation = fixture.client.start(arguments: [command])
            try await waitUntil { FileManager.default.fileExists(atPath: fixture.root.appending(path: "pid").path) }
            let pid = try fixture.processID()
            let started = Date()
            try Data().write(to: fixture.root.appending(path: "release-invalid-json"))
            do {
                for try await _ in invocation.events {}
                XCTFail("The released malformed JSON must fail: \(command)")
            } catch BackendClientError.invalidJSON(let line) {
                XCTAssertEqual(line, "not-json")
            }
            await invocation.waitUntilExit()
            XCTAssertFalse(isProcessRunning(pid), command)
            XCTAssertLessThan(Date().timeIntervalSince(started), 1.5, "Protocol cleanup must not wait for the fake's 2-second natural exit")
        }
    }

    func testMetadataCancellationBeforeAttachStillEscalatesWithoutChangingItsReason() async throws {
        let fixture = try MetadataProcessFixture(delay: 10, ignoreTermination: true)
        let process = Process()
        process.executableURL = fixture.root.appending(path: "fake-python")
        let handle = BackendProcessHandle(metadataTerminationGraceSeconds: 0.05)
        try process.run()
        let reap = Task.detached {
            process.waitUntilExit()
            handle.detach()
        }
        try await waitUntil { FileManager.default.fileExists(atPath: fixture.root.appending(path: "pid").path) }
        XCTAssertTrue(process.isRunning)
        handle.cancel()
        let started = Date()
        handle.attach(process)
        await handle.waitUntilExit()
        await reap.value
        XCTAssertTrue(handle.wasCancellationRequested)
        XCTAssertNil(handle.timedOutMetadataCommand)
        XCTAssertFalse(isProcessRunning(try fixture.processID()))
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
    }

    func testKaraokeCommandsCanceledBeforeAnyBackendEventUseKaraokeCancellation() async throws {
        for command in ["karaoke.export", "karaoke.render"] {
            let fixture = try MetadataProcessFixture(delay: 2)
            let invocation = fixture.client.start(arguments: [command])
            // Cancel immediately, including when the invocation has not attached its Process yet.
            invocation.cancel()
            var eventNames: [String] = []
            var reason: String?
            for try await event in invocation.events {
                eventNames.append(event.event)
                reason = event["reason"]?.stringValue
            }
            await invocation.waitUntilExit()
            XCTAssertEqual(eventNames, ["karaoke.canceled"], command)
            XCTAssertEqual(reason, "user", command)
            // A canceled child can exit before its shell body gets as far as writing this marker.
            if FileManager.default.fileExists(atPath: fixture.root.appending(path: "pid").path) {
                XCTAssertFalse(isProcessRunning(try fixture.processID()), command)
            }
        }
    }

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

    private func isProcessRunning(_ pid: Int32) -> Bool {
        Darwin.kill(pid, 0) == 0 || errno == EPERM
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
