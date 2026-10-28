import Foundation
import XCTest
@testable import MultiASRApp

private final class HistoryOnlyMicrophoneCapture: MicrophoneCapturing, @unchecked Sendable {
    var onPCM16: (@Sendable (Data) -> Void)?
    var onError: (@Sendable (Error) -> Void)?
    func requestPermission() async -> Bool { false }
    func start(recordingURL: URL) throws { throw HistoryReadFixtureError.unexpectedCapture }
    func pause() {}
    func resume() throws { throw HistoryReadFixtureError.unexpectedCapture }
    func stop() {}
    func waitUntilDrained() async {}
    func finishRecording() async -> RealtimeRecordingCaptureResult? { nil }
}

private enum HistoryReadFixtureError: Error {
    case delayedReadFailure
    case unexpectedCapture
    case timedOut
}

@MainActor
private final class HistoryReadGate {
    var heldIDs: Set<String> = []
    private var pending: [String: CheckedContinuation<Void, Error>] = [:]

    func load(store: TranscriptStore, id: String) async throws -> StoredRealtimeSession? {
        let stored = try await store.loadRealtimeSession(id: id)
        if heldIDs.contains(id) {
            // Deliberately ignore cancellation while suspended to exercise the VM's late-result guards.
            try await withCheckedThrowingContinuation { pending[id] = $0 }
        }
        return stored
    }

    func isWaiting(_ id: String) -> Bool { pending[id] != nil }

    func release(_ id: String, fails: Bool = false) {
        let continuation = pending.removeValue(forKey: id)
        if fails { continuation?.resume(throwing: HistoryReadFixtureError.delayedReadFailure) }
        else { continuation?.resume() }
    }

    func releaseAll() {
        let continuations = Array(pending.values)
        pending = [:]
        for continuation in continuations { continuation.resume() }
    }
}

@MainActor
private struct RealtimeHistoryFixture {
    let root: URL
    let store: TranscriptStore
    let gate = HistoryReadGate()
    let preferences: AppPreferences

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "multi-asr-history-race-\(UUID().uuidString)")
        store = try TranscriptStore(databaseURL: root.appending(path: "transcripts.sqlite3"))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "multi-asr-history-race-\(UUID().uuidString)"))
        preferences = AppPreferences(defaults: defaults)
        preferences.waveformDiskCacheEnabled = false
        preferences.waveformDiskCacheRetentionDays = 0
    }

    func viewModel(backend: BackendClient? = nil) -> RealtimeViewModel {
        let fixtureStore = store
        let readGate = gate
        return RealtimeViewModel(
            backend: backend, store: store, capture: HistoryOnlyMicrophoneCapture(),
            modelTasks: ModelTaskCoordinator(), preferences: preferences,
            recordingDirectory: root.appending(path: "Recordings"),
            requestMicrophonePermission: { false },
            historySessionLoader: { try await readGate.load(store: fixtureStore, id: $0) }
        )
    }

    func seed(_ id: String) async throws -> RealtimeSessionSummary {
        try await store.saveRealtimeSession(
            id: id, modelID: "model-\(id)", durationSeconds: 2,
            segments: [RealtimeTranscriptSegment(id: "\(id)-0", startSeconds: 0, endSeconds: 2, text: "Text \(id)", language: "Language \(id)")]
        )
        let stored = try await store.loadRealtimeSession(id: id)
        return try XCTUnwrap(stored).summary
    }
}

@MainActor
final class RealtimeHistoryRaceTests: XCTestCase {
    func testClearBeforeHistoryTaskStartsKeepsTranscriptEmpty() async throws {
        let fixture = try RealtimeHistoryFixture()
        let summary = try await fixture.seed("a")
        let viewModel = fixture.viewModel()
        let task = try XCTUnwrap(viewModel.loadHistory(summary))
        viewModel.clearTranscript()
        await task.value
        XCTAssertTrue(viewModel.segments.isEmpty)
        XCTAssertNil(viewModel.selectedHistoryID)
        XCTAssertNil(viewModel.errorMessage)
    }

    func testClearInvalidatesAnAlreadyPendingHistoryRead() async throws {
        let fixture = try RealtimeHistoryFixture()
        defer { fixture.gate.releaseAll() }
        let first = try await fixture.seed("visible")
        let delayed = try await fixture.seed("delayed")
        let viewModel = fixture.viewModel()
        await viewModel.loadHistory(first)?.value
        XCTAssertEqual(viewModel.confirmedText, "Text visible")
        fixture.gate.heldIDs = [delayed.id]
        let task = try XCTUnwrap(viewModel.loadHistory(delayed))
        try await waitUntil { fixture.gate.isWaiting(delayed.id) }
        viewModel.clearTranscript()
        fixture.gate.release(delayed.id)
        await task.value
        XCTAssertTrue(viewModel.segments.isEmpty)
        XCTAssertEqual(viewModel.elapsedSeconds, 0)
        XCTAssertEqual(viewModel.detectedLanguage, "等待语音")
        XCTAssertNil(viewModel.errorMessage)
    }

    func testNewerHistoryRequestWinsWhenTheOlderReadReturnsLast() async throws {
        let fixture = try RealtimeHistoryFixture()
        defer { fixture.gate.releaseAll() }
        let first = try await fixture.seed("a")
        let second = try await fixture.seed("b")
        fixture.gate.heldIDs = [first.id, second.id]
        let viewModel = fixture.viewModel()
        let oldTask = try XCTUnwrap(viewModel.loadHistory(first))
        try await waitUntil { fixture.gate.isWaiting(first.id) }
        let newTask = try XCTUnwrap(viewModel.loadHistory(second))
        try await waitUntil { fixture.gate.isWaiting(second.id) }
        fixture.gate.release(second.id)
        await newTask.value
        fixture.gate.release(first.id)
        await oldTask.value
        XCTAssertEqual(viewModel.confirmedText, "Text b")
        XCTAssertEqual(viewModel.selectedHistoryID, second.id)
        XCTAssertEqual(viewModel.sessionID, second.id)
        XCTAssertEqual(viewModel.selectedModelID, second.modelID)
        XCTAssertEqual(viewModel.detectedLanguage, "Language b")
    }

