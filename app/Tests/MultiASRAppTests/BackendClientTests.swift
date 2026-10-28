import Foundation
import XCTest
@testable import MultiASRApp

final class BackendClientTests: XCTestCase {
    func testModelListReturnsAvailableASRModel() async throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let projectRoot = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let configuration = BackendConfiguration(
            projectRoot: projectRoot,
            pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"),
            pythonPath: projectRoot.appending(path: "backend/src").path
        )
        let client = BackendClient(configuration: configuration)
        var result: BackendMessage?

        for try await message in client.events(arguments: ["model.list"]) {
            if message.event == "model.list.result" {
                result = message
            }
        }

        let models = try XCTUnwrap(result?["models"]?.arrayValue)
        let asr = try XCTUnwrap(models.first { model in
            model.objectValue?["id"]?.stringValue == "qwen3-asr-0.6b-fp16"
        }?.objectValue)
        XCTAssertEqual(asr["downloadState"]?.stringValue, "available")
        XCTAssertEqual(asr["validationState"]?.stringValue, "smoke_passed")
    }

    func testActualBackendExtractsWaveform() async throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let projectRoot = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sample = projectRoot.appending(path: ".tmp/smoke-english.aiff")
        let client = BackendClient(
            configuration: BackendConfiguration(
                projectRoot: projectRoot,
                pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"),
                pythonPath: projectRoot.appending(path: "backend/src").path
            )
        )
        var samples: [JSONValue] = []

        for try await message in client.events(
            arguments: ["waveform.extract", sample.path, "--samples", "160"]
        ) {
            if message.event == "waveform.result" {
                samples = message["samples"]?.arrayValue ?? []
            }
        }

        XCTAssertEqual(samples.count, 160)
    }

    func testActualBackendTranscribesSmokeSample() async throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let projectRoot = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sample = projectRoot.appending(path: ".tmp/smoke-english.aiff")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sample.path))
        let client = BackendClient(
            configuration: BackendConfiguration(
                projectRoot: projectRoot,
                pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"),
                pythonPath: projectRoot.appending(path: "backend/src").path
            )
        )
        var eventNames: [String] = []
        var transcript = ""

        for try await message in client.events(
            arguments: [
                "transcription.start", sample.path,
                "--model-id", "qwen3-asr-0.6b-fp16",
                "--start-seconds", "0",
                "--end-seconds", "4.773",
            ]
        ) {
            eventNames.append(message.event)
            if message.event == "transcription.complete" {
                transcript = message["text"]?.stringValue ?? ""
            }
        }

        XCTAssertTrue(eventNames.contains("transcription.started"))
        XCTAssertTrue(eventNames.contains("transcription.segment"))
        XCTAssertEqual(eventNames.last, "transcription.complete")
        XCTAssertFalse(transcript.isEmpty)
    }

    func testCancelableInvocationTerminatesChildAndReceivesCanceledEvent() async throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let projectRoot = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixtureRoot = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-cancel-tests", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let packageDirectory = fixtureRoot
            .appending(path: "src", directoryHint: .isDirectory)
            .appending(path: "multi_asr_backend", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
        try Data().write(to: packageDirectory.appending(path: "__init__.py"))
        let script = """
        import json
        import signal
        import time

        def cancel(_signum, _frame):
            print(json.dumps({"protocolVersion": 1, "event": "transcription.canceled", "reason": "user"}), flush=True)
            raise SystemExit(130)

        signal.signal(signal.SIGTERM, cancel)
        print(json.dumps({"protocolVersion": 1, "event": "transcription.started"}), flush=True)
        for _ in range(100):
            time.sleep(0.01)
        """
        try Data(script.utf8).write(to: packageDirectory.appending(path: "__main__.py"))

        let client = BackendClient(
            configuration: BackendConfiguration(
                projectRoot: fixtureRoot,
                pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"),
                pythonPath: fixtureRoot.appending(path: "src").path
            )
        )
        let invocation = client.start(arguments: ["transcription.start", "/tmp/fake.wav"])
        var eventNames: [String] = []
        for try await message in invocation.events {
            eventNames.append(message.event)
            if message.event == "transcription.started" {
                invocation.cancel()
            }
        }

        XCTAssertEqual(eventNames, ["transcription.started", "transcription.canceled"])
    }


}


