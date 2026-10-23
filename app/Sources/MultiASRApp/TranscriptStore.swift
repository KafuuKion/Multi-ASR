import Foundation
import SQLite3

struct RevisionSummary: Identifiable, Sendable, Equatable {
    let id: String
    let createdAt: Date
    let reason: String
    let segmentCount: Int
    var note: String = ""
}

struct StoredRevisionSnapshot: Sendable {
    let summary: RevisionSummary
    let structure: TranscriptStructure
    let structureVersion: Int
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

struct RestoredStructureRevision: Sendable {
    let structure: TranscriptStructure
    let createdRevision: RevisionSummary
}

struct RestoredKaraokeRevision: Sendable {
    let project: KaraokeProject
    let createdRevision: KaraokeRevisionSummary
}

struct RealtimeSessionSummary: Identifiable, Sendable {
    let id: String
    let createdAt: Date
    let modelID: String
    let durationSeconds: Double
    let segmentCount: Int
    let preview: String
    var recording: RealtimeRecordingMetadata? = nil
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
            try Self.createAndMigrateSchema(database: handle)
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

    func relinkDocument(documentID: String, to url: URL, durationSeconds: Double? = nil) throws {
        let bookmark = try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let statement = try prepare(
            """
            UPDATE documents
            SET source_path = ?, display_name = ?, bookmark = ?,
                duration_seconds = COALESCE(?, duration_seconds), updated_at = ?
            WHERE id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(url.standardizedFileURL.path, to: statement, at: 1)
        bind(url.lastPathComponent, to: statement, at: 2)
        bind(bookmark, to: statement, at: 3)
        bind(durationSeconds, to: statement, at: 4)
        sqlite3_bind_double(statement, 5, Date().timeIntervalSince1970)
        bind(documentID, to: statement, at: 6)
        try stepDone(statement)
    }

    func replaceSegments(documentID: String, segments: [TranscriptSegment]) throws {
        try transaction {
            try replaceSegmentsWithoutTransaction(documentID: documentID, segments: segments)
        }
    }

    func replaceWords(documentID: String, words: [WordTiming]) throws {
        let projectWords = words.map {
            ProjectWord(
                id: $0.id,
                paragraphID: nil,
                sentenceID: nil,
                text: $0.text,
                boundary: ProjectTextBoundary(
                    startSeconds: $0.startSeconds,
                    endSeconds: $0.endSeconds,
                    state: $0.timingState
                )
            )
        }
        try transaction {
            try replaceProjectWordsWithoutTransaction(documentID: documentID, words: projectWords)
        }
    }

    func loadStructure(documentID: String) throws -> TranscriptStructure {
        TranscriptStructure(
            paragraphs: try loadProjectParagraphs(documentID: documentID),
            sentences: try loadProjectSentences(documentID: documentID),
            words: try loadProjectWords(documentID: documentID)
        )
    }

    func replaceStructure(documentID: String, structure: TranscriptStructure) throws {
        try transaction {
            try replaceStructureWithoutTransaction(documentID: documentID, structure: structure)
        }
    }

    /// Invalidate only sentence boundaries. Replacing a previously read full
    /// structure here could overwrite newer text, new paragraphs or word edits.
    func markSentenceTimingsStale(documentID: String, paragraphID: String) throws -> [ProjectSentence] {
        try transaction {
            let update = try prepare("UPDATE sentences SET timing_state = CASE WHEN start_seconds IS NULL THEN 'unresolved' ELSE 'stale' END WHERE document_id = ? AND paragraph_id = ?")
            defer { sqlite3_finalize(update) }
            bind(documentID, to: update, at: 1)
            bind(paragraphID, to: update, at: 2)
            try stepDone(update)
            return try loadProjectSentences(documentID: documentID).filter { $0.paragraphID == paragraphID }
        }
    }

    func updateParagraphTiming(
        documentID: String,
        paragraphID: String,
        boundary: ProjectTextBoundary
    ) throws {
        try updateBoundary(
            table: "segments",
            id: paragraphID,
            documentID: documentID,
            boundary: boundary
        )
    }

    func updateSentenceTiming(
        documentID: String,
        sentenceID: String,
        boundary: ProjectTextBoundary
    ) throws {
        try updateBoundary(
            table: "sentences",
            id: sentenceID,
            documentID: documentID,
            boundary: boundary
        )
    }

    func updateWordTiming(
        documentID: String,
        wordID: String,
        boundary: ProjectTextBoundary
    ) throws {
        try updateBoundary(
            table: "word_timings",
            id: wordID,
            documentID: documentID,
            boundary: boundary
        )
    }

    func createRevision(
        documentID: String,
        segments: [TranscriptSegment],
        reason: String
    ) throws -> RevisionSummary {
        try transaction {
            var structure = try loadStructure(documentID: documentID)
            let existing = Dictionary(uniqueKeysWithValues: structure.paragraphs.map { ($0.id, $0) })
            structure.paragraphs = segments.map { segment in
                ProjectParagraph(
                    id: segment.id,
                    text: segment.text,
                    language: segment.language,
                    boundary: existing[segment.id]?.boundary ?? ProjectTextBoundary(
                        startSeconds: segment.startSeconds,
                        endSeconds: segment.endSeconds,
                        state: .aligned
                    )
                )
            }
            return try createRevisionWithoutTransaction(
                documentID: documentID,
                structure: structure,
                reason: reason
            )
        }
    }

    func createStructureRevision(documentID: String, reason: String) throws -> RevisionSummary {
        try transaction {
            try createRevisionWithoutTransaction(
                documentID: documentID,
                structure: loadStructure(documentID: documentID),
                reason: reason
            )
        }
    }

    func restoreRevision(documentID: String, revisionID: String) throws -> RestoredRevision {
        try transaction {
            let structureVersion = try revisionStructureVersion(documentID: documentID, revisionID: revisionID)
            let revisionStructure = try loadRevisionStructure(revisionID: revisionID)
            guard !revisionStructure.paragraphs.isEmpty else {
                throw TranscriptStoreError.database("修订版本不存在或不包含段落。")
            }
            let restoredStructure: TranscriptStructure
            if structureVersion == 0 {
                try replaceSegmentsWithoutTransaction(
                    documentID: documentID,
                    segments: revisionStructure.paragraphs.map(Self.transcriptSegment)
                )
                restoredStructure = try loadStructure(documentID: documentID)
            } else {
                try replaceStructureWithoutTransaction(documentID: documentID, structure: revisionStructure)
                restoredStructure = revisionStructure
            }
            let summary = try createRevisionWithoutTransaction(
                documentID: documentID,
                structure: restoredStructure,
                reason: "恢复版本"
            )
            return RestoredRevision(
                segments: restoredStructure.paragraphs.map(Self.transcriptSegment),
                createdRevision: summary
            )
        }
    }

    func restoreStructureRevision(
        documentID: String,
        revisionID: String
    ) throws -> RestoredStructureRevision {
        try transaction {
            let structureVersion = try revisionStructureVersion(documentID: documentID, revisionID: revisionID)
            let revisionStructure = try loadRevisionStructure(revisionID: revisionID)
            guard !revisionStructure.paragraphs.isEmpty else {
                throw TranscriptStoreError.database("修订版本不存在或不包含段落。")
            }
            let restoredStructure: TranscriptStructure
            if structureVersion == 0 {
                try replaceSegmentsWithoutTransaction(
                    documentID: documentID,
                    segments: revisionStructure.paragraphs.map(Self.transcriptSegment)
                )
                restoredStructure = try loadStructure(documentID: documentID)
            } else {
                try replaceStructureWithoutTransaction(documentID: documentID, structure: revisionStructure)
                restoredStructure = revisionStructure
            }
            let summary = try createRevisionWithoutTransaction(
                documentID: documentID,
                structure: restoredStructure,
                reason: "恢复版本"
            )
            return RestoredStructureRevision(structure: restoredStructure, createdRevision: summary)
        }
    }

    func loadRevisions(documentID: String) throws -> [RevisionSummary] {
        let statement = try prepare(
            """
            SELECT r.id, r.created_at, r.reason, COUNT(rs.segment_id), r.note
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
                    segmentCount: Int(sqlite3_column_int(statement, 3)),
                    note: columnText(statement, at: 4)
                )
            )
        }
        return revisions
    }

    func loadRevisionSnapshot(documentID: String, revisionID: String) throws -> StoredRevisionSnapshot {
        let version = try revisionStructureVersion(documentID: documentID, revisionID: revisionID)
        return StoredRevisionSnapshot(
            summary: try loadRevisionSummary(documentID: documentID, revisionID: revisionID),
            structure: try loadRevisionStructure(revisionID: revisionID),
            structureVersion: version
        )
    }

    /// Notes belong to revision metadata; immutable transcript snapshots remain untouched.
    func updateRevisionNote(documentID: String, revisionID: String, note: String) throws -> RevisionSummary {
        try transaction {
            _ = try revisionStructureVersion(documentID: documentID, revisionID: revisionID)
            let statement = try prepare("UPDATE revisions SET note = ? WHERE id = ? AND document_id = ?")
            defer { sqlite3_finalize(statement) }
            bind(note, to: statement, at: 1)
            bind(revisionID, to: statement, at: 2)
            bind(documentID, to: statement, at: 3)
            try stepDone(statement)
            return try loadRevisionSummary(documentID: documentID, revisionID: revisionID)
        }
    }

    func saveKaraokeProject(documentID: String, project: KaraokeProject) throws {
        try transaction {
            try saveKaraokeProjectWithoutTransaction(documentID: documentID, project: project)
            try touchDocument(documentID)
        }
    }

    func loadKaraokeProject(documentID: String) throws -> KaraokeProject? {
        let statement = try prepare("SELECT project_json FROM karaoke_states WHERE document_id = ?")
        defer { sqlite3_finalize(statement) }
        bind(documentID, to: statement, at: 1)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        let data = Data(columnText(statement, at: 0).utf8)
        do {
            return try JSONDecoder().decode(KaraokeProject.self, from: data)
        } catch {
            throw TranscriptStoreError.database("歌词工作副本无法解码：\(error.localizedDescription)")
        }
    }

    func createKaraokeRevision(
        documentID: String,
        project: KaraokeProject,
        reason: String
    ) throws -> KaraokeRevisionSummary {
        try transaction {
            try createKaraokeRevisionWithoutTransaction(
                documentID: documentID,
                project: project,
                reason: reason
            )
        }
    }

    func loadKaraokeRevisions(documentID: String) throws -> [KaraokeRevisionSummary] {
        let statement = try prepare(
            "SELECT id, created_at, reason, line_count FROM karaoke_revisions WHERE document_id = ? ORDER BY created_at DESC"
        )
        defer { sqlite3_finalize(statement) }
        bind(documentID, to: statement, at: 1)
        var revisions: [KaraokeRevisionSummary] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            revisions.append(
                KaraokeRevisionSummary(
                    id: columnText(statement, at: 0),
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                    reason: columnText(statement, at: 2),
                    lineCount: Int(sqlite3_column_int(statement, 3))
                )
            )
        }
        return revisions
    }

    func restoreKaraokeRevision(
        documentID: String,
        revisionID: String
    ) throws -> RestoredKaraokeRevision {
        try transaction {
            let statement = try prepare(
                "SELECT project_json FROM karaoke_revisions WHERE id = ? AND document_id = ?"
            )
            defer { sqlite3_finalize(statement) }
            bind(revisionID, to: statement, at: 1)
            bind(documentID, to: statement, at: 2)
            guard sqlite3_step(statement) == SQLITE_ROW else {
                throw TranscriptStoreError.database("歌词修订版本不存在。")
            }
            let data = Data(columnText(statement, at: 0).utf8)
            let project: KaraokeProject
            do {
                project = try JSONDecoder().decode(KaraokeProject.self, from: data)
            } catch {
                throw TranscriptStoreError.database("歌词修订无法解码：\(error.localizedDescription)")
            }
            try saveKaraokeProjectWithoutTransaction(documentID: documentID, project: project)
            let created = try createKaraokeRevisionWithoutTransaction(
                documentID: documentID,
                project: project,
                reason: "恢复歌词版本"
            )
            try touchDocument(documentID)
            return RestoredKaraokeRevision(project: project, createdRevision: created)
        }
    }

    func saveRealtimeSession(
        id: String,
        modelID: String,
        durationSeconds: Double,
        segments: [RealtimeTranscriptSegment],
        recording: RealtimeRecordingMetadata? = nil
    ) throws {
        guard !segments.isEmpty || recording != nil else { return }
        let preview = segments.map(\.text).joined(separator: " ").prefix(160)
        let recordingJSON = try recording.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        try transaction {
            let session = try prepare(
                """
                INSERT INTO realtime_sessions (id, created_at, model_id, duration_seconds, preview, recording_json)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET model_id = excluded.model_id,
                    duration_seconds = excluded.duration_seconds, preview = excluded.preview,
                    recording_json = COALESCE(excluded.recording_json, realtime_sessions.recording_json)
                """
            )
            defer { sqlite3_finalize(session) }
            bind(id, to: session, at: 1)
            sqlite3_bind_double(session, 2, Date().timeIntervalSince1970)
            bind(modelID, to: session, at: 3)
            sqlite3_bind_double(session, 4, durationSeconds)
            bind(String(preview), to: session, at: 5)
            bind(recordingJSON, to: session, at: 6)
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
                   COUNT(g.id), s.recording_json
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
                    preview: columnText(statement, at: 4),
                    recording: try recordingMetadata(statement, at: 6)
                )
            )
        }
        return sessions
    }

    func loadRealtimeSession(id: String) throws -> StoredRealtimeSession? {
        let session = try prepare("SELECT id, created_at, model_id, duration_seconds, preview, recording_json FROM realtime_sessions WHERE id = ?")
        defer { sqlite3_finalize(session) }
        bind(id, to: session, at: 1)
        guard sqlite3_step(session) == SQLITE_ROW else { return nil }
        let summary = RealtimeSessionSummary(id: columnText(session, at: 0), createdAt: Date(timeIntervalSince1970: sqlite3_column_double(session, 1)), modelID: columnText(session, at: 2), durationSeconds: sqlite3_column_double(session, 3), segmentCount: try realtimeSegmentCount(id: id), preview: columnText(session, at: 4), recording: try recordingMetadata(session, at: 5))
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

    func updateRealtimeRecording(id: String, recording: RealtimeRecordingMetadata) throws {
        let statement = try prepare("UPDATE realtime_sessions SET recording_json = ? WHERE id = ?")
        defer { sqlite3_finalize(statement) }
        bind(String(decoding: try JSONEncoder().encode(recording), as: UTF8.self), to: statement, at: 1)
        bind(id, to: statement, at: 2)
        try stepDone(statement)
        guard sqlite3_changes(database) > 0 else {
            throw TranscriptStoreError.database("实时录音历史不存在。")
        }
    }

    private func recordingMetadata(_ statement: OpaquePointer, at index: Int32) throws -> RealtimeRecordingMetadata? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        do {
            var metadata = try JSONDecoder().decode(RealtimeRecordingMetadata.self, from: Data(columnText(statement, at: index).utf8))
            // A process interrupted during conversion leaves its master usable.
            if metadata.conversionState == .converting {
                metadata.conversionState = .captured
                metadata.conversionError = "上次格式转换未完成，可重新转换。"
            }
            return metadata
        } catch {
            throw TranscriptStoreError.database("实时录音信息无法解码：\(error.localizedDescription)")
        }
    }

    private func realtimeSegmentCount(id: String) throws -> Int {
        let statement = try prepare("SELECT COUNT(*) FROM realtime_segments WHERE session_id = ?")
        defer { sqlite3_finalize(statement) }
        bind(id, to: statement, at: 1)
        guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int(statement, 0))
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

    private static func createAndMigrateSchema(database: OpaquePointer) throws {
        try execute(database: database, sql: """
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
                start_seconds REAL,
                end_seconds REAL,
                text TEXT NOT NULL,
                language TEXT NOT NULL,
                timing_state TEXT NOT NULL DEFAULT 'aligned',
                updated_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS word_timings (
                id TEXT PRIMARY KEY,
                document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                paragraph_id TEXT,
                sentence_id TEXT,
                ordinal INTEGER NOT NULL,
                start_seconds REAL,
                end_seconds REAL,
                text TEXT NOT NULL,
                timing_state TEXT NOT NULL DEFAULT 'aligned'
            );
            CREATE TABLE IF NOT EXISTS revisions (
                id TEXT PRIMARY KEY,
                document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                created_at REAL NOT NULL,
                reason TEXT NOT NULL,
                structure_version INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS revision_segments (
                revision_id TEXT NOT NULL REFERENCES revisions(id) ON DELETE CASCADE,
                segment_id TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                start_seconds REAL,
                end_seconds REAL,
                text TEXT NOT NULL,
                language TEXT NOT NULL,
                timing_state TEXT NOT NULL DEFAULT 'aligned',
                PRIMARY KEY (revision_id, segment_id)
            );
            CREATE TABLE IF NOT EXISTS karaoke_states (
                document_id TEXT PRIMARY KEY REFERENCES documents(id) ON DELETE CASCADE,
                project_json TEXT NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS karaoke_revisions (
                id TEXT PRIMARY KEY,
                document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                created_at REAL NOT NULL,
                reason TEXT NOT NULL,
                line_count INTEGER NOT NULL,
                project_json TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS realtime_sessions (
                id TEXT PRIMARY KEY,
                created_at REAL NOT NULL,
                model_id TEXT NOT NULL,
                duration_seconds REAL NOT NULL,
                preview TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS realtime_segments (
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL REFERENCES realtime_sessions(id) ON DELETE CASCADE,
                ordinal INTEGER NOT NULL,
                start_seconds REAL NOT NULL,
                end_seconds REAL NOT NULL,
                text TEXT NOT NULL,
                language TEXT NOT NULL
            );
            """)
        try ensureColumn(database: database, table: "segments", definition: "timing_state TEXT NOT NULL DEFAULT 'aligned'")
        try ensureColumn(database: database, table: "word_timings", definition: "paragraph_id TEXT")
        try ensureColumn(database: database, table: "word_timings", definition: "sentence_id TEXT")
        try ensureColumn(database: database, table: "word_timings", definition: "timing_state TEXT NOT NULL DEFAULT 'aligned'")
        try ensureColumn(database: database, table: "revisions", definition: "structure_version INTEGER NOT NULL DEFAULT 0")
        try ensureColumn(database: database, table: "revisions", definition: "note TEXT NOT NULL DEFAULT ''")
        try ensureColumn(database: database, table: "revision_segments", definition: "timing_state TEXT NOT NULL DEFAULT 'aligned'")
        try ensureColumn(database: database, table: "realtime_sessions", definition: "recording_json TEXT")
        try rebuildLegacyBoundaryTablesIfNeeded(database: database)
        try execute(database: database, sql: """
            CREATE TABLE IF NOT EXISTS sentences (
                id TEXT PRIMARY KEY,
                document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                paragraph_id TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                start_seconds REAL,
                end_seconds REAL,
                text TEXT NOT NULL,
                language TEXT NOT NULL,
                timing_state TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS revision_sentences (
                revision_id TEXT NOT NULL REFERENCES revisions(id) ON DELETE CASCADE,
                sentence_id TEXT NOT NULL,
                paragraph_id TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                start_seconds REAL,
                end_seconds REAL,
                text TEXT NOT NULL,
                language TEXT NOT NULL,
                timing_state TEXT NOT NULL,
                PRIMARY KEY (revision_id, sentence_id)
            );
            CREATE TABLE IF NOT EXISTS revision_words (
                revision_id TEXT NOT NULL REFERENCES revisions(id) ON DELETE CASCADE,
                word_id TEXT NOT NULL,
                paragraph_id TEXT,
                sentence_id TEXT,
                ordinal INTEGER NOT NULL,
                start_seconds REAL,
                end_seconds REAL,
                text TEXT NOT NULL,
                timing_state TEXT NOT NULL,
                PRIMARY KEY (revision_id, word_id)
            );
            CREATE INDEX IF NOT EXISTS segments_document_ordinal ON segments(document_id, ordinal);
            CREATE INDEX IF NOT EXISTS sentences_document_ordinal ON sentences(document_id, ordinal);
            CREATE INDEX IF NOT EXISTS word_timings_document_ordinal ON word_timings(document_id, ordinal);
            CREATE INDEX IF NOT EXISTS revisions_document_created ON revisions(document_id, created_at DESC);
            CREATE INDEX IF NOT EXISTS karaoke_revisions_document_created ON karaoke_revisions(document_id, created_at DESC);
            CREATE INDEX IF NOT EXISTS realtime_sessions_created ON realtime_sessions(created_at DESC);
            CREATE INDEX IF NOT EXISTS realtime_segments_session_ordinal ON realtime_segments(session_id, ordinal);
            PRAGMA user_version = 2;
            """)
    }

    private static func ensureColumn(
        database: OpaquePointer,
        table: String,
        definition: String
    ) throws {
        let column = definition.split(separator: " ", maxSplits: 1).first.map(String.init) ?? definition
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA table_info(\(table))", -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw TranscriptStoreError.database(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            if let name = sqlite3_column_text(statement, 1), String(cString: name) == column {
                return
            }
        }
        try execute(database: database, sql: "ALTER TABLE \(table) ADD COLUMN \(definition)")
    }


    private static func rebuildLegacyBoundaryTablesIfNeeded(database: OpaquePointer) throws {
        if try columnIsNotNull(database: database, table: "segments", column: "start_seconds") {
            try execute(database: database, sql: """
                BEGIN IMMEDIATE;
                CREATE TABLE segments_migration_v1 (
                    id TEXT PRIMARY KEY,
                    document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                    ordinal INTEGER NOT NULL,
                    start_seconds REAL,
                    end_seconds REAL,
                    text TEXT NOT NULL,
                    language TEXT NOT NULL,
                    timing_state TEXT NOT NULL DEFAULT 'aligned',
                    updated_at REAL NOT NULL
                );
                INSERT INTO segments_migration_v1
                    SELECT id, document_id, ordinal, start_seconds, end_seconds, text,
                           language, timing_state, updated_at
                    FROM segments;
                DROP TABLE segments;
                ALTER TABLE segments_migration_v1 RENAME TO segments;
                COMMIT;
                """)
        }
        if try columnIsNotNull(database: database, table: "word_timings", column: "start_seconds") {
            try execute(database: database, sql: """
                BEGIN IMMEDIATE;
                CREATE TABLE word_timings_migration_v1 (
                    id TEXT PRIMARY KEY,
                    document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                    paragraph_id TEXT,
                    sentence_id TEXT,
                    ordinal INTEGER NOT NULL,
                    start_seconds REAL,
                    end_seconds REAL,
                    text TEXT NOT NULL,
                    timing_state TEXT NOT NULL DEFAULT 'aligned'
                );
                INSERT INTO word_timings_migration_v1
                    SELECT id, document_id, paragraph_id, sentence_id, ordinal,
                           start_seconds, end_seconds, text, timing_state
                    FROM word_timings;
                DROP TABLE word_timings;
                ALTER TABLE word_timings_migration_v1 RENAME TO word_timings;
                COMMIT;
                """)
        }
        if try columnIsNotNull(database: database, table: "revision_segments", column: "start_seconds") {
            try execute(database: database, sql: """
                BEGIN IMMEDIATE;
                CREATE TABLE revision_segments_migration_v1 (
                    revision_id TEXT NOT NULL REFERENCES revisions(id) ON DELETE CASCADE,
                    segment_id TEXT NOT NULL,
                    ordinal INTEGER NOT NULL,
                    start_seconds REAL,
                    end_seconds REAL,
                    text TEXT NOT NULL,
                    language TEXT NOT NULL,
                    timing_state TEXT NOT NULL DEFAULT 'aligned',
                    PRIMARY KEY (revision_id, segment_id)
                );
                INSERT INTO revision_segments_migration_v1
                    SELECT revision_id, segment_id, ordinal, start_seconds, end_seconds,
                           text, language, timing_state
                    FROM revision_segments;
                DROP TABLE revision_segments;
                ALTER TABLE revision_segments_migration_v1 RENAME TO revision_segments;
                COMMIT;
                """)
        }
    }

    private static func columnIsNotNull(
        database: OpaquePointer,
        table: String,
        column: String
    ) throws -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA table_info(\(table))", -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw TranscriptStoreError.database(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let name = sqlite3_column_text(statement, 1), String(cString: name) == column else {
                continue
            }
            return sqlite3_column_int(statement, 3) != 0
        }
        return false
    }
    private func lookupDocumentID(for sourcePath: String) throws -> String? {
        let statement = try prepare("SELECT id FROM documents WHERE source_path = ?")
        defer { sqlite3_finalize(statement) }
        bind(sourcePath, to: statement, at: 1)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return columnText(statement, at: 0)
    }

    private func loadSegments(documentID: String) throws -> [TranscriptSegment] {
        try loadProjectParagraphs(documentID: documentID).map(Self.transcriptSegment)
    }

    private func loadWords(documentID: String) throws -> [WordTiming] {
        try loadProjectWords(documentID: documentID).compactMap { word in
            guard let start = word.boundary.startSeconds, let end = word.boundary.endSeconds else {
                return nil
            }
            return WordTiming(
                id: word.id,
                startSeconds: start,
                endSeconds: end,
                text: word.text,
                timingState: word.boundary.state
            )
        }
    }

    private func loadProjectParagraphs(documentID: String) throws -> [ProjectParagraph] {
        let statement = try prepare(
            "SELECT id, start_seconds, end_seconds, text, language, timing_state FROM segments WHERE document_id = ? ORDER BY ordinal"
        )
        defer { sqlite3_finalize(statement) }
        bind(documentID, to: statement, at: 1)
        var paragraphs: [ProjectParagraph] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            paragraphs.append(
                ProjectParagraph(
                    id: columnText(statement, at: 0),
                    text: columnText(statement, at: 3),
                    language: columnText(statement, at: 4),
                    boundary: boundary(statement, start: 1, end: 2, state: 5)
                )
            )
        }
        return paragraphs
    }

    private func loadProjectSentences(documentID: String) throws -> [ProjectSentence] {
        let statement = try prepare(
            "SELECT id, paragraph_id, start_seconds, end_seconds, text, language, timing_state FROM sentences WHERE document_id = ? ORDER BY ordinal"
        )
        defer { sqlite3_finalize(statement) }
        bind(documentID, to: statement, at: 1)
        var sentences: [ProjectSentence] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            sentences.append(
                ProjectSentence(
                    id: columnText(statement, at: 0),
                    paragraphID: columnText(statement, at: 1),
                    text: columnText(statement, at: 4),
                    language: columnText(statement, at: 5),
                    boundary: boundary(statement, start: 2, end: 3, state: 6)
                )
            )
        }
        return sentences
    }

    private func loadProjectWords(documentID: String) throws -> [ProjectWord] {
        let statement = try prepare(
            "SELECT id, paragraph_id, sentence_id, start_seconds, end_seconds, text, timing_state FROM word_timings WHERE document_id = ? ORDER BY ordinal"
        )
        defer { sqlite3_finalize(statement) }
        bind(documentID, to: statement, at: 1)
        var words: [ProjectWord] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            words.append(
                ProjectWord(
                    id: columnText(statement, at: 0),
                    paragraphID: columnOptionalText(statement, at: 1),
                    sentenceID: columnOptionalText(statement, at: 2),
                    text: columnText(statement, at: 5),
                    boundary: boundary(statement, start: 3, end: 4, state: 6)
                )
            )
        }
        return words
    }

    private func replaceStructureWithoutTransaction(
        documentID: String,
        structure: TranscriptStructure
    ) throws {
        try deleteRows(table: "word_timings", documentID: documentID)
        try deleteRows(table: "sentences", documentID: documentID)
        try deleteRows(table: "segments", documentID: documentID)
        try insertParagraphs(documentID: documentID, paragraphs: structure.paragraphs)
        try insertSentences(documentID: documentID, sentences: structure.sentences)
        try insertWords(documentID: documentID, words: structure.words)
        try touchDocument(documentID)
    }

    private func replaceSegmentsWithoutTransaction(
        documentID: String,
        segments: [TranscriptSegment]
    ) throws {
        let existingParagraphs = try loadProjectParagraphs(documentID: documentID)
        let incomingIDs = Set(segments.map(\.id))
        for paragraph in existingParagraphs where !incomingIDs.contains(paragraph.id) {
            let delete = try prepare("DELETE FROM segments WHERE document_id = ? AND id = ?")
            bind(documentID, to: delete, at: 1)
            bind(paragraph.id, to: delete, at: 2)
            try stepDone(delete)
            sqlite3_finalize(delete)
        }

        let upsert = try prepare(
            """
            INSERT INTO segments
                (id, document_id, ordinal, start_seconds, end_seconds, text, language, timing_state, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                ordinal = excluded.ordinal,
                start_seconds = excluded.start_seconds,
                end_seconds = excluded.end_seconds,
                text = excluded.text,
                language = excluded.language,
                updated_at = excluded.updated_at
            """
        )
        defer { sqlite3_finalize(upsert) }
        let now = Date().timeIntervalSince1970
        for (ordinal, segment) in segments.enumerated() {
            sqlite3_reset(upsert)
            sqlite3_clear_bindings(upsert)
            bind(segment.id, to: upsert, at: 1)
            bind(documentID, to: upsert, at: 2)
            sqlite3_bind_int(upsert, 3, Int32(ordinal))
            sqlite3_bind_double(upsert, 4, segment.startSeconds)
            sqlite3_bind_double(upsert, 5, segment.endSeconds)
            bind(segment.text, to: upsert, at: 6)
            bind(segment.language, to: upsert, at: 7)
            bind(segment.timingState.rawValue, to: upsert, at: 8)
            sqlite3_bind_double(upsert, 9, now)
            try stepDone(upsert)
        }
        try touchDocument(documentID)
    }

    private func replaceProjectWordsWithoutTransaction(
        documentID: String,
        words: [ProjectWord]
    ) throws {
        try deleteRows(table: "word_timings", documentID: documentID)
        try insertWords(documentID: documentID, words: words)
        try touchDocument(documentID)
    }

    private func insertParagraphs(documentID: String, paragraphs: [ProjectParagraph]) throws {
        let insert = try prepare(
            "INSERT INTO segments (id, document_id, ordinal, start_seconds, end_seconds, text, language, timing_state, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)"
        )
        defer { sqlite3_finalize(insert) }
        let now = Date().timeIntervalSince1970
        for (ordinal, paragraph) in paragraphs.enumerated() {
            sqlite3_reset(insert)
            sqlite3_clear_bindings(insert)
            bind(paragraph.id, to: insert, at: 1)
            bind(documentID, to: insert, at: 2)
            sqlite3_bind_int(insert, 3, Int32(ordinal))
            bind(paragraph.boundary.startSeconds, to: insert, at: 4)
            bind(paragraph.boundary.endSeconds, to: insert, at: 5)
            bind(paragraph.text, to: insert, at: 6)
            bind(paragraph.language, to: insert, at: 7)
            bind(paragraph.boundary.state.rawValue, to: insert, at: 8)
            sqlite3_bind_double(insert, 9, now)
            try stepDone(insert)
        }
    }

    private func insertSentences(documentID: String, sentences: [ProjectSentence]) throws {
        let insert = try prepare(
            "INSERT INTO sentences (id, document_id, paragraph_id, ordinal, start_seconds, end_seconds, text, language, timing_state) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)"
        )
        defer { sqlite3_finalize(insert) }
        for (ordinal, sentence) in sentences.enumerated() {
            sqlite3_reset(insert)
            sqlite3_clear_bindings(insert)
            bind(sentence.id, to: insert, at: 1)
            bind(documentID, to: insert, at: 2)
            bind(sentence.paragraphID, to: insert, at: 3)
            sqlite3_bind_int(insert, 4, Int32(ordinal))
            bind(sentence.boundary.startSeconds, to: insert, at: 5)
            bind(sentence.boundary.endSeconds, to: insert, at: 6)
            bind(sentence.text, to: insert, at: 7)
            bind(sentence.language, to: insert, at: 8)
            bind(sentence.boundary.state.rawValue, to: insert, at: 9)
            try stepDone(insert)
        }
    }

    private func insertWords(documentID: String, words: [ProjectWord]) throws {
        let insert = try prepare(
            "INSERT INTO word_timings (id, document_id, paragraph_id, sentence_id, ordinal, start_seconds, end_seconds, text, timing_state) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)"
        )
        defer { sqlite3_finalize(insert) }
        for (ordinal, word) in words.enumerated() {
            sqlite3_reset(insert)
            sqlite3_clear_bindings(insert)
            bind(word.id, to: insert, at: 1)
            bind(documentID, to: insert, at: 2)
            bind(word.paragraphID, to: insert, at: 3)
            bind(word.sentenceID, to: insert, at: 4)
            sqlite3_bind_int(insert, 5, Int32(ordinal))
            bind(word.boundary.startSeconds, to: insert, at: 6)
            bind(word.boundary.endSeconds, to: insert, at: 7)
            bind(word.text, to: insert, at: 8)
            bind(word.boundary.state.rawValue, to: insert, at: 9)
            try stepDone(insert)
        }
    }

    private func createRevisionWithoutTransaction(
        documentID: String,
        structure: TranscriptStructure,
        reason: String
    ) throws -> RevisionSummary {
        let revisionID = UUID().uuidString
        let createdAt = Date()
        let revision = try prepare(
            "INSERT INTO revisions (id, document_id, created_at, reason, structure_version) VALUES (?, ?, ?, ?, 1)"
        )
        defer { sqlite3_finalize(revision) }
        bind(revisionID, to: revision, at: 1)
        bind(documentID, to: revision, at: 2)
        sqlite3_bind_double(revision, 3, createdAt.timeIntervalSince1970)
        bind(reason, to: revision, at: 4)
        try stepDone(revision)

        let paragraphInsert = try prepare(
            "INSERT INTO revision_segments (revision_id, segment_id, ordinal, start_seconds, end_seconds, text, language, timing_state) VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
        )
        defer { sqlite3_finalize(paragraphInsert) }
        for (ordinal, paragraph) in structure.paragraphs.enumerated() {
            sqlite3_reset(paragraphInsert)
            sqlite3_clear_bindings(paragraphInsert)
            bind(revisionID, to: paragraphInsert, at: 1)
            bind(paragraph.id, to: paragraphInsert, at: 2)
            sqlite3_bind_int(paragraphInsert, 3, Int32(ordinal))
            bind(paragraph.boundary.startSeconds, to: paragraphInsert, at: 4)
            bind(paragraph.boundary.endSeconds, to: paragraphInsert, at: 5)
            bind(paragraph.text, to: paragraphInsert, at: 6)
            bind(paragraph.language, to: paragraphInsert, at: 7)
            bind(paragraph.boundary.state.rawValue, to: paragraphInsert, at: 8)
            try stepDone(paragraphInsert)
        }

        let sentenceInsert = try prepare(
            "INSERT INTO revision_sentences (revision_id, sentence_id, paragraph_id, ordinal, start_seconds, end_seconds, text, language, timing_state) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)"
        )
        defer { sqlite3_finalize(sentenceInsert) }
        for (ordinal, sentence) in structure.sentences.enumerated() {
            sqlite3_reset(sentenceInsert)
            sqlite3_clear_bindings(sentenceInsert)
            bind(revisionID, to: sentenceInsert, at: 1)
            bind(sentence.id, to: sentenceInsert, at: 2)
            bind(sentence.paragraphID, to: sentenceInsert, at: 3)
            sqlite3_bind_int(sentenceInsert, 4, Int32(ordinal))
            bind(sentence.boundary.startSeconds, to: sentenceInsert, at: 5)
            bind(sentence.boundary.endSeconds, to: sentenceInsert, at: 6)
            bind(sentence.text, to: sentenceInsert, at: 7)
            bind(sentence.language, to: sentenceInsert, at: 8)
            bind(sentence.boundary.state.rawValue, to: sentenceInsert, at: 9)
            try stepDone(sentenceInsert)
        }

        let wordInsert = try prepare(
            "INSERT INTO revision_words (revision_id, word_id, paragraph_id, sentence_id, ordinal, start_seconds, end_seconds, text, timing_state) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)"
        )
        defer { sqlite3_finalize(wordInsert) }
        for (ordinal, word) in structure.words.enumerated() {
            sqlite3_reset(wordInsert)
            sqlite3_clear_bindings(wordInsert)
            bind(revisionID, to: wordInsert, at: 1)
            bind(word.id, to: wordInsert, at: 2)
            bind(word.paragraphID, to: wordInsert, at: 3)
            bind(word.sentenceID, to: wordInsert, at: 4)
            sqlite3_bind_int(wordInsert, 5, Int32(ordinal))
            bind(word.boundary.startSeconds, to: wordInsert, at: 6)
            bind(word.boundary.endSeconds, to: wordInsert, at: 7)
            bind(word.text, to: wordInsert, at: 8)
            bind(word.boundary.state.rawValue, to: wordInsert, at: 9)
            try stepDone(wordInsert)
        }
        return RevisionSummary(
            id: revisionID,
            createdAt: createdAt,
            reason: reason,
            segmentCount: structure.paragraphs.count
        )
    }

    private func loadRevisionStructure(revisionID: String) throws -> TranscriptStructure {
        let paragraphStatement = try prepare(
            "SELECT segment_id, start_seconds, end_seconds, text, language, timing_state FROM revision_segments WHERE revision_id = ? ORDER BY ordinal"
        )
        defer { sqlite3_finalize(paragraphStatement) }
        bind(revisionID, to: paragraphStatement, at: 1)
        var paragraphs: [ProjectParagraph] = []
        while sqlite3_step(paragraphStatement) == SQLITE_ROW {
            paragraphs.append(
                ProjectParagraph(
                    id: columnText(paragraphStatement, at: 0),
                    text: columnText(paragraphStatement, at: 3),
                    language: columnText(paragraphStatement, at: 4),
                    boundary: boundary(paragraphStatement, start: 1, end: 2, state: 5)
                )
            )
        }

        let sentenceStatement = try prepare(
            "SELECT sentence_id, paragraph_id, start_seconds, end_seconds, text, language, timing_state FROM revision_sentences WHERE revision_id = ? ORDER BY ordinal"
        )
        defer { sqlite3_finalize(sentenceStatement) }
        bind(revisionID, to: sentenceStatement, at: 1)
        var sentences: [ProjectSentence] = []
        while sqlite3_step(sentenceStatement) == SQLITE_ROW {
            sentences.append(
                ProjectSentence(
                    id: columnText(sentenceStatement, at: 0),
                    paragraphID: columnText(sentenceStatement, at: 1),
                    text: columnText(sentenceStatement, at: 4),
                    language: columnText(sentenceStatement, at: 5),
                    boundary: boundary(sentenceStatement, start: 2, end: 3, state: 6)
                )
            )
        }

        let wordStatement = try prepare(
            "SELECT word_id, paragraph_id, sentence_id, start_seconds, end_seconds, text, timing_state FROM revision_words WHERE revision_id = ? ORDER BY ordinal"
        )
        defer { sqlite3_finalize(wordStatement) }
        bind(revisionID, to: wordStatement, at: 1)
        var words: [ProjectWord] = []
        while sqlite3_step(wordStatement) == SQLITE_ROW {
            words.append(
                ProjectWord(
                    id: columnText(wordStatement, at: 0),
                    paragraphID: columnOptionalText(wordStatement, at: 1),
                    sentenceID: columnOptionalText(wordStatement, at: 2),
                    text: columnText(wordStatement, at: 5),
                    boundary: boundary(wordStatement, start: 3, end: 4, state: 6)
                )
            )
        }
        return TranscriptStructure(paragraphs: paragraphs, sentences: sentences, words: words)
    }

    private func revisionStructureVersion(documentID: String, revisionID: String) throws -> Int {
        let statement = try prepare("SELECT structure_version FROM revisions WHERE id = ? AND document_id = ?")
        defer { sqlite3_finalize(statement) }
        bind(revisionID, to: statement, at: 1)
        bind(documentID, to: statement, at: 2)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw TranscriptStoreError.database("修订版本不存在或不属于当前文件。")
        }
        return Int(sqlite3_column_int(statement, 0))
    }

    private func loadRevisionSummary(documentID: String, revisionID: String) throws -> RevisionSummary {
        let statement = try prepare("""
            SELECT r.id, r.created_at, r.reason, COUNT(rs.segment_id), r.note
            FROM revisions r LEFT JOIN revision_segments rs ON rs.revision_id = r.id
            WHERE r.id = ? AND r.document_id = ? GROUP BY r.id
            """)
        defer { sqlite3_finalize(statement) }
        bind(revisionID, to: statement, at: 1)
        bind(documentID, to: statement, at: 2)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw TranscriptStoreError.database("修订版本不存在或不属于当前文件。")
        }
        return RevisionSummary(
            id: columnText(statement, at: 0),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
            reason: columnText(statement, at: 2),
            segmentCount: Int(sqlite3_column_int(statement, 3)),
            note: columnText(statement, at: 4)
        )
    }

    private func saveKaraokeProjectWithoutTransaction(
        documentID: String,
        project: KaraokeProject
    ) throws {
        let data = try JSONEncoder().encode(project)
        guard let json = String(data: data, encoding: .utf8) else {
            throw TranscriptStoreError.database("歌词工作副本无法编码。")
        }
        let statement = try prepare(
            """
            INSERT INTO karaoke_states (document_id, project_json, updated_at) VALUES (?, ?, ?)
            ON CONFLICT(document_id) DO UPDATE SET
                project_json = excluded.project_json,
                updated_at = excluded.updated_at
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(documentID, to: statement, at: 1)
        bind(json, to: statement, at: 2)
        sqlite3_bind_double(statement, 3, Date().timeIntervalSince1970)
        try stepDone(statement)
    }

    private func createKaraokeRevisionWithoutTransaction(
        documentID: String,
        project: KaraokeProject,
        reason: String
    ) throws -> KaraokeRevisionSummary {
        let id = UUID().uuidString
        let createdAt = Date()
        let data = try JSONEncoder().encode(project)
        guard let json = String(data: data, encoding: .utf8) else {
            throw TranscriptStoreError.database("歌词修订无法编码。")
        }
        let statement = try prepare(
            "INSERT INTO karaoke_revisions (id, document_id, created_at, reason, line_count, project_json) VALUES (?, ?, ?, ?, ?, ?)"
        )
        defer { sqlite3_finalize(statement) }
        bind(id, to: statement, at: 1)
        bind(documentID, to: statement, at: 2)
        sqlite3_bind_double(statement, 3, createdAt.timeIntervalSince1970)
        bind(reason, to: statement, at: 4)
        sqlite3_bind_int(statement, 5, Int32(project.lines.count))
        bind(json, to: statement, at: 6)
        try stepDone(statement)
        return KaraokeRevisionSummary(
            id: id,
            createdAt: createdAt,
            reason: reason,
            lineCount: project.lines.count
        )
    }

    private func updateBoundary(
        table: String,
        id: String,
        documentID: String,
        boundary: ProjectTextBoundary
    ) throws {
        let statement = try prepare(
            "UPDATE \(table) SET start_seconds = ?, end_seconds = ?, timing_state = ? WHERE id = ? AND document_id = ?"
        )
        defer { sqlite3_finalize(statement) }
        bind(boundary.startSeconds, to: statement, at: 1)
        bind(boundary.endSeconds, to: statement, at: 2)
        bind(boundary.state.rawValue, to: statement, at: 3)
        bind(id, to: statement, at: 4)
        bind(documentID, to: statement, at: 5)
        try stepDone(statement)
        try touchDocument(documentID)
    }

    private func deleteRows(table: String, documentID: String) throws {
        let statement = try prepare("DELETE FROM \(table) WHERE document_id = ?")
        defer { sqlite3_finalize(statement) }
        bind(documentID, to: statement, at: 1)
        try stepDone(statement)
    }

    private func touchDocument(_ documentID: String) throws {
        let update = try prepare("UPDATE documents SET updated_at = ? WHERE id = ?")
        defer { sqlite3_finalize(update) }
        sqlite3_bind_double(update, 1, Date().timeIntervalSince1970)
        bind(documentID, to: update, at: 2)
        try stepDone(update)
    }

    private static func transcriptSegment(_ paragraph: ProjectParagraph) -> TranscriptSegment {
        TranscriptSegment(
            id: paragraph.id,
            startSeconds: paragraph.boundary.startSeconds ?? 0,
            endSeconds: paragraph.boundary.endSeconds ?? 0,
            text: paragraph.text,
            language: paragraph.language,
            timingState: paragraph.boundary.state
        )
    }

    private func boundary(
        _ statement: OpaquePointer,
        start: Int32,
        end: Int32,
        state: Int32
    ) -> ProjectTextBoundary {
        ProjectTextBoundary(
            startSeconds: columnOptionalDouble(statement, at: start),
            endSeconds: columnOptionalDouble(statement, at: end),
            state: TranscriptTimingState(rawValue: columnText(statement, at: state)) ?? .unresolved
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

    private func bind(_ value: String?, to statement: OpaquePointer, at index: Int32) {
        guard let value else {
            sqlite3_bind_null(statement, index)
            return
        }
        bind(value, to: statement, at: index)
    }

    private func bind(_ value: Double?, to statement: OpaquePointer, at index: Int32) {
        guard let value else {
            sqlite3_bind_null(statement, index)
            return
        }
        sqlite3_bind_double(statement, index, value)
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

    private func columnOptionalText(_ statement: OpaquePointer, at index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return columnText(statement, at: index)
    }

    private func columnOptionalDouble(_ statement: OpaquePointer, at index: Int32) -> Double? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(statement, index)
    }
}
