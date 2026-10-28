import Foundation
import XCTest
@testable import MultiASRApp

@MainActor
private final class KaraokeStoredReadGate {
    private(set) var pending: [String: CheckedContinuation<Void, Never>] = [:]

    func load(store: TranscriptStore, documentID: String) async throws -> KaraokeProject? {
        let snapshot = try await store.loadKaraokeProject(documentID: documentID)
        await withCheckedContinuation { pending[documentID] = $0 }
        return snapshot
    }

    func release(_ documentID: String) {
        pending.removeValue(forKey: documentID)?.resume()
    }

    func releaseAll() {
        let continuations = Array(pending.values)
        pending = [:]
        for continuation in continuations { continuation.resume() }
    }
}

@MainActor
private final class KaraokeRevisionReadGate {
    var heldIDs: Set<String> = []
    private(set) var pending: [String: CheckedContinuation<Void, Never>] = [:]

    func load(store: TranscriptStore, documentID: String) async throws -> [KaraokeRevisionSummary] {
        let snapshot = try await store.loadKaraokeRevisions(documentID: documentID)
        if heldIDs.contains(documentID) {
            await withCheckedContinuation { pending[documentID] = $0 }
        }
        return snapshot
    }

    func release(_ documentID: String) {
        pending.removeValue(forKey: documentID)?.resume()
    }

    func releaseAll() {
        let continuations = Array(pending.values)
        pending = [:]
        for continuation in continuations { continuation.resume() }
    }
}

@MainActor
private struct KaraokeMediaFixture {
    let root: URL
    let store: TranscriptStore
    let file: AppViewModel
    let lyrics: KaraokeViewModel

    init(readGate: KaraokeStoredReadGate? = nil, revisionsGate: KaraokeRevisionReadGate? = nil) throws {
        root = FileManager.default.temporaryDirectory.appending(path: "multi-asr-karaoke-media-\(UUID().uuidString)")
        store = try TranscriptStore(databaseURL: root.appending(path: "transcripts.sqlite3"))
        let unavailable = BackendClient(configuration: BackendConfiguration(
            projectRoot: root, pythonURL: root.appending(path: "no-backend"), pythonPath: root.path
        ))
        let defaults = UserDefaults(suiteName: "multi-asr-karaoke-media-\(UUID().uuidString)")!
        let preferences = AppPreferences(defaults: defaults)
        preferences.waveformDiskCacheEnabled = false
        preferences.waveformDiskCacheRetentionDays = 0
        file = AppViewModel(backend: unavailable, store: store, preferences: preferences, waveformCacheDirectory: root.appending(path: "waveforms"))
        let loader: KaraokeViewModel.StoredProjectLoader?
        if let readGate {
            let fixtureStore = store
            loader = { try await readGate.load(store: fixtureStore, documentID: $0) }
        } else {
            loader = nil
        }
        let revisionsLoader: KaraokeViewModel.StoredRevisionsLoader?
        if let revisionsGate {
            let fixtureStore = store
            revisionsLoader = { try await revisionsGate.load(store: fixtureStore, documentID: $0) }
        } else {
            revisionsLoader = nil
        }
        lyrics = KaraokeViewModel(
            fileViewModel: file,
            outputEventSource: { _ in AsyncThrowingStream { $0.finish() } },
            storedProjectLoader: loader,
            storedRevisionsLoader: revisionsLoader
        )
    }

    func document(_ name: String, project: KaraokeProject? = nil) async throws -> StoredDocument {
        let document = try await store.openDocument(url: root.appending(path: "\(name).wav"), durationSeconds: 2)
        if let project { try await store.saveKaraokeProject(documentID: document.id, project: project) }
        return document
    }

    func project(_ text: String) -> KaraokeProject {
        var project = KaraokeProject.empty
        project.lines = [KaraokeLine(
            id: "line", text: text, language: "en", singerID: KaraokeSinger.defaultSinger.id,
            boundary: ProjectTextBoundary(startSeconds: 0, endSeconds: 2, state: .manual)
        )]
        return project
    }
}

@MainActor
final class KaraokeMediaLifecycleTests: XCTestCase {
    func testWorkspaceReentryAndImmediateQuitPreserveDebouncedEdits() async throws {
        let fixture = try KaraokeMediaFixture()
        let document = try await fixture.document("a", project: fixture.project("Saved text"))
        fixture.file.documentID = document.id
        await fixture.lyrics.synchronizeWithCurrentMedia()
        fixture.lyrics.updateLineText(id: "line", text: "Latest edit before returning to this workspace")
        await fixture.lyrics.synchronizeWithCurrentMedia()
        XCTAssertEqual(fixture.lyrics.project.lines.first?.text, "Latest edit before returning to this workspace")
        let mayExit = await fixture.lyrics.flushForTermination()
        XCTAssertTrue(mayExit)
        let stored = try await fixture.store.loadKaraokeProject(documentID: document.id)
        XCTAssertEqual(stored, fixture.lyrics.project)
    }

