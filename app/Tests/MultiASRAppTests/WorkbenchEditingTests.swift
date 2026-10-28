import Foundation
import XCTest
@testable import MultiASRApp

final class WorkbenchEditingTests: XCTestCase {
    @MainActor
    func testEditingOneParagraphOnlyStalesItsOwnWordTimings() throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-workbench-editing", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let store = try TranscriptStore(
            databaseURL: temporaryRoot.appending(path: "transcripts.sqlite3")
        )
        let viewModel = AppViewModel(backend: try makeBackendFixture(at: temporaryRoot), store: store, preferences: try makeIsolatedAppPreferences(), waveformCacheDirectory: temporaryRoot.appending(path: "view-model-waveforms"))
        viewModel.segments = [
            TranscriptSegment(
                id: "first", startSeconds: 0, endSeconds: 5,
                text: "First.", language: "English"
            ),
            TranscriptSegment(
                id: "second", startSeconds: 5, endSeconds: 10,
                text: "Second.", language: "English"
            ),
        ]
        viewModel.words = [
            WordTiming(id: "first-word", startSeconds: 1, endSeconds: 2, text: "First"),
            WordTiming(id: "second-word", startSeconds: 6, endSeconds: 7, text: "Second"),
        ]

        viewModel.updateSegmentText(id: "first", text: "Changed.")

        XCTAssertEqual(viewModel.words[0].timingState, .stale)
        XCTAssertEqual(viewModel.words[1].timingState, .aligned)
    }

    @MainActor
    func testInsertedItemHasUnresolvedTimingAndCanMergeForward() throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-workbench-structure", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let store = try TranscriptStore(
            databaseURL: temporaryRoot.appending(path: "transcripts.sqlite3")
        )
        let viewModel = AppViewModel(backend: try makeBackendFixture(at: temporaryRoot), store: store, preferences: try makeIsolatedAppPreferences(), waveformCacheDirectory: temporaryRoot.appending(path: "view-model-waveforms"))
        viewModel.segments = [
            TranscriptSegment(
                id: "first", startSeconds: 0, endSeconds: 5,
                text: "First.", language: "English"
            ),
        ]

        let insertedID = try XCTUnwrap(viewModel.insertSegmentAfter(id: "first"))
        XCTAssertEqual(viewModel.segments[1].id, insertedID)
        XCTAssertEqual(viewModel.segments[1].timingState, .unresolved)

        viewModel.updateSegmentText(id: insertedID, text: "Added.")
        let selectedID = viewModel.mergeSegment(id: insertedID, direction: .previous)
        XCTAssertEqual(selectedID, "first")
        XCTAssertEqual(viewModel.segments.count, 1)
        XCTAssertEqual(viewModel.segments[0].text, "First. Added.")
    }

    @MainActor
    func testTranscriptImportReplacesOnlyAvailableStructure() async throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-transcript-import", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let store = try TranscriptStore(
            databaseURL: temporaryRoot.appending(path: "transcripts.sqlite3")
        )
        let viewModel = AppViewModel(backend: try makeBackendFixture(at: temporaryRoot), store: store, preferences: try makeIsolatedAppPreferences(), waveformCacheDirectory: temporaryRoot.appending(path: "view-model-waveforms"))
        let mediaURL = temporaryRoot.appending(path: "source.wav")
        let original = ProjectDocument(
            id: "project",
            media: ProjectMediaReference(
                path: mediaURL.path,
                displayName: "source.wav",
                durationSeconds: 10,
                fileIdentifier: nil
            ),
            language: "en",
            selection: ProjectSelection(startSeconds: 0, endSeconds: 10),
            paragraphs: [
                ProjectParagraph(
                    id: "original",
                    text: "Original",
                    language: "en",
                    boundary: ProjectTextBoundary(startSeconds: 0, endSeconds: 5, state: .aligned)
                ),
            ],
            sentences: [],
            words: nil
        )
        try await viewModel.importProjectDocument(original, mediaURL: mediaURL)

        let wordPayload = TranscriptImportPayload(
            paragraphs: nil,
            sentences: nil,
            words: [
                ProjectWord(
                    id: "word",
                    paragraphID: nil,
                    sentenceID: nil,
                    text: "Original",
                    boundary: ProjectTextBoundary(startSeconds: 1, endSeconds: 2, state: .aligned)
                ),
            ],
            selection: nil
        )
        let withWords = try await viewModel.applyTranscriptImport(wordPayload)
        XCTAssertEqual(withWords.paragraphs.map(\.id), ["original"])
        XCTAssertEqual(withWords.words.first?.paragraphID, "original")

        let textPayload = TranscriptImportPayload(
            paragraphs: [
                ProjectParagraph(
                    id: "replacement",
                    text: "Replacement",
                    language: "und",
                    boundary: .unresolved
                ),
            ],
            sentences: [],
            words: nil,
            selection: nil
        )
        let replaced = try await viewModel.applyTranscriptImport(textPayload)
        XCTAssertEqual(replaced.paragraphs.map(\.text), ["Replacement"])
        XCTAssertTrue(replaced.words.isEmpty)
        XCTAssertEqual(viewModel.revisions.first?.reason, "导入转录文件")
    }

    @MainActor
    func testTranscriptSemanticUndoCoversTextTimingAndStructure() throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-transcript-undo", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let store = try TranscriptStore(
            databaseURL: temporaryRoot.appending(path: "transcripts.sqlite3")
        )
        let undoManager = UndoManager()
        let viewModel = AppViewModel(
            backend: try makeBackendFixture(at: temporaryRoot),
            store: store,
            preferences: try makeIsolatedAppPreferences(),
            undoManager: undoManager,
            waveformCacheDirectory: temporaryRoot.appending(path: "view-model-waveforms")
        )
        viewModel.segments = [
            TranscriptSegment(
                id: "first", startSeconds: 0, endSeconds: 5,
                text: "First.", language: "English"
            ),
        ]

        viewModel.updateSegmentText(id: "first", text: "Changed.")
        viewModel.commitPendingRevision()
        XCTAssertEqual(viewModel.segments[0].text, "Changed.")
        undoManager.undo()
        XCTAssertEqual(viewModel.segments[0].text, "First.")
        undoManager.redo()
        XCTAssertEqual(viewModel.segments[0].text, "Changed.")

        undoManager.removeAllActions()
        viewModel.sentenceBoundaries["first:0"] = .unresolved
        viewModel.updateSentenceTiming(
            sentenceID: "first:0",
            paragraphID: "first",
            text: "Changed.",
            language: "English",
            startSeconds: 1,
            endSeconds: 4
        )
        XCTAssertEqual(viewModel.sentenceBoundaries["first:0"]?.state, .manual)
        undoManager.undo()
        XCTAssertEqual(viewModel.sentenceBoundaries["first:0"]?.state, .unresolved)
        undoManager.redo()
        XCTAssertEqual(viewModel.sentenceBoundaries["first:0"]?.startSeconds, 1)

        undoManager.removeAllActions()
        let insertedID = try XCTUnwrap(viewModel.insertSegmentAfter(id: "first"))
        XCTAssertEqual(viewModel.segments.count, 2)
        undoManager.undo()
        XCTAssertEqual(viewModel.segments.count, 1)
        undoManager.redo()
        XCTAssertEqual(viewModel.segments.last?.id, insertedID)

        undoManager.removeAllActions()
        _ = viewModel.mergeSegment(id: insertedID, direction: .previous)
        XCTAssertEqual(viewModel.segments.count, 1)
        undoManager.undo()
        XCTAssertEqual(viewModel.segments.count, 2)
    }

    @MainActor
    func testWordTextUndoRestoresParagraphAndWordTogether() throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-word-undo", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let store = try TranscriptStore(
            databaseURL: temporaryRoot.appending(path: "transcripts.sqlite3")
        )
        let undoManager = UndoManager()
        let viewModel = AppViewModel(
            backend: try makeBackendFixture(at: temporaryRoot),
            store: store,
            preferences: try makeIsolatedAppPreferences(),
            undoManager: undoManager,
            waveformCacheDirectory: temporaryRoot.appending(path: "view-model-waveforms")
        )
        let words = [
            WordTiming(id: "hello", startSeconds: 0, endSeconds: 1, text: "Hello"),
            WordTiming(id: "world", startSeconds: 1, endSeconds: 2, text: "world"),
        ]
        viewModel.segments = [
            TranscriptSegment(
                id: "first", startSeconds: 0, endSeconds: 2,
                text: "Hello world", language: "English"
            ),
        ]
        viewModel.words = words

        viewModel.updateWordText(
            id: "world",
            segmentID: "first",
            sentenceRange: NSRange(location: 0, length: 11),
            sentenceWords: words,
            text: "Swift"
        )
        viewModel.commitPendingRevision()
        XCTAssertEqual(viewModel.segments[0].text, "Hello Swift")
        XCTAssertEqual(viewModel.words[1].text, "Swift")
        undoManager.undo()
        XCTAssertEqual(viewModel.segments[0].text, "Hello world")
        XCTAssertEqual(viewModel.words[1].text, "world")
    }

    private func makeBackendFixture(at root: URL) throws -> BackendClient {
        let package = root.appending(path: "src/multi_asr_backend", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data().write(to: package.appending(path: "__init__.py"))
        let script = #"""
        import json, sys
        command = sys.argv[1]
        if command == "model.list":
            result = {"event":"model.list.result","models":[]}
        elif command == "file.probe":
            result = {"event":"file.probe.result","file":{"durationSeconds":10,"audioStreamCount":1,"videoStreamCount":0},"streams":[{"index":0,"type":"audio"}]}
        elif command == "waveform.extract":
            result = {"event":"waveform.result","samples":[0.1] * 160,"startSeconds":0,"endSeconds":10}
        else:
            raise SystemExit(2)
        print(json.dumps({"protocolVersion":1,**result}), flush=True)
        """#
        try Data(script.utf8).write(to: package.appending(path: "__main__.py"))
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return BackendClient(configuration: BackendConfiguration(
            projectRoot: root,
            pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"),
            pythonPath: root.appending(path: "src").path
        ))
    }
}