    func testClearedHistoryReadCannotPublishItsLateError() async throws {
        let fixture = try RealtimeHistoryFixture()
        defer { fixture.gate.releaseAll() }
        let summary = try await fixture.seed("a")
        fixture.gate.heldIDs = [summary.id]
        let viewModel = fixture.viewModel()
        let task = try XCTUnwrap(viewModel.loadHistory(summary))
        try await waitUntil { fixture.gate.isWaiting(summary.id) }
        viewModel.clearTranscript()
        fixture.gate.release(summary.id, fails: true)
        await task.value
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertTrue(viewModel.segments.isEmpty)
    }

    func testSupersededHistoryReadCannotPublishItsLateError() async throws {
        let fixture = try RealtimeHistoryFixture()
        defer { fixture.gate.releaseAll() }
        let first = try await fixture.seed("a")
        let second = try await fixture.seed("b")
        fixture.gate.heldIDs = [first.id]
        let viewModel = fixture.viewModel()
        let oldTask = try XCTUnwrap(viewModel.loadHistory(first))
        try await waitUntil { fixture.gate.isWaiting(first.id) }
        await viewModel.loadHistory(second)?.value
        fixture.gate.release(first.id, fails: true)
        await oldTask.value
        XCTAssertEqual(viewModel.confirmedText, "Text b")
        XCTAssertNil(viewModel.errorMessage)
    }

    func testExplicitCancellationRejectsBothLateSuccessAndLateFailure() async throws {
        for fails in [false, true] {
            let fixture = try RealtimeHistoryFixture()
            defer { fixture.gate.releaseAll() }
            let summary = try await fixture.seed("a")
            fixture.gate.heldIDs = [summary.id]
            let viewModel = fixture.viewModel()
            let task = try XCTUnwrap(viewModel.loadHistory(summary))
            try await waitUntil { fixture.gate.isWaiting(summary.id) }
            task.cancel()
            fixture.gate.release(summary.id, fails: fails)
            await task.value
            XCTAssertTrue(viewModel.segments.isEmpty)
            XCTAssertNil(viewModel.selectedHistoryID)
            XCTAssertNil(viewModel.errorMessage)
        }
    }

    func testCurrentHistoryReadReportsFailureAndPreservesVisibleTranscript() async throws {
        let fixture = try RealtimeHistoryFixture()
        defer { fixture.gate.releaseAll() }
        let visible = try await fixture.seed("visible")
        let delayed = try await fixture.seed("delayed")
        let viewModel = fixture.viewModel()
        await viewModel.loadHistory(visible)?.value
        fixture.gate.heldIDs = [delayed.id]
        let task = try XCTUnwrap(viewModel.loadHistory(delayed))
        try await waitUntil { fixture.gate.isWaiting(delayed.id) }
        fixture.gate.release(delayed.id, fails: true)
        await task.value
        XCTAssertNotNil(viewModel.errorMessage)
        XCTAssertEqual(viewModel.confirmedText, "Text visible")
        XCTAssertEqual(viewModel.selectedHistoryID, visible.id)
    }

    func testTerminationPreparationInvalidatesPendingHistoryRead() async throws {
        let fixture = try RealtimeHistoryFixture()
        defer { fixture.gate.releaseAll() }
        let summary = try await fixture.seed("a")
        fixture.gate.heldIDs = [summary.id]
        let viewModel = fixture.viewModel()
        let task = try XCTUnwrap(viewModel.loadHistory(summary))
        try await waitUntil { fixture.gate.isWaiting(summary.id) }
        let mayExit = await viewModel.prepareForTermination()
        XCTAssertTrue(mayExit)
        fixture.gate.release(summary.id)
        await task.value
        XCTAssertTrue(viewModel.segments.isEmpty)
        XCTAssertNil(viewModel.selectedHistoryID)
    }

    func testStartingSessionInvalidatesOldHistoryEvenWhenPermissionIsDenied() async throws {
        let fixture = try RealtimeHistoryFixture()
        defer { fixture.gate.releaseAll() }
        let summary = try await fixture.seed("a")
        fixture.gate.heldIDs = [summary.id]
        // Permission is injected as denied, so this executable is never launched.
        let unavailable = BackendClient(configuration: BackendConfiguration(projectRoot: fixture.root, pythonURL: fixture.root.appending(path: "no-backend"), pythonPath: fixture.root.path))
        let viewModel = fixture.viewModel(backend: unavailable)
        viewModel.models = [verifiedPolicyTestModel()]
        viewModel.modelMemoryPressure = .normal
        let task = try XCTUnwrap(viewModel.loadHistory(summary))
        try await waitUntil { fixture.gate.isWaiting(summary.id) }
        viewModel.start()
        try await waitUntil { viewModel.state == .failed && !viewModel.isSessionActive }
        let permissionError = viewModel.errorMessage
        fixture.gate.release(summary.id)
        await task.value
        XCTAssertEqual(viewModel.state, .failed)
        XCTAssertTrue(viewModel.segments.isEmpty)
        XCTAssertNil(viewModel.selectedHistoryID)
        XCTAssertEqual(viewModel.errorMessage, permissionError)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw HistoryReadFixtureError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
