import Foundation
import SQLite3
import XCTest
@testable import MultiASRApp

final class TranscriptStoreTests: XCTestCase {
    func testRestoreCreatesNewRevisionWithoutDeletingHistory() async throws {
        let temporaryRoot = makeTemporaryRoot("multi-asr-store-tests")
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

    func testWordTimingsPersistAndCanBeInvalidated() async throws {
        let temporaryRoot = makeTemporaryRoot("multi-asr-word-tests")
        let store = try TranscriptStore(
            databaseURL: temporaryRoot.appending(path: "transcripts.sqlite3")
        )
        let sourceURL = temporaryRoot.appending(path: "source.wav")
        let document = try await store.openDocument(url: sourceURL, durationSeconds: 5)
        let words = [
            WordTiming(id: "word-1", startSeconds: 0.5, endSeconds: 1.0, text: "hello"),
            WordTiming(id: "word-2", startSeconds: 1.0, endSeconds: 1.0, text: "R"),
        ]

        try await store.replaceWords(documentID: document.id, words: words)
        let withWords = try await store.openDocument(url: sourceURL, durationSeconds: 5)
        try await store.replaceWords(documentID: document.id, words: [])
        let invalidated = try await store.openDocument(url: sourceURL, durationSeconds: 5)

        XCTAssertEqual(withWords.words, words)
        XCTAssertTrue(invalidated.words.isEmpty)
    }

    func testStructurePersistsStableSentenceIDsAndEditableBoundaries() async throws {
        let temporaryRoot = makeTemporaryRoot("multi-asr-structure-tests")
        let store = try TranscriptStore(
            databaseURL: temporaryRoot.appending(path: "transcripts.sqlite3")
        )
        let document = try await store.openDocument(
            url: temporaryRoot.appending(path: "source.wav"),
            durationSeconds: 12
        )
        let structure = makeStructure()

        try await store.replaceStructure(documentID: document.id, structure: structure)
        try await store.updateParagraphTiming(
            documentID: document.id,
            paragraphID: "paragraph-1",
            boundary: ProjectTextBoundary(startSeconds: 0.25, endSeconds: 5.5, state: .manual)
        )
        try await store.updateWordTiming(
            documentID: document.id,
            wordID: "word-2",
            boundary: ProjectTextBoundary(startSeconds: nil, endSeconds: nil, state: .unresolved)
        )
        let loaded = try await store.loadStructure(documentID: document.id)

        XCTAssertEqual(loaded.sentences.map(\.id), ["sentence-1", "sentence-2"])
        XCTAssertEqual(loaded.paragraphs[0].boundary.state, .manual)
        XCTAssertEqual(loaded.paragraphs[0].boundary.startSeconds, 0.25)
        XCTAssertEqual(loaded.words[1].boundary, .unresolved)
    }

    func testRevisionRestoresTextStructureBoundariesAndTimingStates() async throws {
        let temporaryRoot = makeTemporaryRoot("multi-asr-revision-structure-tests")
        let store = try TranscriptStore(
            databaseURL: temporaryRoot.appending(path: "transcripts.sqlite3")
        )
        let document = try await store.openDocument(
            url: temporaryRoot.appending(path: "source.wav"),
            durationSeconds: 12
        )
        let original = makeStructure()
        try await store.replaceStructure(documentID: document.id, structure: original)
        let revision = try await store.createStructureRevision(
            documentID: document.id,
            reason: "完整快照"
        )

        let replacement = TranscriptStructure(
            paragraphs: [
                ProjectParagraph(
                    id: "replacement-paragraph",
                    text: "replacement",
                    language: "en",
                    boundary: ProjectTextBoundary(startSeconds: 8, endSeconds: 9, state: .stale)
                ),
            ],
            sentences: [],
            words: []
        )
        try await store.replaceStructure(documentID: document.id, structure: replacement)
        let restored = try await store.restoreStructureRevision(
            documentID: document.id,
            revisionID: revision.id
        )
        let loaded = try await store.loadStructure(documentID: document.id)

        XCTAssertEqual(restored.structure, original)
        XCTAssertEqual(loaded, original)
        XCTAssertEqual(restored.createdRevision.reason, "恢复版本")
    }

    func testRelinkKeepsDocumentIdentityAndTranscript() async throws {
        let temporaryRoot = makeTemporaryRoot("multi-asr-relink-tests")
        let store = try TranscriptStore(
            databaseURL: temporaryRoot.appending(path: "transcripts.sqlite3")
        )
        let originalURL = temporaryRoot.appending(path: "source.wav")
        let document = try await store.openDocument(url: originalURL, durationSeconds: 12)
        let structure = makeStructure()
        try await store.replaceStructure(documentID: document.id, structure: structure)

        let relocatedURL = temporaryRoot.appending(path: "relocated.wav")
        try await store.relinkDocument(documentID: document.id, to: relocatedURL, durationSeconds: 13)
        let reopened = try await store.openDocument(url: relocatedURL, durationSeconds: 13)
        let loaded = try await store.loadStructure(documentID: reopened.id)

        XCTAssertEqual(reopened.id, document.id)
        XCTAssertEqual(loaded, structure)
    }

    func testLegacySchemaMigratesRowsAndAllowsUnresolvedBoundaries() async throws {
        let temporaryRoot = makeTemporaryRoot("multi-asr-migration-tests")
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        let databaseURL = temporaryRoot.appending(path: "transcripts.sqlite3")
        let sourceURL = temporaryRoot.appending(path: "source.wav")
        try createLegacyDatabase(at: databaseURL, sourcePath: sourceURL.path)

        let store = try TranscriptStore(databaseURL: databaseURL)
        let reopened = try await store.openDocument(url: sourceURL, durationSeconds: 10)
        let migrated = try await store.loadStructure(documentID: reopened.id)

        XCTAssertEqual(migrated.paragraphs.first?.id, "legacy-segment")
        XCTAssertEqual(migrated.paragraphs.first?.boundary.state, .aligned)
        XCTAssertEqual(migrated.words.first?.boundary.state, .aligned)

        try await store.updateWordTiming(
            documentID: reopened.id,
            wordID: "legacy-word",
            boundary: .unresolved
        )
        let unresolved = try await store.loadStructure(documentID: reopened.id)
        XCTAssertEqual(unresolved.words.first?.boundary, .unresolved)
    }

    private func makeTemporaryRoot(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: name, directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    }

    private func makeStructure() -> TranscriptStructure {
        TranscriptStructure(
            paragraphs: [
                ProjectParagraph(
                    id: "paragraph-1",
                    text: "Hello world. Again.",
                    language: "en",
                    boundary: ProjectTextBoundary(startSeconds: 0, endSeconds: 6, state: .aligned)
                ),
            ],
            sentences: [
                ProjectSentence(
                    id: "sentence-1",
                    paragraphID: "paragraph-1",
                    text: "Hello world.",
                    language: "en",
                    boundary: ProjectTextBoundary(startSeconds: 0, endSeconds: 3, state: .aligned)
                ),
                ProjectSentence(
                    id: "sentence-2",
                    paragraphID: "paragraph-1",
                    text: "Again.",
                    language: "en",
                    boundary: ProjectTextBoundary(startSeconds: 3, endSeconds: 6, state: .manual)
                ),
            ],
            words: [
                ProjectWord(
                    id: "word-1",
                    paragraphID: "paragraph-1",
                    sentenceID: "sentence-1",
                    text: "Hello",
                    boundary: ProjectTextBoundary(startSeconds: 0, endSeconds: 1, state: .aligned)
                ),
                ProjectWord(
                    id: "word-2",
                    paragraphID: "paragraph-1",
                    sentenceID: "sentence-1",
                    text: "world",
                    boundary: ProjectTextBoundary(startSeconds: 1, endSeconds: 2, state: .stale)
                ),
            ]
        )
    }

    private func createLegacyDatabase(at url: URL, sourcePath: String) throws {
        var database: OpaquePointer?
        guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else {
            throw NSError(domain: "LegacyDatabase", code: 1)
        }
        defer { sqlite3_close(database) }
        let escapedPath = sourcePath.replacingOccurrences(of: "'", with: "''")
        let sql = """
            PRAGMA foreign_keys = ON;
            CREATE TABLE documents (
                id TEXT PRIMARY KEY, source_path TEXT NOT NULL UNIQUE,
                display_name TEXT NOT NULL, bookmark BLOB,
                duration_seconds REAL NOT NULL, created_at REAL NOT NULL, updated_at REAL NOT NULL
            );
            CREATE TABLE segments (
                id TEXT PRIMARY KEY, document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                ordinal INTEGER NOT NULL, start_seconds REAL NOT NULL, end_seconds REAL NOT NULL,
                text TEXT NOT NULL, language TEXT NOT NULL, updated_at REAL NOT NULL
            );
            CREATE TABLE word_timings (
                id TEXT PRIMARY KEY, document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                ordinal INTEGER NOT NULL, start_seconds REAL NOT NULL, end_seconds REAL NOT NULL,
                text TEXT NOT NULL
            );
            CREATE TABLE revisions (
                id TEXT PRIMARY KEY, document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                created_at REAL NOT NULL, reason TEXT NOT NULL
            );
            CREATE TABLE revision_segments (
                revision_id TEXT NOT NULL REFERENCES revisions(id) ON DELETE CASCADE,
                segment_id TEXT NOT NULL, ordinal INTEGER NOT NULL,
                start_seconds REAL NOT NULL, end_seconds REAL NOT NULL,
                text TEXT NOT NULL, language TEXT NOT NULL,
                PRIMARY KEY (revision_id, segment_id)
            );
            INSERT INTO documents VALUES ('legacy-document', '\(escapedPath)', 'source.wav', NULL, 10, 1, 1);
            INSERT INTO segments VALUES ('legacy-segment', 'legacy-document', 0, 1, 4, 'Legacy', 'en', 1);
            INSERT INTO word_timings VALUES ('legacy-word', 'legacy-document', 0, 1, 2, 'Legacy');
            """
        var errorMessage: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &errorMessage) == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? "unknown SQLite error"
            sqlite3_free(errorMessage)
            throw NSError(domain: "LegacyDatabase", code: 2, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }
}
