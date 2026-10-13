import Foundation
import XCTest
@testable import MultiASRApp

final class RevisionRestoreTests: XCTestCase {
    @MainActor
    func testWorkbenchRestoreRetainsFullTimingStructureAndNewerHistory() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-revision-restore-tests", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let store = try TranscriptStore(databaseURL: root.appending(path: "transcripts.sqlite3"))
        let viewModel = AppViewModel(backend: emptyBackend(root: root), store: store)
        let source = root.appending(path: "source.wav")
        let sentence = ProjectSentence(
            id: "paragraph:0", paragraphID: "paragraph", text: "Hello world.", language: "en",
            boundary: ProjectTextBoundary(startSeconds: 1, endSeconds: 4, state: .manual)
        )
        let original = ProjectDocument(
            id: "project",
            media: ProjectMediaReference(path: source.path, displayName: source.lastPathComponent, durationSeconds: 8, fileIdentifier: nil),
            language: "en", selection: ProjectSelection(startSeconds: 0, endSeconds: 8),
            paragraphs: [ProjectParagraph(id: "paragraph", text: "Hello world.", language: "en", boundary: ProjectTextBoundary(startSeconds: 0, endSeconds: 6, state: .aligned))],
            sentences: [sentence],
            words: [
                ProjectWord(id: "aligned", paragraphID: "paragraph", sentenceID: sentence.id, text: "Hello", boundary: ProjectTextBoundary(startSeconds: 1, endSeconds: 2, state: .aligned)),
                ProjectWord(id: "manual", paragraphID: "paragraph", sentenceID: sentence.id, text: "world", boundary: ProjectTextBoundary(startSeconds: 2, endSeconds: 3, state: .manual)),
                ProjectWord(id: "stale", paragraphID: "paragraph", sentenceID: sentence.id, text: ".", boundary: ProjectTextBoundary(startSeconds: 3, endSeconds: 4, state: .stale)),
                ProjectWord(id: "unresolved", paragraphID: "paragraph", sentenceID: sentence.id, text: "draft", boundary: .unresolved),
            ]
        )
        try await viewModel.importProjectDocument(original, mediaURL: source)
        let documentID = try XCTUnwrap(viewModel.documentID)
        let expectedStructure = try await store.loadStructure(documentID: documentID)
        let oldRevision = try await store.createStructureRevision(documentID: documentID, reason: "原始时间")
        var replacement = original
        replacement.paragraphs[0].text = "Replacement"
        replacement.sentences = []
        replacement.words = []
        try await viewModel.importProjectDocument(replacement, mediaURL: source)
        let newerRevision = try await store.createStructureRevision(documentID: documentID, reason: "后续修改")

        let task = try XCTUnwrap(viewModel.restoreRevision(oldRevision))
        await task.value

        let restoredStructure = try await store.loadStructure(documentID: documentID)
        let history = try await store.loadRevisions(documentID: documentID)
        XCTAssertEqual(restoredStructure, expectedStructure)
        XCTAssertEqual(viewModel.segments.map(\.text), ["Hello world."])
        XCTAssertEqual(viewModel.sentenceBoundaries[sentence.id], sentence.boundary)
        XCTAssertEqual(viewModel.words.map(\.id), ["aligned", "manual", "stale"])
        XCTAssertEqual(viewModel.words.map(\.timingState), [.aligned, .manual, .stale])
        XCTAssertEqual(viewModel.alignmentState, "部分段落需重新对齐")
        XCTAssertEqual(viewModel.saveState, "已保存")
        XCTAssertEqual(viewModel.revisions.first?.reason, "恢复版本")
        XCTAssertTrue(history.contains(where: { $0.id == oldRevision.id }))
        XCTAssertTrue(history.contains(where: { $0.id == newerRevision.id }))
        XCTAssertEqual(history.count, 3)
    }

    @MainActor
    func testRestoringTextOnlyRevisionClearsLaterWordTimings() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-text-revision-restore-tests", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let store = try TranscriptStore(databaseURL: root.appending(path: "transcripts.sqlite3"))
        let viewModel = AppViewModel(backend: emptyBackend(root: root), store: store)
        let source = root.appending(path: "source.wav")
        let original = ProjectDocument(
            id: "project",
            media: ProjectMediaReference(path: source.path, displayName: source.lastPathComponent, durationSeconds: 8, fileIdentifier: nil),
            language: "en", selection: ProjectSelection(startSeconds: 0, endSeconds: 8),
            paragraphs: [ProjectParagraph(id: "paragraph", text: "Hello", language: "en", boundary: ProjectTextBoundary(startSeconds: 0, endSeconds: 6, state: .aligned))],
            sentences: [], words: nil
        )
        try await viewModel.importProjectDocument(original, mediaURL: source)
        let documentID = try XCTUnwrap(viewModel.documentID)
        let revision = try await store.createStructureRevision(documentID: documentID, reason: "仅正文")
        let words = [WordTiming(id: "later", startSeconds: 1, endSeconds: 2, text: "Hello")]
        viewModel.words = words
        try await store.replaceWords(documentID: documentID, words: words)

        let task = try XCTUnwrap(viewModel.restoreRevision(revision))
        await task.value

        let restored = try await store.loadStructure(documentID: documentID)
        XCTAssertTrue(viewModel.words.isEmpty)
        XCTAssertTrue(restored.words.isEmpty)
        XCTAssertEqual(viewModel.alignmentState, "需重新对齐")
        XCTAssertEqual(viewModel.saveState, "已保存")
    }

    private func emptyBackend(root: URL) -> BackendClient {
        BackendClient(configuration: BackendConfiguration(projectRoot: root, pythonURL: URL(fileURLWithPath: "/usr/bin/true"), pythonPath: ""))
    }
}
