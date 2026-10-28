import AppKit
import Foundation
import XCTest
@testable import MultiASRApp

@MainActor
private final class TerminationReplyGate {
    var continuation: CheckedContinuation<Bool, Never>?
    func wait() async -> Bool { await withCheckedContinuation { continuation = $0 } }
    func finish(_ value: Bool) { continuation?.resume(returning: value); continuation = nil }
}

@MainActor
final class ApplicationTerminationTests: XCTestCase {
    func testRepeatedQuitRequestsShareDrainingAndFailedQuitCanBeRetried() async throws {
        let gate = TerminationReplyGate()
        var calls = 0
        var replies: [Bool] = []
        let coordinator = ApplicationTerminationCoordinator {
            calls += 1
            return await gate.wait()
        }
        XCTAssertEqual(coordinator.requestTermination { replies.append($0) }, .terminateLater)
        try await waitUntil { gate.continuation != nil }
        XCTAssertEqual(coordinator.requestTermination { replies.append($0) }, .terminateLater)
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(coordinator.isPreparing)
        XCTAssertTrue(replies.isEmpty)
        gate.finish(false)
        try await waitUntil { replies.count == 1 }
        XCTAssertEqual(replies, [false])
        XCTAssertFalse(coordinator.isPreparing)
        XCTAssertEqual(coordinator.requestTermination { replies.append($0) }, .terminateLater)
        try await waitUntil { gate.continuation != nil }
        gate.finish(true)
        try await waitUntil { replies.count == 2 }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(replies, [false, true])
    }

    func testFileFlushPersistsImmediateTextBeforeDelayedAutosave() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "multi-asr-termination-\(UUID().uuidString)")
        let store = try TranscriptStore(databaseURL: root.appending(path: "transcripts.sqlite3"))
        let document = try await store.openDocument(url: root.appending(path: "source.wav"), durationSeconds: 2)
        let backend = BackendClient(configuration: BackendConfiguration(projectRoot: root, pythonURL: URL(fileURLWithPath: "/usr/bin/false"), pythonPath: root.path))
        let viewModel = AppViewModel(backend: backend, store: store, preferences: try makeIsolatedAppPreferences(), waveformCacheDirectory: root.appending(path: "view-model-waveforms"))
        viewModel.documentID = document.id
        viewModel.segments = [TranscriptSegment(id: "paragraph", startSeconds: 0, endSeconds: 2, text: "before", language: "English")]
        viewModel.updateSegmentText(id: "paragraph", text: "last keystroke")
        let saved = await viewModel.flushForTermination()
        XCTAssertTrue(saved)
        let structure = try await store.loadStructure(documentID: document.id)
        XCTAssertEqual(structure.paragraphs.first?.text, "last keystroke")
        XCTAssertEqual(viewModel.saveState, "已保存")
    }

    func testFileFlushFailurePreservesEditingAndRefusesTermination() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "multi-asr-termination-failure-\(UUID().uuidString)")
        let store = try TranscriptStore(databaseURL: root.appending(path: "transcripts.sqlite3"))
        let backend = BackendClient(configuration: BackendConfiguration(projectRoot: root, pythonURL: URL(fileURLWithPath: "/usr/bin/false"), pythonPath: root.path))
        let viewModel = AppViewModel(backend: backend, store: store, preferences: try makeIsolatedAppPreferences(), waveformCacheDirectory: root.appending(path: "view-model-waveforms"))
        viewModel.documentID = "missing-document"
        viewModel.segments = [TranscriptSegment(id: "paragraph", startSeconds: 0, endSeconds: 2, text: "keep editing", language: "English")]
        let saved = await viewModel.flushForTermination()
        XCTAssertFalse(saved)
        XCTAssertEqual(viewModel.saveState, "保存失败")
        XCTAssertEqual(viewModel.segments.first?.text, "keep editing")
    }

    func testLateSentenceInvalidationPreservesNewTextWordsAndOtherParagraphs() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "multi-asr-late-invalidation-\(UUID().uuidString)")
        let store = try TranscriptStore(databaseURL: root.appending(path: "transcripts.sqlite3"))
        let document = try await store.openDocument(url: root.appending(path: "source.wav"), durationSeconds: 4)
        let aligned = ProjectTextBoundary(startSeconds: 0, endSeconds: 2, state: .aligned)
        let later = ProjectTextBoundary(startSeconds: 2, endSeconds: 4, state: .manual)
        let old = TranscriptStructure(
            paragraphs: [ProjectParagraph(id: "first", text: "old text", language: "English", boundary: aligned), ProjectParagraph(id: "second", text: "untouched", language: "English", boundary: later)],
            sentences: [ProjectSentence(id: "sentence", paragraphID: "first", text: "old text", language: "English", boundary: aligned), ProjectSentence(id: "other-sentence", paragraphID: "second", text: "untouched", language: "English", boundary: later)],
            words: [ProjectWord(id: "word", paragraphID: "first", sentenceID: "sentence", text: "old", boundary: aligned), ProjectWord(id: "other-word", paragraphID: "second", sentenceID: "other-sentence", text: "untouched", boundary: later)]
        )
        try await store.replaceStructure(documentID: document.id, structure: old)
        var current = old
        current.paragraphs[0].text = "new text already flushed"
        current.sentences[0].text = "new text already flushed"
        current.words[0].text = "new"
        current.words[0].boundary.state = .stale
        try await store.replaceStructure(documentID: document.id, structure: current)
        _ = try await store.markSentenceTimingsStale(documentID: document.id, paragraphID: "first")
        let after = try await store.loadStructure(documentID: document.id)
        XCTAssertEqual(after.paragraphs, current.paragraphs)
        XCTAssertEqual(after.words, current.words)
        XCTAssertEqual(after.sentences[1], current.sentences[1])
        XCTAssertEqual(after.sentences[0].text, "new text already flushed")
        XCTAssertEqual(after.sentences[0].boundary.state, .stale)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !condition() {
            guard Date() < deadline else { throw WaitError.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private enum WaitError: Error { case timeout }
}
