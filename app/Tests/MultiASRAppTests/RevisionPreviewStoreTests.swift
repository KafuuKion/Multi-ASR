import Foundation
import SQLite3
import XCTest
@testable import MultiASRApp

final class RevisionPreviewStoreTests: XCTestCase {
    func testReadingPreviewPreservesWorkingCopyAndRevisionHistory() async throws {
        let root = temporaryRoot()
        let store = try TranscriptStore(databaseURL: root.appending(path: "transcripts.sqlite3"))
        let document = try await store.openDocument(url: root.appending(path: "source.wav"), durationSeconds: 4)
        let original = structure("p", text: "Original")
        try await store.replaceStructure(documentID: document.id, structure: original)
        let revision = try await store.createStructureRevision(documentID: document.id, reason: "原始版本")
        let persistedBefore = try await store.loadRevisions(documentID: document.id)
        let edited = structure("p", text: "Current")
        try await store.replaceStructure(documentID: document.id, structure: edited)

        let preview = try await store.loadRevisionSnapshot(documentID: document.id, revisionID: revision.id)
        let current = try await store.loadStructure(documentID: document.id)
        let history = try await store.loadRevisions(documentID: document.id)

        XCTAssertEqual(preview.structure, original)
        XCTAssertEqual(preview.structureVersion, 1)
        XCTAssertEqual(current, edited)
        XCTAssertEqual(history, persistedBefore)
    }

    func testNotePersistsWithoutChangingImmutableTranscriptSnapshot() async throws {
        let root = temporaryRoot()
        let databaseURL = root.appending(path: "transcripts.sqlite3")
        let store = try TranscriptStore(databaseURL: databaseURL)
        let document = try await store.openDocument(url: root.appending(path: "source.wav"), durationSeconds: 4)
        let original = structure("p", text: "Original")
        try await store.replaceStructure(documentID: document.id, structure: original)
        let revision = try await store.createStructureRevision(documentID: document.id, reason: "原始版本")
        let persistedBefore = try await store.loadRevisions(documentID: document.id)
        let originalSummary = try XCTUnwrap(persistedBefore.first)

        let updated = try await store.updateRevisionNote(documentID: document.id, revisionID: revision.id, note: "保留人名校对前的结果\n包含两行备注")
        let reopened = try TranscriptStore(databaseURL: databaseURL)
        let snapshot = try await reopened.loadRevisionSnapshot(documentID: document.id, revisionID: revision.id)
        let current = try await reopened.loadStructure(documentID: document.id)
        let history = try await reopened.loadRevisions(documentID: document.id)

        XCTAssertEqual(updated.note, "保留人名校对前的结果\n包含两行备注")
        XCTAssertEqual(snapshot.summary, updated)
        XCTAssertEqual(snapshot.structure, original)
        XCTAssertEqual(current, original)
        XCTAssertEqual(history.count, 1)
        XCTAssertEqual(history[0].note, updated.note)
        var expectedSummary = originalSummary
        expectedSummary.note = updated.note
        XCTAssertEqual(history, [expectedSummary])
    }

