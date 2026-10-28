import Foundation
import XCTest
@testable import MultiASRApp

@MainActor
private struct AudioStreamFixture {
    let root: URL
    let backend: BackendClient
    let store: TranscriptStore
    let preferences: AppPreferences

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-audio-selection-tests", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let package = root.appending(path: "src/multi_asr_backend", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data().write(to: package.appending(path: "__init__.py"))
        let script = #"""
        import json
        import sys
        from pathlib import Path

        root = Path(__file__).resolve().parents[2]
        command = sys.argv[1]
        with (root / "commands.jsonl").open("a", encoding="utf-8") as handle:
            handle.write(json.dumps(sys.argv[1:]) + "\n")
        def emit(event, **values):
            print(json.dumps({"protocolVersion": 1, "event": event, **values}), flush=True)
        def argument(name, fallback=None):
            return sys.argv[sys.argv.index(name) + 1] if name in sys.argv else fallback
        if command == "model.list":
            emit("model.list.result", models=[
                {"id":"qwen3-asr-0.6b-fp16", "displayName":"ASR", "kind":"asr", "downloadState":"available", "validationState":"smoke_passed", "expectedDownloadBytes":1, "enabled":True, "supportsStreaming":True, "roles":["file"]},
                {"id":"qwen3-forced-aligner-0.6b-fp16", "displayName":"Aligner", "kind":"aligner", "downloadState":"available", "validationState":"smoke_passed", "expectedDownloadBytes":1, "enabled":False, "supportsStreaming":False, "roles":["word-timestamps"]},
            ])
        elif command == "file.probe":
            name = Path(sys.argv[2]).name
            streams = [{"index":0,"type":"video"}]
            if "video-only" not in name:
                if "single" not in name:
                    streams.append({"index":4,"type":"audio","language":"en","codecName":"aac","channels":2})
                streams.append({"index":9,"type":"audio","language":"ja","codecName":"aac","channels":2})
            emit("file.probe.result", file={"durationSeconds":10,"audioStreamCount":sum(stream["type"] == "audio" for stream in streams),"videoStreamCount":1}, streams=streams)
        elif command == "waveform.extract":
            stream = int(argument("--audio-stream-index", "-1"))
            if stream not in (4, 9):
                emit("waveform.error", error={"message":"missing selected audio stream"})
            else:
                emit("waveform.result", samples=[stream / 10] * 160, sampleCount=160, peakAmplitude=1, startSeconds=float(argument("--start-seconds", "0")), endSeconds=float(argument("--end-seconds", "10")))
        elif command == "transcription.start":
            stream = int(argument("--audio-stream-index", "-1"))
            emit("transcription.started")
            emit("transcription.segment", segmentIndex=0, startSeconds=0, endSeconds=1, text=f"track{stream}", language="English")
            emit("transcription.complete", text=f"track{stream}")
        elif command == "alignment.start":
            emit("alignment.word", startSeconds=0, endSeconds=1, text=argument("--text", ""))
            emit("alignment.complete", wordCount=1)
        else:
            raise SystemExit(2)
        """#
        try Data(script.utf8).write(to: package.appending(path: "__main__.py"))
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        backend = BackendClient(configuration: BackendConfiguration(
            projectRoot: root,
            pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"),
            pythonPath: root.appending(path: "src").path
        ))
        store = try TranscriptStore(databaseURL: root.appending(path: "transcripts.sqlite3"))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "AudioStreamSelectionTests.\(UUID().uuidString)"))
        preferences = AppPreferences(defaults: defaults)
        preferences.waveformDiskCacheEnabled = false
        preferences.autoGenerateWordTimings = false
        preferences.fileModelSelectionMode = .manual
    }

    func source(_ name: String) throws -> URL {
        let url = root.appending(path: name)
        try Data("mock source".utf8).write(to: url)
        return url
    }

    func viewModel() -> AppViewModel {
        AppViewModel(backend: backend, store: store, preferences: preferences, waveformCacheDirectory: root.appending(path: "view-model-waveforms"))
    }

    func commands() throws -> [[String]] {
        try String(contentsOf: root.appending(path: "commands.jsonl"), encoding: .utf8)
            .split(separator: "\n").map { try JSONDecoder().decode([String].self, from: Data($0.utf8)) }
    }
}

@MainActor
final class AudioStreamSelectionTests: XCTestCase {
    func testChosenGlobalAudioIndexIsUsedForWaveformTranscriptionAndAlignment() async throws {
        let fixture = try AudioStreamFixture()
        let source = try fixture.source("multi-track.fixture")
        let model = fixture.viewModel()
        await model.importFile(source).value
        await model.refreshModels()
        XCTAssertTrue(model.mediaProbeReady)
        XCTAssertEqual(model.audioTracks.map(\.index), [4, 9])
        XCTAssertEqual(model.audioTracks.map(\.ordinal), [0, 1])
        XCTAssertNil(model.selectedAudioStreamIndex)
        XCTAssertTrue(model.audioTrackSelectionRequired)
        XCTAssertFalse(model.canTranscribe)
        XCTAssertFalse(try fixture.commands().contains { $0.first == "waveform.extract" })

        XCTAssertTrue(model.selectAudioStream(9))
        try await waitUntil { !model.isChangingAudioStream && model.canTranscribe }
        XCTAssertEqual(model.waveformSamples.first ?? 0, 0.9, accuracy: 0.001)
        model.startTranscription()
        try await waitUntil { !model.isWorking && model.taskState == "转录完成" }
        XCTAssertEqual(model.segments.map(\.text), ["track9"])
        model.startAlignment()
        try await waitUntil { !model.isAligning && model.words.count == 1 }
        XCTAssertEqual(model.words.map(\.text), ["track9"])
        let calls = try fixture.commands().filter { ["waveform.extract", "transcription.start", "alignment.start"].contains($0.first ?? "") }
        XCTAssertEqual(calls.count, 3)
        for call in calls {
            let flag = try XCTUnwrap(call.firstIndex(of: "--audio-stream-index"))
            XCTAssertEqual(call[flag + 1], "9")
        }

        XCTAssertTrue(model.selectAudioStream(4))
        try await waitUntil { !model.isChangingAudioStream }
        XCTAssertEqual(model.segments.map(\.text), ["track9"])
        XCTAssertTrue(model.words.isEmpty)
        XCTAssertEqual(model.segments.first?.timingState, .stale)
        XCTAssertTrue(model.revisions.contains { $0.reason == "更换音轨前" })
        XCTAssertTrue(model.audioStreamStatus.contains("保留当前正文"))
        let snapshot = try await model.projectDocumentSnapshot()
        XCTAssertEqual(snapshot.media.audioStreamIndex, 4)
        XCTAssertEqual(try ProjectDocument.decode(from: snapshot.encodedData()).media.audioStreamIndex, 4)
    }

    func testSingleTrackUsesItsGlobalIndexWhileVideoOnlyCannotTranscribe() async throws {
        let fixture = try AudioStreamFixture()
        let model = fixture.viewModel()
        await model.importFile(try fixture.source("single-track.fixture")).value
        await model.refreshModels()
        XCTAssertEqual(model.selectedAudioStreamIndex, 9)
        XCTAssertTrue(model.canTranscribe)
        await model.importFile(try fixture.source("video-only.fixture")).value
        XCTAssertTrue(model.mediaProbeReady)
        XCTAssertEqual(model.mediaVideoStreamCount, 1)
        XCTAssertEqual(model.mediaAudioStreamCount, 0)
        XCTAssertFalse(model.audioTrackSelectionRequired)
        XCTAssertFalse(model.canTranscribe)
        model.startTranscription()
        XCTAssertTrue(model.errorMessage?.contains("不包含可转录的音轨") == true)
    }

    func testProjectRestoresAudioIndexAndInvalidIndexLeavesCurrentWorkbenchUntouched() async throws {
        let fixture = try AudioStreamFixture()
        let source = try fixture.source("project-media.fixture")
        let model = fixture.viewModel()
        let project = projectDocument(source: source, index: 9)
        try await model.importProjectDocument(project, mediaURL: source)
        XCTAssertTrue(model.mediaProbeReady)
        XCTAssertEqual(model.selectedAudioStreamIndex, 9)
        XCTAssertEqual(model.segments.map(\.text), ["saved text"])
        let previousDocumentID = model.documentID
        let invalid = projectDocument(source: source, index: 77)
        do {
            try await model.importProjectDocument(invalid, mediaURL: source)
            XCTFail("A missing saved stream must reject the project before replacing the current workbench")
        } catch PlaybackAssetError.invalidAudioSelection {}
        XCTAssertEqual(model.documentID, previousDocumentID)
        XCTAssertEqual(model.selectedAudioStreamIndex, 9)
        XCTAssertEqual(model.segments.map(\.text), ["saved text"])
    }

    func testWaveformDiskLookupSearchesPastOtherAudioStreams() throws {
        let fixture = try AudioStreamFixture()
        let source = try fixture.source("cache-source.fixture")
        fixture.preferences.waveformDiskCacheEnabled = true
        let directory = fixture.root.appending(path: "waveforms", directoryHint: .isDirectory)
        let cache = WaveformCache(preferences: fixture.preferences, cacheDirectory: directory)
        for index in [4, 9] {
            cache.store(sourceURL: source, start: 0, end: 10, sampleCount: 160, peakAmplitude: 1, samples: Array(repeating: Double(index) / 10, count: 160), audioStreamIndex: index)
        }
        let reloaded = WaveformCache(preferences: fixture.preferences, cacheDirectory: directory)
        for index in [4, 9] {
            let entry = try XCTUnwrap(reloaded.entry(for: source, start: 0, end: 10, sampleCount: 160, audioStreamIndex: index))
            XCTAssertEqual(entry.audioStreamIndex, index)
            XCTAssertEqual(entry.samples.first ?? 0, Double(index) / 10, accuracy: 0.001)
        }
        XCTAssertNil(reloaded.entry(for: source, start: 0, end: 10, sampleCount: 160, audioStreamIndex: nil))
    }

    func testLegacyProjectWithoutAudioIndexStillDecodes() throws {
        let project = projectDocument(source: URL(fileURLWithPath: "/fixture/source"), index: nil)
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: project.encodedData()) as? [String: Any])
        var media = try XCTUnwrap(object["media"] as? [String: Any])
        media.removeValue(forKey: "audioStreamIndex")
        object["media"] = media
        let restored = try ProjectDocument.decode(from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(restored.media.audioStreamIndex)
        XCTAssertEqual(restored.paragraphs.map(\.text), ["saved text"])
    }

    private func projectDocument(source: URL, index: Int?) -> ProjectDocument {
        ProjectDocument(
            id: "fixture-project",
            media: ProjectMediaReference(path: source.path, displayName: source.lastPathComponent, durationSeconds: 10, fileIdentifier: nil, audioStreamIndex: index),
            language: "English",
            selection: ProjectSelection(startSeconds: 0, endSeconds: 10),
            paragraphs: [ProjectParagraph(id: "fixture-paragraph", text: "saved text", language: "English", boundary: ProjectTextBoundary(startSeconds: 0, endSeconds: 1, state: .aligned))],
            sentences: [], words: nil
        )
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(4)
        while !condition() {
            guard Date() < deadline else { throw WaitError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private enum WaitError: Error { case timedOut }
}