    func testLatePreviousMediaReadCannotPopulateNewEmptyMedia() async throws {
        let gate = KaraokeStoredReadGate()
        defer { gate.releaseAll() }
        let fixture = try KaraokeMediaFixture(readGate: gate)
        let first = try await fixture.document("a", project: fixture.project("A lyrics"))
        let second = try await fixture.document("b")
        fixture.file.documentID = first.id
        let firstRead = Task { await fixture.lyrics.synchronizeWithCurrentMedia() }
        try await waitUntil { gate.pending[first.id] != nil }
        fixture.lyrics.resetForNewMedia()
        fixture.file.documentID = second.id
        let secondRead = Task { await fixture.lyrics.synchronizeWithCurrentMedia() }
        try await waitUntil { gate.pending[second.id] != nil }
        gate.release(second.id)
        await secondRead.value
        gate.release(first.id)
        await firstRead.value
        XCTAssertEqual(fixture.lyrics.project, .empty)
        XCTAssertNil(fixture.lyrics.selectedLineID)
        XCTAssertTrue(fixture.lyrics.revisions.isEmpty)
    }

    func testCanceledSameMediaReadDoesNotReplaceCurrentProject() async throws {
        let gate = KaraokeStoredReadGate()
        defer { gate.releaseAll() }
        let fixture = try KaraokeMediaFixture(readGate: gate)
        let document = try await fixture.document("a", project: fixture.project("Stored snapshot"))
        fixture.file.documentID = document.id
        let current = fixture.project("Current in-memory snapshot")
        fixture.lyrics.project = current
        let read = Task { await fixture.lyrics.synchronizeWithCurrentMedia() }
        try await waitUntil { gate.pending[document.id] != nil }
        read.cancel()
        gate.release(document.id)
        await read.value
        XCTAssertEqual(fixture.lyrics.project, current)
    }

    func testReadStartedBeforeAnEditCannotReplaceTheNewEdit() async throws {
        let gate = KaraokeStoredReadGate()
        defer { gate.releaseAll() }
        let fixture = try KaraokeMediaFixture(readGate: gate)
        let document = try await fixture.document("a", project: fixture.project("Saved text"))
        fixture.file.documentID = document.id
        fixture.lyrics.project = fixture.project("Saved text")
        let read = Task { await fixture.lyrics.synchronizeWithCurrentMedia() }
        try await waitUntil { gate.pending[document.id] != nil }
        fixture.lyrics.updateLineText(id: "line", text: "Edit made while SQLite read was pending")
        gate.release(document.id)
        await read.value
        XCTAssertEqual(fixture.lyrics.project.lines.first?.text, "Edit made while SQLite read was pending")
        let mayExit = await fixture.lyrics.flushForTermination()
        XCTAssertTrue(mayExit)
        let stored = try await fixture.store.loadKaraokeProject(documentID: document.id)
        XCTAssertEqual(stored, fixture.lyrics.project)
    }

    func testCanceledImmediatePersistenceCannotWriteIntoTheNextMedia() async throws {
        let fixture = try KaraokeMediaFixture()
        let first = try await fixture.document("a", project: fixture.project("Existing A"))
        let second = try await fixture.document("b")
        fixture.file.documentID = first.id
        await fixture.lyrics.synchronizeWithCurrentMedia()
        let input = fixture.root.appending(path: "imported.txt")
        try Data("Canceled import from A".utf8).write(to: input)
        // No suspension before the reset: both immediate save/revision tasks are canceled before they can run.
        fixture.lyrics.importLyrics(from: input)
        fixture.lyrics.resetForNewMedia()
        fixture.file.documentID = second.id
        try await Task.sleep(for: .milliseconds(100))
        let stored = try await fixture.store.loadKaraokeProject(documentID: second.id)
        let revisions = try await fixture.store.loadKaraokeRevisions(documentID: second.id)
        XCTAssertNil(stored)
        XCTAssertTrue(revisions.isEmpty)
        XCTAssertEqual(fixture.lyrics.project, .empty)
    }

    func testRestoreCannotBeOverwrittenByAnEarlierDebouncedSave() async throws {
        let fixture = try KaraokeMediaFixture()
        let original = fixture.project("Restore this saved snapshot")
        let document = try await fixture.document("a", project: original)
        let revision = try await fixture.store.createKaraokeRevision(documentID: document.id, project: original, reason: "Original")
        fixture.file.documentID = document.id
        await fixture.lyrics.synchronizeWithCurrentMedia()
        fixture.lyrics.updateLineText(id: "line", text: "Do not write this after restoring")
        fixture.lyrics.restore(revision)
        try await waitUntil { fixture.lyrics.saveState == "已恢复歌词版本" }
        try await Task.sleep(for: .milliseconds(350))
        let stored = try await fixture.store.loadKaraokeProject(documentID: document.id)
        XCTAssertEqual(fixture.lyrics.project, original)
        XCTAssertEqual(stored, original)
    }