final class ActiveSegmentTests: XCTestCase {
    func testPlaybackPositionUsesMostRecentSegmentAcrossGaps() {
        let segments = [
            TranscriptSegment(id: "first", startSeconds: 1, endSeconds: 2, text: "A", language: "English"),
            TranscriptSegment(id: "second", startSeconds: 4, endSeconds: 5, text: "B", language: "English"),
        ]

        XCTAssertNil(AppViewModel.activeSegmentID(in: segments, at: 0.5))
        XCTAssertEqual(AppViewModel.activeSegmentID(in: segments, at: 1.5), "first")
        XCTAssertEqual(AppViewModel.activeSegmentID(in: segments, at: 3.0), "first")
        XCTAssertEqual(AppViewModel.activeSegmentID(in: segments, at: 4.5), "second")
    }
}


@MainActor
final class PlaybackControllerTests: XCTestCase {
    func testPlaybackRateChangesWithoutRecursiveMutation() {
        let playback = PlaybackController()

        playback.setPlaybackRate(0.5)
        XCTAssertEqual(playback.playbackRate, 0.5)
        playback.setPlaybackRate(1.0)
        XCTAssertEqual(playback.playbackRate, 1.0)
        playback.setPlaybackRate(4.0)
        XCTAssertEqual(playback.playbackRate, 3.0)
    }
}


final class TimestampFormattingTests: XCTestCase {
    func testAllDisplayPrecisionsRoundWithoutChangingSourceTime() {
        let value = 3_661.2786
        XCTAssertEqual(AppViewModel.formatTimestamp(value, precision: .seconds), "01:01:01")
        XCTAssertEqual(AppViewModel.formatTimestamp(value, precision: .hundredMilliseconds), "01:01:01.3")
        XCTAssertEqual(AppViewModel.formatTimestamp(value, precision: .tenMilliseconds), "01:01:01.28")
        XCTAssertEqual(AppViewModel.formatTimestamp(value, precision: .milliseconds), "01:01:01.279")
    }
}

@MainActor
final class AppViewModelIntegrationTests: XCTestCase {
    enum WaitError: Error { case timedOut(String) }

    func testImportAndTranscribeThroughAppViewModel() async throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let projectRoot = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sample = projectRoot.appending(path: ".tmp/smoke-english.aiff")
        let database = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-view-model-tests", directoryHint: .isDirectory)
            .appending(path: "\(UUID().uuidString).sqlite3")
        let backend = BackendClient(
            configuration: BackendConfiguration(
                projectRoot: projectRoot,
                pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"),
                pythonPath: projectRoot.appending(path: "backend/src").path
            )
        )
        let viewModel = AppViewModel(
            backend: backend,
            store: try TranscriptStore(databaseURL: database),
            preferences: try makeIsolatedAppPreferences(),
            waveformCacheDirectory: database.deletingPathExtension().appending(path: "view-model-waveforms")
        )

        viewModel.importFile(sample)
        try await waitUntil("file import", timeout: 8) { viewModel.canTranscribe }
        try await waitUntil("waveform", timeout: 8) { viewModel.waveformSamples.count == 4_774 }
        viewModel.startTranscription()
        try await waitUntil("transcription", timeout: 20) { !viewModel.isWorking }

