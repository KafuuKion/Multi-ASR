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
        let viewModel = AppViewModel(backend: try BackendClient(), store: store)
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
        let viewModel = AppViewModel(backend: try BackendClient(), store: store)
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
        let viewModel = AppViewModel(backend: try BackendClient(), store: store)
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
}
