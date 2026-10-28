import Foundation
import XCTest
@testable import MultiASRApp

func verifiedPolicyTestModel(
    id: String = "qwen3-asr-0.6b-fp16",
    validation: String = "smoke_passed",
    enabled: Bool = true,
    streaming: Bool = true,
    roles: [String] = ["file", "balanced"]
) -> ASRModel {
    ASRModel(id: id, displayName: id, kind: "asr", downloadState: "available", validationState: validation, expectedDownloadBytes: 1, enabled: enabled, supportsStreaming: streaming, roles: roles)
}

@MainActor
final class ModelStartupPolicyTests: XCTestCase {
    func testFileStartupRequiresExactConfirmationAndSnapshotsModelID() async throws {
        let fixture = try PolicyStartupFixture()
        let preferences = try preferences()
        preferences.fileModelSelectionMode = .manual
        let coordinator = ModelTaskCoordinator()
        let viewModel = AppViewModel(backend: fixture.client, store: try TranscriptStore(databaseURL: fixture.root.appending(path: "transcripts.sqlite3")), modelTasks: coordinator, preferences: preferences, waveformCacheDirectory: fixture.root.appending(path: "view-model-waveforms"))
        await viewModel.importFile(fixture.source).value
        await viewModel.refreshModels()
        viewModel.selectedModelID = "qwen3-asr-1.7b-fp16"
        viewModel.modelMemoryPressure = .normal
        XCTAssertTrue(viewModel.modelSelection.requiresConfirmation)
        viewModel.startTranscription()
        viewModel.startTranscription(confirmedModelID: "different-model")
        XCTAssertFalse(viewModel.isWorking)
        XCTAssertTrue(coordinator.isIdle)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.fileModelLog.path))

        viewModel.startTranscription(confirmedModelID: "qwen3-asr-1.7b-fp16")
        viewModel.selectedModelID = "qwen3-asr-0.6b-fp16"
        try await wait { FileManager.default.fileExists(atPath: fixture.fileModelLog.path) && !viewModel.isWorking }
        XCTAssertEqual(try String(contentsOf: fixture.fileModelLog, encoding: .utf8), "qwen3-asr-1.7b-fp16")
        XCTAssertTrue(coordinator.isIdle)
    }

    func testFileConfirmationCannotBypassNewMemoryPressure() async throws {
        let fixture = try PolicyStartupFixture()
        let preferences = try preferences()
        preferences.fileModelSelectionMode = .manual
        let coordinator = ModelTaskCoordinator()
        let viewModel = AppViewModel(backend: fixture.client, store: try TranscriptStore(databaseURL: fixture.root.appending(path: "transcripts.sqlite3")), modelTasks: coordinator, preferences: preferences, waveformCacheDirectory: fixture.root.appending(path: "view-model-waveforms"))
        await viewModel.importFile(fixture.source).value
        await viewModel.refreshModels()
        viewModel.selectedModelID = "qwen3-asr-1.7b-fp16"
        viewModel.modelMemoryPressure = .critical
        viewModel.startTranscription(confirmedModelID: "qwen3-asr-1.7b-fp16")
        XCTAssertFalse(viewModel.isWorking)
        XCTAssertTrue(coordinator.isIdle)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.fileModelLog.path))
        XCTAssertTrue(viewModel.errorMessage?.contains("内存") == true)
    }

    func testRealtimeModelGuardRunsBeforePermissionAndConfirmedIDIsSnapshotted() async throws {
        let fixture = try PolicyStartupFixture()
        let preferences = try preferences()
        preferences.realtimeModelSelectionMode = .manual
        let coordinator = ModelTaskCoordinator()
        let capture = PolicyMicrophoneCapture()
        let viewModel = RealtimeViewModel(backend: fixture.client, store: nil, capture: capture, modelTasks: coordinator, preferences: preferences, recordingDirectory: fixture.root.appending(path: "Recordings"))
        viewModel.models = fixture.models
        viewModel.selectedModelID = "qwen3-asr-1.7b-fp16"
        viewModel.modelMemoryPressure = .normal
        viewModel.start()
        viewModel.start(confirmedModelID: "different-model")
        XCTAssertEqual(capture.permissionCount, 0)
        XCTAssertTrue(coordinator.isIdle)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.realtimeModelLog.path))

        viewModel.start(confirmedModelID: "qwen3-asr-1.7b-fp16")
        viewModel.selectedModelID = "qwen3-asr-0.6b-fp16"
        try await wait { FileManager.default.fileExists(atPath: fixture.realtimeModelLog.path) }
        XCTAssertEqual(capture.permissionCount, 1)
        XCTAssertEqual(try String(contentsOf: fixture.realtimeModelLog, encoding: .utf8), "qwen3-asr-1.7b-fp16")
        viewModel.cancel()
        try await wait { coordinator.isIdle }
        XCTAssertEqual(capture.startCount, 0)
    }

    func testRealtimeRejectsMissingStreamingAndHighPressureBeforePermission() throws {
        let preferences = try preferences()
        let coordinator = ModelTaskCoordinator()
        let capture = PolicyMicrophoneCapture()
        let viewModel = RealtimeViewModel(backend: nil, store: nil, capture: capture, modelTasks: coordinator, preferences: preferences)
        XCTAssertFalse(viewModel.canStart)
        viewModel.start()
        viewModel.models = [verifiedPolicyTestModel(streaming: false)]
        viewModel.start()
        preferences.realtimeModelSelectionMode = .manual
        viewModel.models = [verifiedPolicyTestModel(id: "qwen3-asr-1.7b-fp16", validation: "unverified", enabled: false, roles: ["high-accuracy"])]
        viewModel.selectedModelID = "qwen3-asr-1.7b-fp16"
        viewModel.modelMemoryPressure = .warning
        viewModel.start(confirmedModelID: "qwen3-asr-1.7b-fp16")
        XCTAssertEqual(capture.permissionCount, 0)
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertTrue(coordinator.isIdle)
        XCTAssertEqual(viewModel.state, .idle)
        XCTAssertTrue(viewModel.errorMessage?.contains("内存") == true)
    }

    func testFilePressureIncreaseDuringPreparationStopsBeforeBackendLaunch() async throws {
        let fixture = try PolicyStartupFixture()
        let preferences = try preferences()
        preferences.fileModelSelectionMode = .manual
        let coordinator = ModelTaskCoordinator()
        let viewModel = AppViewModel(backend: fixture.client, store: try TranscriptStore(databaseURL: fixture.root.appending(path: "transcripts.sqlite3")), modelTasks: coordinator, preferences: preferences, waveformCacheDirectory: fixture.root.appending(path: "view-model-waveforms"))
        await viewModel.importFile(fixture.source).value
        await viewModel.refreshModels()
        viewModel.selectedModelID = "qwen3-asr-1.7b-fp16"
        viewModel.modelMemoryPressure = .normal
        viewModel.startTranscription(confirmedModelID: "qwen3-asr-1.7b-fp16")
        viewModel.modelMemoryPressure = .critical
        try await wait { !viewModel.isWorking }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.fileModelLog.path))
        XCTAssertTrue(coordinator.isIdle)
        XCTAssertTrue(viewModel.errorMessage?.contains("内存") == true)
    }

    func testRealtimePressureIncreaseWhilePermissionPendingStopsBeforeBackendLaunch() async throws {
        let fixture = try PolicyStartupFixture()
        let preferences = try preferences()
        preferences.realtimeModelSelectionMode = .manual
        let coordinator = ModelTaskCoordinator()
        let capture = PolicyMicrophoneCapture()
        let gate = PolicyPermissionGate()
        let viewModel = RealtimeViewModel(backend: fixture.client, store: nil, capture: capture, modelTasks: coordinator, preferences: preferences, recordingDirectory: fixture.root.appending(path: "Recordings"), requestMicrophonePermission: { await gate.request() })
        viewModel.models = fixture.models
        viewModel.selectedModelID = "qwen3-asr-1.7b-fp16"
        viewModel.modelMemoryPressure = .normal
        defer { gate.allow(); viewModel.cancel() }
        viewModel.start(confirmedModelID: "qwen3-asr-1.7b-fp16")
        try await wait { gate.wasRequested }
        viewModel.modelMemoryPressure = .critical
        gate.allow()
        try await wait { coordinator.isIdle }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.realtimeModelLog.path))
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertTrue(viewModel.errorMessage?.contains("内存") == true)
    }

    private func preferences() throws -> AppPreferences {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ModelStartupPolicyTests.\(UUID().uuidString)"))
        let preferences = AppPreferences(defaults: defaults)
        preferences.autoGenerateWordTimings = false
        return preferences
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !condition() {
            guard Date() < deadline else { throw PolicyStartupError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private enum PolicyStartupError: Error { case timedOut }

private final class PolicyPermissionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var requested = false
    private var allowed = false
    var wasRequested: Bool { lock.withLock { requested } }

    func request() async -> Bool {
        await withCheckedContinuation { pending in
            let resumeNow = lock.withLock {
                requested = true
                if allowed { return true }
                continuation = pending
                return false
            }
            if resumeNow { pending.resume(returning: true) }
        }
    }

    func allow() {
        let pending = lock.withLock {
            allowed = true
            let current = continuation
            continuation = nil
            return current
        }
        pending?.resume(returning: true)
    }
}

private final class PolicyMicrophoneCapture: MicrophoneCapturing, @unchecked Sendable {
    var onPCM16: (@Sendable (Data) -> Void)?
    var onError: (@Sendable (Error) -> Void)?
    private let lock = NSLock()
    private var permissionRequests = 0
    private var captureStarts = 0
    var permissionCount: Int { lock.withLock { permissionRequests } }
    var startCount: Int { lock.withLock { captureStarts } }
    func requestPermission() async -> Bool { lock.withLock { permissionRequests += 1 }; return true }
    func start(recordingURL: URL) throws { lock.withLock { captureStarts += 1 } }
    func pause() {}
    func resume() throws {}
    func stop() {}
    func waitUntilDrained() async {}
    func finishRecording() async -> RealtimeRecordingCaptureResult? { nil }
}

private struct PolicyStartupFixture {
    let root: URL
    let client: BackendClient
    let source: URL
    var fileModelLog: URL { root.appending(path: "file-model") }
    var realtimeModelLog: URL { root.appending(path: "realtime-model") }
    var models: [ASRModel] {
        [verifiedPolicyTestModel(), verifiedPolicyTestModel(id: "qwen3-asr-1.7b-fp16", validation: "unverified", enabled: false, roles: ["high-accuracy"])]
    }

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "multi-asr-policy-startup-\(UUID().uuidString)", directoryHint: .isDirectory)
        let package = root.appending(path: "src/multi_asr_backend", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data().write(to: package.appending(path: "__init__.py"))
        let script = #"""
        import json, sys
        from pathlib import Path
        root = Path(__file__).resolve().parents[2]
        args = sys.argv[1:]
        if args[0] == 'model.list':
            models = [{'id': 'qwen3-asr-0.6b-fp16', 'displayName': 'Qwen3-ASR-0.6B FP16', 'kind': 'asr', 'downloadState': 'available', 'validationState': 'smoke_passed', 'expectedDownloadBytes': 1, 'enabled': True, 'supportsStreaming': True, 'roles': ['file', 'balanced']}, {'id': 'qwen3-asr-1.7b-fp16', 'displayName': 'Qwen3-ASR-1.7B FP16', 'kind': 'asr', 'downloadState': 'available', 'validationState': 'unverified', 'expectedDownloadBytes': 1, 'enabled': False, 'supportsStreaming': True, 'roles': ['high-accuracy']}]
            print(json.dumps({'event': 'model.list.result', 'models': models}), flush=True)
        elif args[0] == 'file.probe':
            print(json.dumps({'event': 'file.probe.result', 'file': {'durationSeconds': 8, 'audioStreamCount': 1, 'videoStreamCount': 0}, 'streams': [{'index': 0, 'type': 'audio', 'codecName': 'pcm_s16le', 'channels': 1}]}), flush=True)
        elif args[0] == 'waveform.extract':
            print(json.dumps({'event': 'waveform.result', 'samples': [0.1], 'peakAmplitude': 0.1, 'startSeconds': 0, 'endSeconds': 8}), flush=True)
        elif args[0] == 'transcription.start':
            (root / 'file-model').write_text(args[args.index('--model-id') + 1])
            print(json.dumps({'event': 'transcription.started'}), flush=True)
            print(json.dumps({'event': 'transcription.complete'}), flush=True)
        elif args[0] == 'realtime.start':
            (root / 'realtime-model').write_text(args[args.index('--model-id') + 1])
            print(json.dumps({'event': 'realtime.loading', 'sessionId': 'policy-fixture'}), flush=True)
            for line in sys.stdin:
                if json.loads(line).get('command') == 'realtime.stop':
                    print(json.dumps({'event': 'realtime.complete'}), flush=True)
                    break
        """#
        try Data(script.utf8).write(to: package.appending(path: "__main__.py"))
        source = root.appending(path: "source.wav")
        try Data("fixture".utf8).write(to: source)
        let projectRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        client = BackendClient(configuration: BackendConfiguration(projectRoot: root, pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"), pythonPath: root.appending(path: "src").path))
    }
}