        XCTAssertEqual(viewModel.taskState, "转录完成")
        XCTAssertFalse(viewModel.segments.isEmpty)
        XCTAssertEqual(viewModel.progress, 1)
    }

    func testWaveformExtractionWhilePlaybackHasFileOpen() async throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let projectRoot = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sample = projectRoot.appending(path: ".tmp/smoke-english.aiff")
        let database = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-playback-waveform-tests", directoryHint: .isDirectory)
            .appending(path: "\(UUID().uuidString).sqlite3")
        let backend = BackendClient(
            configuration: BackendConfiguration(
                projectRoot: projectRoot,
                pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"),
                pythonPath: projectRoot.appending(path: "backend/src").path
            )
        )
        let playback = PlaybackController()
        let viewModel = AppViewModel(
            backend: backend,
            store: try TranscriptStore(databaseURL: database),
            preferences: try makeIsolatedAppPreferences(),
            waveformCacheDirectory: database.deletingPathExtension().appending(path: "view-model-waveforms")
        )

        playback.load(sample)
        viewModel.importFile(sample)
        try await waitUntil("waveform", timeout: 8) {
            viewModel.waveformSamples.count == 4_774 && viewModel.taskState == "准备就绪"
        }

        XCTAssertEqual(viewModel.waveformState, "已读取波形")
        XCTAssertEqual(viewModel.taskState, "准备就绪")
        XCTAssertTrue(viewModel.canTranscribe)
    }

    func testTranscriptionWaitsForWaveformExtraction() async throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixtureRoot = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-waveform-gate-tests", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let packageDirectory = fixtureRoot
            .appending(path: "src", directoryHint: .isDirectory)
            .appending(path: "multi_asr_backend", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
        try Data().write(to: packageDirectory.appending(path: "__init__.py"))
        let script = #"""
        import json
        import sys
        import time

        command = sys.argv[1]
        if command == "model.list":
            event = {
                "protocolVersion": 1,
                "event": "model.list.result",
                "models": [{
                    "id": "qwen3-asr-0.6b-fp16",
                    "displayName": "Qwen3-ASR-0.6B · FP16",
                    "kind": "asr",
                    "downloadState": "available",
                    "validationState": "smoke_passed",
                    "expectedDownloadBytes": 1,
                    "enabled": True,
                    "supportsStreaming": True,
                    "roles": ["file", "realtime"],
                }],
            }
        elif command == "file.probe":
            event = {
                "protocolVersion": 1,
                "event": "file.probe.result",
                "file": {"durationSeconds": 4.0, "audioStreamCount": 1, "videoStreamCount": 0},
                "streams": [{"index": 0, "type": "audio", "codecName": "pcm_s16le", "channels": 1}],
            }
        elif command == "waveform.extract":
            time.sleep(0.6)
            event = {
                "protocolVersion": 1,
                "event": "waveform.result",
                "samples": [0.25] * 160,
            }
        else:
            raise SystemExit(2)
        print(json.dumps(event), flush=True)
        """#
        try Data(script.utf8).write(to: packageDirectory.appending(path: "__main__.py"))
        let sample = fixtureRoot.appending(path: "sample.aiff")
        try Data("fixture".utf8).write(to: sample)
        let viewModel = AppViewModel(
            backend: BackendClient(
                configuration: BackendConfiguration(
                    projectRoot: fixtureRoot,
                    pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"),
                    pythonPath: fixtureRoot.appending(path: "src").path
                )
            ),
            store: try TranscriptStore(
                databaseURL: fixtureRoot.appending(path: "transcripts.sqlite3")
            ),
            preferences: try makeIsolatedAppPreferences(),
            waveformCacheDirectory: fixtureRoot.appending(path: "view-model-waveforms")
        )

        viewModel.importFile(sample)
        try await waitUntil("waveform start", timeout: 3) {
            viewModel.taskState == "正在读取波形"
        }
        XCTAssertFalse(viewModel.canTranscribe)
        try await waitUntil("waveform complete", timeout: 3) {
            viewModel.waveformState == "已读取波形" && viewModel.canTranscribe
        }

        XCTAssertEqual(viewModel.waveformSamples.count, 160)
        XCTAssertEqual(viewModel.taskState, "准备就绪")
    }

    func testShortChunksStreamBeforeCompletionAndUseUniqueIDsAcrossDocuments() async throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixtureRoot = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-streaming-id-tests", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let packageDirectory = fixtureRoot
            .appending(path: "src", directoryHint: .isDirectory)
            .appending(path: "multi_asr_backend", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
        try Data().write(to: packageDirectory.appending(path: "__init__.py"))
        let script = #"""
        import json
        import sys
        import time
        from pathlib import Path

        command = sys.argv[1]
        if command == "model.list":
            print(json.dumps({
                "protocolVersion": 1,
                "event": "model.list.result",
                "models": [{
                    "id": "qwen3-asr-0.6b-fp16",
                    "displayName": "Qwen3-ASR-0.6B · FP16",
                    "kind": "asr",
                    "downloadState": "available",
                    "validationState": "smoke_passed",
                    "expectedDownloadBytes": 1,
                    "enabled": True,
                    "supportsStreaming": True,
                    "roles": ["file", "realtime"],
                }],
            }), flush=True)
        elif command == "file.probe":
            print(json.dumps({
                "protocolVersion": 1,
                "event": "file.probe.result",
                "file": {"durationSeconds": 60.0},
            }), flush=True)
        elif command == "waveform.extract":
            print(json.dumps({
                "protocolVersion": 1,
                "event": "waveform.result",
                "samples": [0.25] * 160,
            }), flush=True)
        elif command == "transcription.start":
            calls = Path(__file__).resolve().parents[2] / "transcription-arguments.txt"
            with calls.open("a", encoding="utf-8") as handle:
                handle.write(json.dumps(sys.argv[1:]) + "\n")
            print(json.dumps({
                "protocolVersion": 1,
                "event": "transcription.started",
            }), flush=True)
            print(json.dumps({
                "protocolVersion": 1,
                "event": "transcription.segment",
                "segmentIndex": 0,
                "startSeconds": 0.0,
                "endSeconds": 2.0,
                "text": Path(sys.argv[2]).name,
                "language": "Japanese",
            }), flush=True)
            time.sleep(0.4)
            print(json.dumps({
                "protocolVersion": 1,
                "event": "transcription.complete",
                "text": Path(sys.argv[2]).name,
            }), flush=True)
        else:
            raise SystemExit(2)
        """#
        try Data(script.utf8).write(to: packageDirectory.appending(path: "__main__.py"))
        let firstFile = fixtureRoot.appending(path: "first.wav")
        let secondFile = fixtureRoot.appending(path: "second.wav")
        try Data("first".utf8).write(to: firstFile)
        try Data("second".utf8).write(to: secondFile)
        let viewModel = AppViewModel(
            backend: BackendClient(
                configuration: BackendConfiguration(
                    projectRoot: fixtureRoot,
                    pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"),
                    pythonPath: fixtureRoot.appending(path: "src").path
                )
            ),
            store: try TranscriptStore(
                databaseURL: fixtureRoot.appending(path: "transcripts.sqlite3")
            ),
            preferences: try makeIsolatedAppPreferences(),
            waveformCacheDirectory: fixtureRoot.appending(path: "view-model-waveforms")
        )

        viewModel.importFile(firstFile)
        try await waitUntil("first import", timeout: 3) { viewModel.canTranscribe }
        viewModel.startTranscription()
        try await waitUntil("first streamed segment", timeout: 3) {
            viewModel.isWorking && viewModel.segments.count == 1
        }
        let firstID = try XCTUnwrap(viewModel.segments.first?.id)
        try await waitUntil("first save", timeout: 3) {
            !viewModel.isWorking && viewModel.revisions.count == 1
        }
        XCTAssertNil(viewModel.errorMessage)

        viewModel.importFile(secondFile)
        try await waitUntil("second import", timeout: 3) { viewModel.canTranscribe }
        viewModel.startTranscription()
        try await waitUntil("second streamed segment", timeout: 3) {
            viewModel.isWorking && viewModel.segments.count == 1
        }
        let secondID = try XCTUnwrap(viewModel.segments.first?.id)
        try await waitUntil("second save", timeout: 3) {
            !viewModel.isWorking && viewModel.revisions.count == 1
        }

        XCTAssertNotEqual(firstID, secondID)
        XCTAssertNil(viewModel.errorMessage)
        let calls = try String(
            contentsOf: fixtureRoot.appending(path: "transcription-arguments.txt"),
            encoding: .utf8
        ).split(separator: "\n")
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(calls.allSatisfy { $0.contains("\"--chunk-seconds\", \"30\"") })
    }

    func testAutoAlignmentUsesStartSnapshotAndRunsAfterTranscriptionLockRelease() async throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixtureRoot = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-auto-alignment-tests", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let packageDirectory = fixtureRoot
            .appending(path: "src", directoryHint: .isDirectory)
            .appending(path: "multi_asr_backend", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
        try Data().write(to: packageDirectory.appending(path: "__init__.py"))
        let script = #"""
        import json
        import sys
        import time
        from pathlib import Path

        command = sys.argv[1]
        log = Path(__file__).resolve().parents[2] / "commands.log"
        with log.open("a", encoding="utf-8") as handle:
            handle.write(command + "\n")
        if command == "model.list":
            print(json.dumps({
                "protocolVersion": 1,
                "event": "model.list.result",
                "models": [
                    {
                        "id": "qwen3-asr-0.6b-fp16", "displayName": "ASR", "kind": "asr",
                        "downloadState": "available", "validationState": "smoke_passed",
                        "expectedDownloadBytes": 1, "enabled": True,
                        "supportsStreaming": True, "roles": ["file"],
                    },
                    {
                        "id": "qwen3-forced-aligner-0.6b-fp16", "displayName": "Aligner",
                        "kind": "aligner", "downloadState": "available",
                        "validationState": "smoke_passed", "expectedDownloadBytes": 1,
                        "enabled": False, "supportsStreaming": False,
                        "roles": ["word-timestamps"],
                    },
                ],
            }), flush=True)
        elif command == "file.probe":
            print(json.dumps({
                "protocolVersion": 1, "event": "file.probe.result",
                "file": {"durationSeconds": 4.0, "audioStreamCount": 1, "videoStreamCount": 0},
                "streams": [{"index": 0, "type": "audio", "codecName": "pcm_s16le", "sampleRateHz": 16000, "channels": 1}],
            }), flush=True)
        elif command == "waveform.extract":
            print(json.dumps({
                "protocolVersion": 1, "event": "waveform.result", "samples": [0.25] * 160,
            }), flush=True)
        elif command == "transcription.start":
            print(json.dumps({"protocolVersion": 1, "event": "transcription.started"}), flush=True)
            time.sleep(0.2)
            print(json.dumps({
                "protocolVersion": 1, "event": "transcription.segment",
                "startSeconds": 0.0, "endSeconds": 1.0,
                "text": "hello", "language": "English",
            }), flush=True)
            print(json.dumps({
                "protocolVersion": 1, "event": "transcription.complete", "text": "hello",
            }), flush=True)
        elif command == "alignment.start":
            print(json.dumps({
                "protocolVersion": 1, "event": "alignment.word",
                "startSeconds": 0.0, "endSeconds": 1.0, "text": "hello",
            }), flush=True)
            print(json.dumps({
                "protocolVersion": 1, "event": "alignment.complete", "wordCount": 1,
            }), flush=True)
        else:
            raise SystemExit(2)
        """#
        try Data(script.utf8).write(to: packageDirectory.appending(path: "__main__.py"))
        let sample = fixtureRoot.appending(path: "sample.wav")
        try Data("fixture".utf8).write(to: sample)
        let suiteName = "AppViewModelAutoAlignment.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = AppPreferences(defaults: defaults)
        let viewModel = AppViewModel(
            backend: BackendClient(
                configuration: BackendConfiguration(
                    projectRoot: fixtureRoot,
                    pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"),
                    pythonPath: fixtureRoot.appending(path: "src").path
                )
            ),
            store: try TranscriptStore(
                databaseURL: fixtureRoot.appending(path: "transcripts.sqlite3")
            ),
            preferences: preferences,
            waveformCacheDirectory: fixtureRoot.appending(path: "view-model-waveforms")
        )

        viewModel.importFile(sample)
        try await waitUntil("auto alignment import", timeout: 3) { viewModel.canTranscribe }
        viewModel.startTranscription()
        try await waitUntil("auto alignment transcription start", timeout: 3) {
            viewModel.taskState == "正在加载模型并识别"
        }
        preferences.autoGenerateWordTimings = false
        try await waitUntil("auto alignment complete", timeout: 5) {
            viewModel.alignmentState == "已对齐 · 1 字词"
        }

        XCTAssertEqual(viewModel.words.map(\.text), ["hello"])
        XCTAssertNil(viewModel.errorMessage)
        let commands = try String(
            contentsOf: fixtureRoot.appending(path: "commands.log"),
            encoding: .utf8
        ).split(separator: "\n")
        let transcriptionIndex = try XCTUnwrap(commands.firstIndex(of: "transcription.start"))
        let alignmentIndex = try XCTUnwrap(commands.firstIndex(of: "alignment.start"))
        XCTAssertLessThan(transcriptionIndex, alignmentIndex)
    }

    func testCancelTranscriptionReleasesAppViewModel() async throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let projectRoot = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sample = projectRoot.appending(path: ".tmp/smoke-english.aiff")
        let database = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-cancel-view-model-tests", directoryHint: .isDirectory)
            .appending(path: "\(UUID().uuidString).sqlite3")
        let backend = BackendClient(
            configuration: BackendConfiguration(
                projectRoot: projectRoot,
                pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"),
                pythonPath: projectRoot.appending(path: "backend/src").path
            )
        )
        let viewModel = AppViewModel(
            backend: backend,
            store: try TranscriptStore(databaseURL: database),
            preferences: try makeIsolatedAppPreferences(),
            waveformCacheDirectory: database.deletingPathExtension().appending(path: "view-model-waveforms")
        )

        viewModel.importFile(sample)
        try await waitUntil("file import", timeout: 8) { viewModel.canTranscribe }
        viewModel.startTranscription()
        try await waitUntil("transcription start", timeout: 10) {
            viewModel.taskState == "正在加载模型并识别"
        }
        viewModel.cancelTranscription()
        try await waitUntil("transcription cancellation", timeout: 8) { !viewModel.isWorking }

        XCTAssertEqual(viewModel.taskState, "已取消")
        XCTAssertTrue(viewModel.canTranscribe)
    }

    private func waitUntil(
        _ name: String,
        timeout: TimeInterval,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { throw WaitError.timedOut(name) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
