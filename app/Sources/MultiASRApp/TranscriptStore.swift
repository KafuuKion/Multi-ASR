import Foundation
import SQLite3

struct RevisionSummary: Identifiable, Sendable {
    let id: String
    let createdAt: Date
    let reason: String
    let segmentCount: Int
}

struct StoredDocument: Sendable {
    let id: String
    let segments: [TranscriptSegment]
    let words: [WordTiming]
    let revisions: [RevisionSummary]
}

struct RestoredRevision: Sendable {
    let segments: [TranscriptSegment]
    let createdRevision: RevisionSummary
}

struct RealtimeSessionSummary: Identifiable, Sendable {
    let id: String
    let createdAt: Date
    let modelID: String
    let durationSeconds: Double
    let segmentCount: Int
    let preview: String
}

struct StoredRealtimeSession: Sendable {
    let summary: RealtimeSessionSummary
    let segments: [RealtimeTranscriptSegment]
}

enum TranscriptStoreError: LocalizedError, Sendable {
    case openFailed(String)
    case database(String)

    var errorDescription: String? {
        switch self {
        case let .openFailed(message):
            return "无法打开本地转录数据库：\(message)"
        case let .database(message):
            return "本地转录数据库操作失败：\(message)"
        }
    }
}

actor TranscriptStore {
    private let database: OpaquePointer
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    static func openDefault() throws -> TranscriptStore {
        try TranscriptStore(databaseURL: defaultDatabaseURL())
    }

    init(databaseURL: URL) throws {
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var handle: OpaquePointer?
        guard sqlite3_open_v2(
            databaseURL.path,
            &handle,
            SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            if let handle { sqlite3_close(handle) }
            throw TranscriptStoreError.openFailed(message)
        }
        database = handle
        do {
            try Self.execute(
                database: handle,
                sql: """
                PRAGMA foreign_keys = ON;
                PRAGMA journal_mode = WAL;
                CREATE TABLE IF NOT EXISTS documents (
                    id TEXT PRIMARY KEY,
                    source_path TEXT NOT NULL UNIQUE,
                    display_name TEXT NOT NULL,
                    bookmark BLOB,
                    duration_seconds REAL NOT NULL,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS segments (
                    id TEXT PRIMARY KEY,
                    document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                    ordinal INTEGER NOT NULL,
                    start_seconds REAL NOT NULL,
                    end_seconds REAL NOT NULL,
                    text TEXT NOT NULL,
                    language TEXT NOT NULL,
                    updated_at REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS segments_document_ordinal
                    ON segments(document_id, ordinal);
                CREATE TABLE IF NOT EXISTS word_timings (
                    id TEXT PRIMARY KEY,
                    document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                    ordinal INTEGER NOT NULL,
                    start_seconds REAL NOT NULL,
                    end_seconds REAL NOT NULL,
                    text TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS word_timings_document_ordinal
                    ON word_timings(document_id, ordinal);
                CREATE TABLE IF NOT EXISTS revisions (
                    id TEXT PRIMARY KEY,
                    document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                    created_at REAL NOT NULL,
                    reason TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS revisions_document_created
                    ON revisions(document_id, created_at DESC);
                CREATE TABLE IF NOT EXISTS revision_segments (
                    revision_id TEXT NOT NULL REFERENCES revisions(id) ON DELETE CASCADE,
                    segment_id TEXT NOT NULL,
                    ordinal INTEGER NOT NULL,
                    start_seconds REAL NOT NULL,
                    end_seconds REAL NOT NULL,
                    text TEXT NOT NULL,
                    language TEXT NOT NULL,
                    PRIMARY KEY (revision_id, segment_id)
                );
                CREATE TABLE IF NOT EXISTS realtime_sessions (
                    id TEXT PRIMARY KEY,
                    created_at REAL NOT NULL,
                    model_id TEXT NOT NULL,
                    duration_seconds REAL NOT NULL,
                    preview TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS realtime_sessions_created
                    ON realtime_sessions(created_at DESC);
                CREATE TABLE IF NOT EXISTS realtime_segments (
                    id TEXT PRIMARY KEY,
                    session_id TEXT NOT NULL REFERENCES realtime_sessions(id) ON DELETE CASCADE,
                    ordinal INTEGER NOT NULL,
                    start_seconds REAL NOT NULL,
                    end_seconds REAL NOT NULL,
                    text TEXT NOT NULL,
                    language TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS realtime_segments_session_ordinal
                    ON realtime_segments(session_id, ordinal);
                """
            )
        } catch {
            sqlite3_close(handle)
            throw error
        }
    }

    func openDocument(url: URL, durationSeconds: Double) throws -> StoredDocument {
        let sourcePath = url.standardizedFileURL.path
        let now = Date().timeIntervalSince1970
        let bookmark = try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let documentID: String

        if let existingID = try lookupDocumentID(for: sourcePath) {
            documentID = existingID
            let statement = try prepare(
                "UPDATE documents SET display_name = ?, bookmark = ?, duration_seconds = ?, updated_at = ? WHERE id = ?"
            )
            defer { sqlite3_finalize(statement) }
            bind(url.lastPathComponent, to: statement, at: 1)
            bind(bookmark, to: statement, at: 2)
            sqlite3_bind_double(statement, 3, durationSeconds)
            sqlite3_bind_double(statement, 4, now)
            bind(documentID, to: statement, at: 5)
            try stepDone(statement)
        } else {
            documentID = UUID().uuidString
            let statement = try prepare(
                "INSERT INTO documents (id, source_path, display_name, bookmark, duration_seconds, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)"
            )
            defer { sqlite3_finalize(statement) }
            bind(documentID, to: statement, at: 1)
            bind(sourcePath, to: statement, at: 2)
            bind(url.lastPathComponent, to: statement, at: 3)
            bind(bookmark, to: statement, at: 4)
            sqlite3_bind_double(statement, 5, durationSeconds)
            sqlite3_bind_double(statement, 6, now)
            sqlite3_bind_double(statement, 7, now)
            try stepDone(statement)
        }

        return StoredDocument(
            id: documentID,
            segments: try loadSegments(documentID: documentID),
            words: try loadWords(documentID: documentID),
            revisions: try loadRevisions(documentID: documentID)
        )
    }

    func replaceSegments(documentID: String, segments: [TranscriptSegment]) throws {
        try transaction {
            try replaceSegmentsWithoutTransaction(documentID: documentID, segments: segments)
        }
    }

    func replaceWords(documentID: String, words: [WordTiming]) throws {
        try transaction {
            let delete = try prepare("DELETE FROM word_timings WHERE document_id = ?")
            bind(documentID, to: delete, at: 1)
            defer { sqlite3_finalize(delete) }
            try stepDone(delete)

            let insert = try prepare(
                "INSERT INTO word_timings (id, document_id, ordinal, start_seconds, end_seconds, text) VALUES (?, ?, ?, ?, ?, ?)"
            )
            defer { sqlite3_finalize(insert) }
            for (ordinal, word) in words.enumerated() {
                sqlite3_reset(insert)
                sqlite3_clear_bindings(insert)
                bind(word.id, to: insert, at: 1)
                bind(documentID, to: insert, at: 2)
                sqlite3_bind_int(insert, 3, Int32(ordinal))
                sqlite3_bind_double(insert, 4, word.startSeconds)
                sqlite3_bind_double(insert, 5, word.endSeconds)
                bind(word.text, to: insert, at: 6)
                try stepDone(insert)
            }
        }
    }

    func createRevision(
        documentID: String,
        segments: [TranscriptSegment],
        reason: String
    ) throws -> RevisionSummary {
        try transaction {
            try createRevisionWithoutTransaction(documentID: documentID, segments: segments, reason: reason)
        }
    }

    func restoreRevision(documentID: String, revisionID: String) throws -> RestoredRevision {
        try transaction {
            let segments = try loadRevisionSegments(revisionID: revisionID)
            guard !segments.isEmpty else {
                throw TranscriptStoreError.database("修订版本不存在或不包含段落。")
            }
            try replaceSegmentsWithoutTransaction(documentID: documentID, segments: segments)
            let summary = try createRevisionWithoutTransaction(
                documentID: documentID,
                segments: segments,
                reason: "恢复版本"
            )
            return RestoredRevision(segments: segments, createdRevision: summary)
        }
    }

    func loadRevisions(documentID: String) throws -> [RevisionSummary] {
        let statement = try prepare(
            """
            SELECT r.id, r.created_at, r.reason, COUNT(rs.segment_id)
            FROM revisions r
            LEFT JOIN revision_segments rs ON rs.revision_id = r.id
            WHERE r.document_id = ?
            GROUP BY r.id
            ORDER BY r.created_at DESC
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(documentID, to: statement, at: 1)
        var revisions: [RevisionSummary] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            revisions.append(
                RevisionSummary(
                    id: columnText(statement, at: 0),
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                    reason: columnText(statement, at: 2),
                    segmentCount: Int(sqlite3_column_int(statement, 3))
                )
            )
        }
        return revisions
    }

    func saveRealtimeSession(
        id: String,
        modelID: String,
        durationSeconds: Double,
        segments: [RealtimeTranscriptSegment]
    ) throws {
        guard !segments.isEmpty else { return }
        let preview = segments.map(\.text).joined(separator: " ").prefix(160)
        try transaction {
            let session = try prepare(
                "INSERT OR REPLACE INTO realtime_sessions (id, created_at, model_id, duration_seconds, preview) VALUES (?, ?, ?, ?, ?)"
            )
            defer { sqlite3_finalize(session) }
            bind(id, to: session, at: 1)
            sqlite3_bind_double(session, 2, Date().timeIntervalSince1970)
            bind(modelID, to: session, at: 3)
            sqlite3_bind_double(session, 4, durationSeconds)
            bind(String(preview), to: session, at: 5)
            try stepDone(session)

            let delete = try prepare("DELETE FROM realtime_segments WHERE session_id = ?")
            defer { sqlite3_finalize(delete) }
            bind(id, to: delete, at: 1)
            try stepDone(delete)

            let insert = try prepare(
                "INSERT INTO realtime_segments (id, session_id, ordinal, start_seconds, end_seconds, text, language) VALUES (?, ?, ?, ?, ?, ?, ?)"
            )
            defer { sqlite3_finalize(insert) }
            for (ordinal, segment) in segments.enumerated() {
                sqlite3_reset(insert)
                sqlite3_clear_bindings(insert)
                bind(segment.id, to: insert, at: 1)
                bind(id, to: insert, at: 2)
                sqlite3_bind_int(insert, 3, Int32(ordinal))
                sqlite3_bind_double(insert, 4, segment.startSeconds)
                sqlite3_bind_double(insert, 5, segment.endSeconds)
                bind(segment.text, to: insert, at: 6)
                bind(segment.language, to: insert, at: 7)
                try stepDone(insert)
            }
        }
    }

    func loadRealtimeSessions(limit: Int = 100) throws -> [RealtimeSessionSummary] {
        let statement = try prepare(
            """
            SELECT s.id, s.created_at, s.model_id, s.duration_seconds, s.preview,
                   COUNT(g.id)
            FROM realtime_sessions s
            LEFT JOIN realtime_segments g ON g.session_id = s.id
            GROUP BY s.id
            ORDER BY s.created_at DESC
            LIMIT ?
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(max(1, limit)))
        var sessions: [RealtimeSessionSummary] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            sessions.append(
                RealtimeSessionSummary(
                    id: columnText(statement, at: 0),
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                    modelID: columnText(statement, at: 2),
                    durationSeconds: sqlite3_column_double(statement, 3),
                    segmentCount: Int(sqlite3_column_int(statement, 5)),
                    preview: columnText(statement, at: 4)
                )
            )
        }
        return sessions
    }

    func loadRealtimeSession(id: String) throws -> StoredRealtimeSession? {
        guard let summary = try loadRealtimeSessions(limit: 500).first(where: { $0.id == id }) else {
            return nil
        }
        let statement = try prepare(
            "SELECT id, start_seconds, end_seconds, text, language FROM realtime_segments WHERE session_id = ? ORDER BY ordinal"
        )
        defer { sqlite3_finalize(statement) }
        bind(id, to: statement, at: 1)
        var segments: [RealtimeTranscriptSegment] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            segments.append(
                RealtimeTranscriptSegment(
                    id: columnText(statement, at: 0),
                    startSeconds: sqlite3_column_double(statement, 1),
                    endSeconds: sqlite3_column_double(statement, 2),
                    text: columnText(statement, at: 3),
                    language: columnText(statement, at: 4)
                )
            )
        }
        return StoredRealtimeSession(summary: summary, segments: segments)
    }

    static func defaultDatabaseURL() throws -> URL {
        let root = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return root
            .appending(path: "Multi-ASR", directoryHint: .isDirectory)
            .appending(path: "transcripts.sqlite3")
    }

    private func lookupDocumentID(for sourcePath: String) throws -> String? {
        let statement = try prepare("SELECT id FROM documents WHERE source_path = ?")
        defer { sqlite3_finalize(statement) }
        bind(sourcePath, to: statement, at: 1)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return columnText(statement, at: 0)
    }

    private func loadSegments(documentID: String) throws -> [TranscriptSegment] {
        let statement = try prepare(
            "SELECT id, start_seconds, end_seconds, text, language FROM segments WHERE document_id = ? ORDER BY ordinal"
        )
        defer { sqlite3_finalize(statement) }
        bind(documentID, to: statement, at: 1)
        var segments: [TranscriptSegment] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            segments.append(
                TranscriptSegment(
                    id: columnText(statement, at: 0),
                    startSeconds: sqlite3_column_double(statement, 1),
                    endSeconds: sqlite3_column_double(statement, 2),
                    text: columnText(statement, at: 3),
                    language: columnText(statement, at: 4)
                )
            )
        }
        return segments
    }

    private func loadWords(documentID: String) throws -> [WordTiming] {
        let statement = try prepare(
            "SELECT id, start_seconds, end_seconds, text FROM word_timings WHERE document_id = ? ORDER BY ordinal"
        )
        defer { sqlite3_finalize(statement) }
        bind(documentID, to: statement, at: 1)
        var words: [WordTiming] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            words.append(
                WordTiming(
                    id: columnText(statement, at: 0),
                    startSeconds: sqlite3_column_double(statement, 1),
                    endSeconds: sqlite3_column_double(statement, 2),
                    text: columnText(statement, at: 3)
                )
            )
        }
        return words
    }

    private func loadRevisionSegments(revisionID: String) throws -> [TranscriptSegment] {
        let statement = try prepare(
            "SELECT segment_id, start_seconds, end_seconds, text, language FROM revision_segments WHERE revision_id = ? ORDER BY ordinal"
        )
        defer { sqlite3_finalize(statement) }
        bind(revisionID, to: statement, at: 1)
        var segments: [TranscriptSegment] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            segments.append(
                TranscriptSegment(
                    id: columnText(statement, at: 0),
                    startSeconds: sqlite3_column_double(statement, 1),
                    endSeconds: sqlite3_column_double(statement, 2),
                    text: columnText(statement, at: 3),
                    language: columnText(statement, at: 4)
                )
            )
        }
        return segments
    }

    private func replaceSegmentsWithoutTransaction(
        documentID: String,
        segments: [TranscriptSegment]
    ) throws {
        let delete = try prepare("DELETE FROM segments WHERE document_id = ?")
        bind(documentID, to: delete, at: 1)
        defer { sqlite3_finalize(delete) }
        try stepDone(delete)

        let insert = try prepare(
            "INSERT INTO segments (id, document_id, ordinal, start_seconds, end_seconds, text, language, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
        )
        defer { sqlite3_finalize(insert) }
        let now = Date().timeIntervalSince1970
        for (ordinal, segment) in segments.enumerated() {
            sqlite3_reset(insert)
            sqlite3_clear_bindings(insert)
            bind(segment.id, to: insert, at: 1)
            bind(documentID, to: insert, at: 2)
            sqlite3_bind_int(insert, 3, Int32(ordinal))
            sqlite3_bind_double(insert, 4, segment.startSeconds)
            sqlite3_bind_double(insert, 5, segment.endSeconds)
            bind(segment.text, to: insert, at: 6)
            bind(segment.language, to: insert, at: 7)
            sqlite3_bind_double(insert, 8, now)
            try stepDone(insert)
        }

        let update = try prepare("UPDATE documents SET updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(update) }
        sqlite3_bind_double(update, 1, now)
        bind(documentID, to: update, at: 2)
        try stepDone(update)
    }

    private func createRevisionWithoutTransaction(
        documentID: String,
        segments: [TranscriptSegment],
        reason: String
    ) throws -> RevisionSummary {
        let revisionID = UUID().uuidString
        let createdAt = Date()
        let revision = try prepare(
            "INSERT INTO revisions (id, document_id, created_at, reason) VALUES (?, ?, ?, ?)"
        )
        defer { sqlite3_finalize(revision) }
        bind(revisionID, to: revision, at: 1)
        bind(documentID, to: revision, at: 2)
        sqlite3_bind_double(revision, 3, createdAt.timeIntervalSince1970)
        bind(reason, to: revision, at: 4)
        try stepDone(revision)

        let snapshot = try prepare(
            "INSERT INTO revision_segments (revision_id, segment_id, ordinal, start_seconds, end_seconds, text, language) VALUES (?, ?, ?, ?, ?, ?, ?)"
        )
        defer { sqlite3_finalize(snapshot) }
        for (ordinal, segment) in segments.enumerated() {
            sqlite3_reset(snapshot)
            sqlite3_clear_bindings(snapshot)
            bind(revisionID, to: snapshot, at: 1)
            bind(segment.id, to: snapshot, at: 2)
            sqlite3_bind_int(snapshot, 3, Int32(ordinal))
            sqlite3_bind_double(snapshot, 4, segment.startSeconds)
            sqlite3_bind_double(snapshot, 5, segment.endSeconds)
            bind(segment.text, to: snapshot, at: 6)
            bind(segment.language, to: snapshot, at: 7)
            try stepDone(snapshot)
        }
        return RevisionSummary(
            id: revisionID,
            createdAt: createdAt,
            reason: reason,
            segmentCount: segments.count
        )
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func execute(_ sql: String) throws {
        try Self.execute(database: database, sql: sql)
    }

    private static func execute(database: OpaquePointer, sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &message) == SQLITE_OK else {
            let detail = message.map { String(cString: $0) }
                ?? String(cString: sqlite3_errmsg(database))
            sqlite3_free(message)
            throw TranscriptStoreError.database(detail)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw TranscriptStoreError.database(String(cString: sqlite3_errmsg(database)))
        }
        return statement
    }

    private func stepDone(_ statement: OpaquePointer) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw TranscriptStoreError.database(String(cString: sqlite3_errmsg(database)))
        }
    }

    private func bind(_ value: String, to statement: OpaquePointer, at index: Int32) {
        sqlite3_bind_text(statement, index, value, -1, transient)
    }

    private func bind(_ value: Data?, to statement: OpaquePointer, at index: Int32) {
        guard let value else {
            sqlite3_bind_null(statement, index)
            return
        }
        _ = value.withUnsafeBytes { bytes in
            sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(bytes.count), transient)
        }
    }

    private func columnText(_ statement: OpaquePointer, at index: Int32) -> String {
        guard let text = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: text)
    }
}