    func testImmediateQuitAfterRestorePersistsTheRequestedRevisionInsteadOfOldContents() async throws {
        try await checkImmediateQuitAfterRestore(previousProjectWasEmpty: false)
    }

    func testImmediateQuitAfterRestoreWaitsEvenWhenThePreviousProjectWasEmpty() async throws {
        try await checkImmediateQuitAfterRestore(previousProjectWasEmpty: true)
    }

    private func checkImmediateQuitAfterRestore(previousProjectWasEmpty: Bool) async throws {
        let fixture = try KaraokeMediaFixture()
        let previous = previousProjectWasEmpty ? nil : fixture.project("Old contents that must not replace the restored revision")
        let document = try await fixture.document("a", project: previous)
        let requested = fixture.project("Requested historical lyrics")
        let revision = try await fixture.store.createKaraokeRevision(documentID: document.id, project: requested, reason: "Restore target")
        fixture.file.documentID = document.id
        await fixture.lyrics.synchronizeWithCurrentMedia()
        XCTAssertEqual(fixture.lyrics.project, previous ?? .empty)
        if previousProjectWasEmpty { XCTAssertEqual(fixture.lyrics.saveState, "尚无歌词") }

        // Do not yield between requesting the restore and requesting application exit.
        fixture.lyrics.restore(revision)
        let mayExit = await fixture.lyrics.flushForTermination()

        XCTAssertTrue(mayExit)
        XCTAssertEqual(fixture.lyrics.project, requested)
        let stored = try await fixture.store.loadKaraokeProject(documentID: document.id)
        XCTAssertEqual(stored, requested)
        XCTAssertTrue(fixture.lyrics.revisions.contains { $0.reason == "恢复歌词版本" })
    }

    func testFailedSaveKeepsLocalProjectWhenWorkspaceSynchronizesAgain() async throws {
        let fixture = try KaraokeMediaFixture()
        fixture.file.documentID = "missing-document"
        let unsaved = fixture.project("Keep failed local edits")
        await fixture.lyrics.load(project: unsaved)
        XCTAssertEqual(fixture.lyrics.saveState, "保存失败")
        await fixture.lyrics.synchronizeWithCurrentMedia()
        XCTAssertEqual(fixture.lyrics.project, unsaved)
        XCTAssertEqual(fixture.lyrics.saveState, "保存失败")
    }

    func testLateRevisionReadCannotReplaceTheNextMediasRevisionList() async throws {
        let gate = KaraokeRevisionReadGate()
        defer { gate.releaseAll() }
        let fixture = try KaraokeMediaFixture(revisionsGate: gate)
        let firstProject = fixture.project("A lyrics")
        let secondProject = fixture.project("B lyrics")
        let first = try await fixture.document("a", project: firstProject)
        let second = try await fixture.document("b", project: secondProject)
        _ = try await fixture.store.createKaraokeRevision(documentID: first.id, project: firstProject, reason: "A revision")
        let secondRevision = try await fixture.store.createKaraokeRevision(documentID: second.id, project: secondProject, reason: "B revision")
        gate.heldIDs = [first.id]
        fixture.file.documentID = first.id
        let oldRead = Task { await fixture.lyrics.synchronizeWithCurrentMedia() }
        try await waitUntil { gate.pending[first.id] != nil }
        fixture.lyrics.resetForNewMedia()
        fixture.file.documentID = second.id
        await fixture.lyrics.synchronizeWithCurrentMedia()
        XCTAssertEqual(fixture.lyrics.revisions.map(\.id), [secondRevision.id])
        gate.release(first.id)
        await oldRead.value
        XCTAssertEqual(fixture.lyrics.revisions.map(\.id), [secondRevision.id])
        XCTAssertEqual(fixture.lyrics.project, secondProject)
    }

    func testRevisionReadStartedBeforeAnEditCannotPublishItsStaleSnapshot() async throws {
        let gate = KaraokeRevisionReadGate()
        defer { gate.releaseAll() }
        let fixture = try KaraokeMediaFixture(revisionsGate: gate)
        let original = fixture.project("Saved text")
        let document = try await fixture.document("a", project: original)
        _ = try await fixture.store.createKaraokeRevision(documentID: document.id, project: original, reason: "Before edit")
        gate.heldIDs = [document.id]
        fixture.file.documentID = document.id
        let read = Task { await fixture.lyrics.synchronizeWithCurrentMedia() }
        try await waitUntil { gate.pending[document.id] != nil }
        fixture.lyrics.updateLineText(id: "line", text: "Edit made while the revision list was pending")
        gate.release(document.id)
        await read.value
        XCTAssertTrue(fixture.lyrics.revisions.isEmpty)
        XCTAssertEqual(fixture.lyrics.project.lines.first?.text, "Edit made while the revision list was pending")
        let mayExit = await fixture.lyrics.flushForTermination()
        XCTAssertTrue(mayExit)
        let stored = try await fixture.store.loadKaraokeProject(documentID: document.id)
        XCTAssertEqual(stored, fixture.lyrics.project)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw WaitError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private enum WaitError: Error { case timedOut }
}
