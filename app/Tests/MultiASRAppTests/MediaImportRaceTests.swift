import Foundation
import XCTest
@testable import MultiASRApp

final class MediaImportRaceTests: XCTestCase {
    @MainActor
    func testDelayedOldProbeCannotReplaceNewMediaAndStoredTranscript() async throws {
        try await checkLatestImportWins(delaying: "probe")
    }

    @MainActor
    func testDelayedOldOverviewWaveformCannotReplaceNewMediaWaveform() async throws {
        try await checkLatestImportWins(delaying: "waveform")
    }

    @MainActor
    private func checkLatestImportWins(delaying stage: String) async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-media-import-race-tests", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let packageDirectory = root.appending(path: "src/multi_asr_backend", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
        try Data().write(to: packageDirectory.appending(path: "__init__.py"))
        let fixture = #"""
        import json, pathlib, signal, sys, time
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        command = sys.argv[1]
        if command == "model.list":
            print(json.dumps({"protocolVersion": 1, "event": "model.list.result", "models": []}), flush=True)
        elif command in ("file.probe", "waveform.extract"):
            source = pathlib.Path(sys.argv[2])
            stage = "probe" if command == "file.probe" else "waveform"
            (source.parent / (source.name + "." + stage + ".started")).write_text("started")
            if source.name == "slow-" + stage + ".wav":
                time.sleep(0.25)
            duration = 100 if source.name.startswith("slow-") else 20
            if command == "file.probe":
                event = {"protocolVersion": 1, "event": "file.probe.result", "file": {"durationSeconds": duration, "audioStreamCount": 1, "videoStreamCount": 0}, "streams": [{"index": 0, "type": "audio", "codecName": "pcm_s16le", "sampleRateHz": 16000, "channels": 1}]}
            else:
                event = {"protocolVersion": 1, "event": "waveform.result", "samples": [0.1 if duration == 100 else 0.8], "peakAmplitude": 0.5, "startSeconds": 0, "endSeconds": duration}
            print(json.dumps(event), flush=True)
        """#
        try Data(fixture.utf8).write(to: packageDirectory.appending(path: "__main__.py"))
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let backend = BackendClient(configuration: BackendConfiguration(projectRoot: root, pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"), pythonPath: root.appending(path: "src").path))
        let store = try TranscriptStore(databaseURL: root.appending(path: "transcripts.sqlite3"))
        let first = root.appending(path: "slow-\(stage).wav")
        let latest = root.appending(path: "latest.wav")
        try Data("first".utf8).write(to: first)
        try Data("latest".utf8).write(to: latest)
        let latestDocument = try await store.openDocument(url: latest, durationSeconds: 20)
        try await store.replaceStructure(
            documentID: latestDocument.id,
            structure: TranscriptStructure(
                paragraphs: [ProjectParagraph(id: "latest-paragraph", text: "Latest transcript", language: "en", boundary: ProjectTextBoundary(startSeconds: 1, endSeconds: 2, state: .manual))],
                sentences: [ProjectSentence(id: "latest-paragraph:0", paragraphID: "latest-paragraph", text: "Latest transcript", language: "en", boundary: ProjectTextBoundary(startSeconds: 1, endSeconds: 2, state: .manual))],
                words: [ProjectWord(id: "latest-word", paragraphID: "latest-paragraph", sentenceID: "latest-paragraph:0", text: "Latest", boundary: ProjectTextBoundary(startSeconds: 1, endSeconds: 1.5, state: .manual))]
            )
        )
        let suiteName = "multi-asr-media-import-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let preferences = AppPreferences(defaults: defaults)
        preferences.waveformDiskCacheEnabled = false
        let viewModel = AppViewModel(backend: backend, store: store, preferences: preferences, waveformCacheDirectory: root.appending(path: "view-model-waveforms"))
        let oldTask = viewModel.importFile(first)
        let marker = root.appending(path: first.lastPathComponent + "." + stage + ".started")
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: marker.path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "Delayed fixture did not start")
        let latestTask = viewModel.importFile(latest)
        await latestTask.value
        await oldTask.value

        XCTAssertEqual(viewModel.importedURL, latest)
        XCTAssertEqual(viewModel.documentID, latestDocument.id)
        XCTAssertEqual(viewModel.mediaDurationSeconds, 20)
        XCTAssertEqual(viewModel.selectionEnd, "00:00:20.000")
        XCTAssertEqual(viewModel.segments.map(\.text), ["Latest transcript"])
        XCTAssertEqual(viewModel.words.map(\.id), ["latest-word"])
        XCTAssertEqual(viewModel.sentenceBoundaries["latest-paragraph:0"]?.state, .manual)
        XCTAssertEqual(viewModel.waveformSamples, [0.8])
        XCTAssertEqual(viewModel.overviewWaveformSamples, [0.8])
        XCTAssertEqual(viewModel.waveformRangeEnd, 20)
        XCTAssertEqual(viewModel.taskState, "准备就绪")
        XCTAssertEqual(viewModel.saveState, "已保存")
        XCTAssertNil(viewModel.errorMessage)
    }
}
