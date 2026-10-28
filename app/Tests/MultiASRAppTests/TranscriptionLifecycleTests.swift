import Foundation
import XCTest
@testable import MultiASRApp

final class TranscriptionLifecycleTests: XCTestCase {
    @MainActor
    func testCanceledTranscriptionRetainsModelLockUntilBackendHasExited() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-transcription-lifecycle-tests", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let packageDirectory = root.appending(path: "src/multi_asr_backend", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
        try Data().write(to: packageDirectory.appending(path: "__init__.py"))
        let fixture = #"""
        import json, pathlib, signal, sys, time
        command = sys.argv[1]
        if command == "model.list":
            print(json.dumps({"protocolVersion": 1, "event": "model.list.result", "models": [{"id": "qwen3-asr-0.6b-fp16", "displayName": "Qwen3-ASR-0.6B FP16", "kind": "asr", "downloadState": "available", "validationState": "smoke_passed", "expectedDownloadBytes": 1, "enabled": True, "supportsStreaming": True, "roles": ["file", "balanced"]}]}), flush=True)
        elif command == "file.probe":
            print(json.dumps({"event": "file.probe.result", "file": {"durationSeconds": 8, "audioStreamCount": 1, "videoStreamCount": 0}, "streams": [{"index": 0, "type": "audio", "codecName": "pcm_s16le", "channels": 1}]}), flush=True)
        elif command == "waveform.extract":
            print(json.dumps({"event": "waveform.result", "samples": [0.1], "peakAmplitude": 0.1, "startSeconds": 0, "endSeconds": 8}), flush=True)
        elif command == "transcription.start":
            source = pathlib.Path(sys.argv[2])
            def stop(*_):
                (source.parent / "cancel-received").write_text("received")
                time.sleep(0.25)
                (source.parent / "backend-exited").write_text("exited")
                raise SystemExit(0)
            signal.signal(signal.SIGTERM, stop)
            print(json.dumps({"protocolVersion": 1, "event": "transcription.started"}), flush=True)
            (source.parent / "backend-started").write_text("started")
            time.sleep(3)
            (source.parent / "backend-exited").write_text("exited")
        """#
        try Data(fixture.utf8).write(to: packageDirectory.appending(path: "__main__.py"))
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let backend = BackendClient(configuration: BackendConfiguration(projectRoot: root, pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"), pythonPath: root.appending(path: "src").path))
        let store = try TranscriptStore(databaseURL: root.appending(path: "transcripts.sqlite3"))
        let modelTasks = ModelTaskCoordinator()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "multi-asr-transcription-lifecycle-\(UUID().uuidString)"))
        let preferences = AppPreferences(defaults: defaults)
        preferences.autoGenerateWordTimings = false
        let viewModel = AppViewModel(backend: backend, store: store, modelTasks: modelTasks, preferences: preferences, waveformCacheDirectory: root.appending(path: "view-model-waveforms"))
        let source = root.appending(path: "source.wav")
        try Data("fixture".utf8).write(to: source)
        let project = ProjectDocument(
            id: "project",
            media: ProjectMediaReference(path: source.path, displayName: source.lastPathComponent, durationSeconds: 8, fileIdentifier: nil),
            language: "en", selection: ProjectSelection(startSeconds: 0, endSeconds: 8),
            paragraphs: [], sentences: [], words: nil
        )
        try await viewModel.importProjectDocument(project, mediaURL: source)
        await viewModel.refreshModels()
        viewModel.startTranscription()
        let started = root.appending(path: "backend-started")
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: started.path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started.path))
        viewModel.cancelTranscription()
        let cancellation = root.appending(path: "cancel-received")
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: cancellation.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: cancellation.path))
        XCTAssertTrue(viewModel.isWorking)
        XCTAssertEqual(modelTasks.activeTask, .fileTranscription)
        XCTAssertFalse(modelTasks.acquire(.alignment))
        for _ in 0..<100 {
            if !viewModel.isWorking { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(viewModel.isWorking)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appending(path: "backend-exited").path))
        XCTAssertTrue(modelTasks.isIdle)
        XCTAssertEqual(viewModel.taskState, "已取消")
    }
}
