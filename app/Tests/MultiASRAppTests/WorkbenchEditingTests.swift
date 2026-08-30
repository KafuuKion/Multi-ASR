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
}