    func testOtherDocumentRevisionCannotBePreviewedAnnotatedOrRestored() async throws {
        let root = temporaryRoot()
        let store = try TranscriptStore(databaseURL: root.appending(path: "transcripts.sqlite3"))
        let first = try await store.openDocument(url: root.appending(path: "first.wav"), durationSeconds: 4)
        let second = try await store.openDocument(url: root.appending(path: "second.wav"), durationSeconds: 4)
        let firstStructure = structure("first-p", text: "First")
        let secondStructure = structure("second-p", text: "Second")
        try await store.replaceStructure(documentID: first.id, structure: firstStructure)
        try await store.replaceStructure(documentID: second.id, structure: secondStructure)
        let revision = try await store.createStructureRevision(documentID: first.id, reason: "第一份文件")
        // Compare persisted metadata before and after rejected operations. A newly
        // created Date can lose one ULP when its Unix timestamp is stored as a Double.
        let firstHistoryBefore = try await store.loadRevisions(documentID: first.id)
        let secondHistoryBefore = try await store.loadRevisions(documentID: second.id)
        let firstSnapshotBefore = try await store.loadRevisionSnapshot(documentID: first.id, revisionID: revision.id)

        do {
            _ = try await store.loadRevisionSnapshot(documentID: second.id, revisionID: revision.id)
            XCTFail("Cross-document preview should fail")
        } catch {}
        do {
            _ = try await store.updateRevisionNote(documentID: second.id, revisionID: revision.id, note: "Wrong file")
            XCTFail("Cross-document note should fail")
        } catch {}
        do {
            _ = try await store.restoreRevision(documentID: second.id, revisionID: revision.id)
            XCTFail("Cross-document text restore should fail")
        } catch {}
        do {
            _ = try await store.restoreStructureRevision(documentID: second.id, revisionID: revision.id)
            XCTFail("Cross-document structure restore should fail")
        } catch {}

        let current = try await store.loadStructure(documentID: second.id)
        let firstCurrent = try await store.loadStructure(documentID: first.id)
        let firstHistory = try await store.loadRevisions(documentID: first.id)
        let secondHistory = try await store.loadRevisions(documentID: second.id)
        let firstSnapshotAfter = try await store.loadRevisionSnapshot(documentID: first.id, revisionID: revision.id)
        XCTAssertEqual(current, secondStructure)
        XCTAssertEqual(firstCurrent, firstStructure)
        XCTAssertEqual(firstHistory, firstHistoryBefore)
        XCTAssertEqual(secondHistory, secondHistoryBefore)
        XCTAssertTrue(secondHistory.isEmpty)
        XCTAssertEqual(firstSnapshotAfter.summary, firstSnapshotBefore.summary)
        XCTAssertEqual(firstSnapshotAfter.structure, firstSnapshotBefore.structure)
    }

    func testExistingRevisionSchemaGetsEmptyNoteWithoutLosingSnapshots() async throws {
        let root = temporaryRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let databaseURL = root.appending(path: "legacy.sqlite3")
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databaseURL.path, &database), SQLITE_OK)
        let handle = try XCTUnwrap(database)
        let setup = """
            CREATE TABLE documents (id TEXT PRIMARY KEY, source_path TEXT NOT NULL UNIQUE, display_name TEXT NOT NULL, bookmark BLOB, duration_seconds REAL NOT NULL, created_at REAL NOT NULL, updated_at REAL NOT NULL);
            CREATE TABLE revisions (id TEXT PRIMARY KEY, document_id TEXT NOT NULL, created_at REAL NOT NULL, reason TEXT NOT NULL);
            CREATE TABLE revision_segments (revision_id TEXT NOT NULL, segment_id TEXT NOT NULL, ordinal INTEGER NOT NULL, start_seconds REAL NOT NULL, end_seconds REAL NOT NULL, text TEXT NOT NULL, language TEXT NOT NULL, PRIMARY KEY(revision_id, segment_id));
            INSERT INTO documents VALUES ('legacy-document', '/legacy/source.wav', 'source.wav', NULL, 4, 1, 1);
            INSERT INTO revisions VALUES ('legacy-revision', 'legacy-document', 1, '旧版记录');
            INSERT INTO revision_segments VALUES ('legacy-revision', 'legacy-paragraph', 0, 0, 4, 'Preserved', 'en');
            """
        let setupResult = sqlite3_exec(handle, setup, nil, nil, nil)
        sqlite3_close(handle)
        XCTAssertEqual(setupResult, SQLITE_OK)
        let store = try TranscriptStore(databaseURL: databaseURL)

        let snapshot = try await store.loadRevisionSnapshot(documentID: "legacy-document", revisionID: "legacy-revision")
        XCTAssertEqual(snapshot.summary.note, "")
        XCTAssertEqual(snapshot.summary.reason, "旧版记录")
        XCTAssertEqual(snapshot.structure.paragraphs.map(\.text), ["Preserved"])
        XCTAssertEqual(snapshot.structureVersion, 0)
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "multi-asr-revision-preview-tests", directoryHint: .isDirectory).appending(path: UUID().uuidString, directoryHint: .isDirectory)
    }

    private func structure(_ id: String, text: String) -> TranscriptStructure {
        TranscriptStructure(paragraphs: [ProjectParagraph(id: id, text: text, language: "en", boundary: ProjectTextBoundary(startSeconds: 0, endSeconds: 4, state: .aligned))], sentences: [], words: [])
    }
}
