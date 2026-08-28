import Foundation
import XCTest
@testable import MultiASRApp

final class TranscriptStoreTests: XCTestCase {
    func testRestoreCreatesNewRevisionWithoutDeletingHistory() async throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-store-tests", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let store = try TranscriptStore(
            databaseURL: temporaryRoot.appending(path: "transcripts.sqlite3")
        )
        let sourceURL = temporaryRoot.appending(path: "source.wav")
        let document = try await store.openDocument(url: sourceURL, durationSeconds: 10)
        let original = [
            TranscriptSegment(
                id: "segment-1",
                startSeconds: 1,
                endSeconds: 2,
                text: "original",
                language: "English"
            ),
        ]
        try await store.replaceSegments(documentID: document.id, segments: original)
        let firstRevision = try await store.createRevision(
            documentID: document.id,
            segments: original,
            reason: "文字编辑"
        )

        var edited = original
        edited[0].text = "edited"
        try await store.replaceSegments(documentID: document.id, segments: edited)
        let restored = try await store.restoreRevision(
            documentID: document.id,
            revisionID: firstRevision.id
        )
        let revisions = try await store.loadRevisions(documentID: document.id)
        let reopened = try await store.openDocument(url: sourceURL, durationSeconds: 10)

        XCTAssertEqual(restored.segments.first?.text, "original")
        XCTAssertEqual(restored.createdRevision.reason, "恢复版本")
        XCTAssertEqual(revisions.count, 2)
        XCTAssertEqual(reopened.segments.first?.text, "original")
    }
}
