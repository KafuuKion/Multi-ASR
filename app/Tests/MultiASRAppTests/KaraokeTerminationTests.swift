import Foundation
import XCTest
@testable import MultiASRApp

@MainActor
private final class KaraokeOutputGate {
    enum Result: CaseIterable, Equatable {
        case success, canceled, protocolFailure, thrownFailure, successThenFailure, successThenCancellation
    }

    var continuation: AsyncThrowingStream<BackendMessage, Error>.Continuation?
    var input: KaraokeProject?
    private var arguments: [String] = []

    func events(_ arguments: [String]) -> AsyncThrowingStream<BackendMessage, Error> {
        self.arguments = arguments
        return AsyncThrowingStream { continuation in
            self.continuation = continuation
            do {
                self.input = try JSONDecoder().decode(KaraokeProject.self, from: Data(contentsOf: URL(fileURLWithPath: arguments[1])))
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    func finish(_ result: Result) throws {
        let succeeds = result == .success || result == .successThenFailure || result == .successThenCancellation
        if succeeds {
            try publishJSON()
            let event = arguments.first == "karaoke.render" ? "karaoke.render.result" : "karaoke.export.result"
            continuation?.yield(BackendMessage(values: ["event": .string(event)]))
        }
        switch result {
        case .success:
            break
        case .canceled, .successThenCancellation:
            continuation?.yield(BackendMessage(values: ["event": .string("karaoke.canceled")]))
        case .protocolFailure, .successThenFailure:
            continuation?.yield(BackendMessage(values: ["event": .string("karaoke.error"), "error": .object(["message": .string("fixture failure")])]))
        case .thrownFailure:
            continuation?.finish(throwing: FixtureError.outputFailed)
            return
        }
        continuation?.finish()
    }

    func publishJSON() throws {
        if arguments.contains("json"), let input,
           let outputIndex = arguments.firstIndex(of: "--output") {
            try JSONEncoder().encode(input).write(to: URL(fileURLWithPath: arguments[outputIndex + 1]), options: .atomic)
        }
    }

    private enum FixtureError: Error { case outputFailed }
}

@MainActor
private struct KaraokeTerminationFixture {
    let root: URL
    let store: TranscriptStore
    let file: AppViewModel
    let gate: KaraokeOutputGate
    let lyrics: KaraokeViewModel

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "multi-asr-karaoke-termination-\(UUID().uuidString)")
        store = try TranscriptStore(databaseURL: root.appending(path: "transcripts.sqlite3"))
        // The file VM's automatic catalog refresh cannot launch an executable in this fixture.
        let unavailable = BackendClient(configuration: BackendConfiguration(projectRoot: root, pythonURL: root.appending(path: "no-backend"), pythonPath: root.path))
        let defaults = UserDefaults(suiteName: "multi-asr-karaoke-termination-\(UUID().uuidString)")!
        let preferences = AppPreferences(defaults: defaults)
        preferences.waveformDiskCacheEnabled = false
        preferences.waveformDiskCacheRetentionDays = 0
        file = AppViewModel(backend: unavailable, store: store, preferences: preferences, waveformCacheDirectory: root.appending(path: "waveforms"))
        let outputGate = KaraokeOutputGate()
        gate = outputGate
        lyrics = KaraokeViewModel(fileViewModel: file, outputEventSource: { outputGate.events($0) })
        lyrics.project = KaraokeProject(
            lines: [KaraokeLine(id: "line", text: "Keep these lyrics", language: "en", singerID: "lead", boundary: ProjectTextBoundary(startSeconds: 0, endSeconds: 2, state: .manual))],
            units: [KaraokeUnit(id: "unit", lineID: "line", text: "Keep", ruby: "ruby", romanization: "keep", level: .word, boundary: ProjectTextBoundary(startSeconds: 0, endSeconds: 1, state: .manual))],
            singers: [.defaultSinger], style: .default, preview: .default
        )
    }
}

@MainActor
final class KaraokeTerminationTests: XCTestCase {
    func testCancelBeforeOutputTaskStartsDoesNotLaunchOrEstablishSavedJSON() async throws {
        for command in ["export", "render"] {
            let fixture = try KaraokeTerminationFixture()
            let output = fixture.root.appending(path: "canceled-output.json")
            if command == "render" {
                fixture.file.importedURL = fixture.root.appending(path: "reference-only.mov")
                fixture.lyrics.renderVideo(to: output, overwrite: false)
            } else {
                fixture.lyrics.export(to: output, format: "json", overwrite: false)
            }
            // Do not yield between enqueueing the output and canceling it.
            fixture.lyrics.cancelOutput()
            try await waitUntil { !fixture.lyrics.isOutputting }
            XCTAssertNil(fixture.gate.continuation, command)
            XCTAssertEqual(fixture.lyrics.outputState, "已取消", command)
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path), command)
            let mayExit = await fixture.lyrics.flushForTermination()
            XCTAssertFalse(mayExit, command)
        }
    }

    func testCanceledOutputEndingWithoutEventsDoesNotReportAMissingResult() async throws {
        let fixture = try KaraokeTerminationFixture()
        fixture.lyrics.export(to: fixture.root.appending(path: "canceled.json"), format: "json", overwrite: false)
        try await waitUntil { fixture.gate.continuation != nil }
        fixture.file.errorMessage = nil
        fixture.lyrics.cancelOutput()
        fixture.gate.continuation?.finish()
        try await waitUntil { !fixture.lyrics.isOutputting }
        XCTAssertEqual(fixture.lyrics.outputState, "已取消")
        XCTAssertNotEqual(fixture.file.errorMessage, "歌词输出未返回完成结果。")
        let mayExit = await fixture.lyrics.flushForTermination()
        XCTAssertFalse(mayExit)
    }

    func testLateSuccessAfterCancelDoesNotEstablishSavedJSONAndNextExportCanRun() async throws {
        let fixture = try KaraokeTerminationFixture()
        fixture.lyrics.export(to: fixture.root.appending(path: "canceled.json"), format: "json", overwrite: false)
        try await waitUntil { fixture.gate.continuation != nil }
        fixture.lyrics.cancelOutput()
        try fixture.gate.finish(.success)
        try await waitUntil { !fixture.lyrics.isOutputting }
        XCTAssertEqual(fixture.lyrics.outputState, "已取消")
        let canceledMayExit = await fixture.lyrics.flushForTermination()
        XCTAssertFalse(canceledMayExit)
        fixture.gate.continuation = nil
        fixture.lyrics.export(to: fixture.root.appending(path: "saved.json"), format: "json", overwrite: false)
        try await waitUntil { fixture.gate.continuation != nil }
        try fixture.gate.finish(.success)
        try await waitUntil { !fixture.lyrics.isOutputting }
        let savedMayExit = await fixture.lyrics.flushForTermination()
        XCTAssertTrue(savedMayExit)
    }

    func testSuccessfulCompleteJSONAllowsUnattachedLyricsToExit() async throws {
        let fixture = try KaraokeTerminationFixture()
        let beforeExport = await fixture.lyrics.flushForTermination()
        XCTAssertFalse(beforeExport)
        let snapshot = fixture.lyrics.project
        let output = fixture.root.appending(path: "lyrics.json")
        fixture.lyrics.export(to: output, format: "json", overwrite: false)
        try await waitUntil { fixture.gate.continuation != nil }
        let whileExporting = await fixture.lyrics.flushForTermination()
        XCTAssertFalse(whileExporting)
        XCTAssertEqual(fixture.gate.input, snapshot)
        try fixture.gate.finish(.success)
        try await waitUntil { !fixture.lyrics.isOutputting }
        XCTAssertEqual(try JSONDecoder().decode(KaraokeProject.self, from: Data(contentsOf: output)), snapshot)
        let saved = await fixture.lyrics.flushForTermination()
        XCTAssertTrue(saved)
        fixture.lyrics.selectedLineID = "another-selection"
        fixture.lyrics.selectedUnitID = nil
        let afterSelectionChange = await fixture.lyrics.flushForTermination()
        XCTAssertTrue(afterSelectionChange, "Selection and output labels are not persistent project contents")
    }

    func testCanceledReplacementCannotReuseTheOverwrittenJSONSaveProof() async throws {
        try await checkPublishedReplacementCancellation(usesSameDestination: true)
    }

    func testCanceledDifferentDestinationPreservesTheEarlierCompleteJSONSave() async throws {
        try await checkPublishedReplacementCancellation(usesSameDestination: false)
    }

    private func checkPublishedReplacementCancellation(usesSameDestination: Bool) async throws {
        let fixture = try KaraokeTerminationFixture()
        let original = fixture.lyrics.project
        let savedURL = fixture.root.appending(path: "saved.json")
        fixture.lyrics.export(to: savedURL, format: "json", overwrite: false)
        try await waitUntil { fixture.gate.continuation != nil }
        try fixture.gate.finish(.success)
        try await waitUntil { !fixture.lyrics.isOutputting }
        let initiallySaved = await fixture.lyrics.flushForTermination()
        XCTAssertTrue(initiallySaved)

        fixture.lyrics.project.lines[0].text = "Replacement published before its result is delivered"
        let replacement = fixture.lyrics.project
        let replacementURL = usesSameDestination ? savedURL : fixture.root.appending(path: "different.json")
        fixture.gate.continuation = nil
        fixture.lyrics.export(to: replacementURL, format: "json", overwrite: usesSameDestination)
        try await waitUntil { fixture.gate.continuation != nil }
        try fixture.gate.publishJSON()
        XCTAssertEqual(try JSONDecoder().decode(KaraokeProject.self, from: Data(contentsOf: replacementURL)), replacement)
        fixture.lyrics.cancelOutput()
        try fixture.gate.finish(.success)
        try await waitUntil { !fixture.lyrics.isOutputting }
        fixture.lyrics.project = original
        let restoredMayExit = await fixture.lyrics.flushForTermination()
        XCTAssertEqual(restoredMayExit, !usesSameDestination)
        XCTAssertEqual(try JSONDecoder().decode(KaraokeProject.self, from: Data(contentsOf: savedURL)), usesSameDestination ? replacement : original)
    }

    func testEditsDuringExportAreComparedWithTheSubmittedSnapshot() async throws {
        let fixture = try KaraokeTerminationFixture()
        let original = fixture.lyrics.project
        fixture.lyrics.export(to: fixture.root.appending(path: "lyrics.json"), format: "json", overwrite: false)
        try await waitUntil { fixture.gate.continuation != nil }
        fixture.lyrics.project.lines[0].text = "Edited while the original JSON is being written"
        try fixture.gate.finish(.success)
        try await waitUntil { !fixture.lyrics.isOutputting }
        XCTAssertEqual(fixture.gate.input, original)
        let edited = await fixture.lyrics.flushForTermination()
        XCTAssertFalse(edited)
        fixture.lyrics.project = original
        let restored = await fixture.lyrics.flushForTermination()
        XCTAssertTrue(restored, "Only the exported snapshot should have been marked saved")
    }

    func testEveryPersistentProjectPartRemainsProtectedAfterAnEdit() async throws {
        let fixture = try KaraokeTerminationFixture()
        fixture.lyrics.export(to: fixture.root.appending(path: "lyrics.json"), format: "json", overwrite: false)
        try await waitUntil { fixture.gate.continuation != nil }
        try fixture.gate.finish(.success)
        try await waitUntil { !fixture.lyrics.isOutputting }
        let saved = fixture.lyrics.project
        let changes: [(inout KaraokeProject) -> Void] = [
            { $0.lines[0].text = "new text" },
            { $0.units[0].ruby = "new ruby" },
            { $0.singers[0].sungStyle.fill = .gradient("#112233", "#445566", angleDegrees: 37) },
            { $0.style.fontSize += 1 },
            { $0.preview.showsRomanization.toggle() },
        ]
        for change in changes {
            fixture.lyrics.project = saved
            change(&fixture.lyrics.project)
            let mayExit = await fixture.lyrics.flushForTermination()
            XCTAssertFalse(mayExit)
        }
    }

    func testLossySubtitleAndVideoOutputsDoNotReplaceACompleteJSONSave() async throws {
        for format in ["ass", "lrc", "video"] {
            let fixture = try KaraokeTerminationFixture()
            let output = fixture.root.appending(path: "output.\(format)")
            if format == "video" {
                fixture.file.importedURL = fixture.root.appending(path: "reference-only.mov")
                fixture.lyrics.renderVideo(to: output, overwrite: false)
            } else {
                fixture.lyrics.export(to: output, format: format, overwrite: false)
            }
            try await waitUntil { fixture.gate.continuation != nil }
            try fixture.gate.finish(.success)
            try await waitUntil { !fixture.lyrics.isOutputting }
            let mayExit = await fixture.lyrics.flushForTermination()
            XCTAssertFalse(mayExit, format)
        }
    }

    func testFailedOrCanceledJSONDoesNotAllowUnattachedLyricsToExit() async throws {
        for result in KaraokeOutputGate.Result.allCases where result != .success {
            let fixture = try KaraokeTerminationFixture()
            let original = fixture.lyrics.project
            fixture.lyrics.export(to: fixture.root.appending(path: "lyrics.json"), format: "json", overwrite: false)
            try await waitUntil { fixture.gate.continuation != nil }
            try fixture.gate.finish(result)
            try await waitUntil { !fixture.lyrics.isOutputting }
            let mayExit = await fixture.lyrics.flushForTermination()
            XCTAssertFalse(mayExit, "\(result)")
            XCTAssertEqual(fixture.lyrics.project, original)
        }
    }

    func testAssociatedLyricsStillFlushCurrentContentsToSQLite() async throws {
        let fixture = try KaraokeTerminationFixture()
        let document = try await fixture.store.openDocument(url: fixture.root.appending(path: "reference-only.wav"), durationSeconds: 2)
        fixture.file.documentID = document.id
        fixture.lyrics.export(to: fixture.root.appending(path: "lyrics.json"), format: "json", overwrite: false)
        try await waitUntil { fixture.gate.continuation != nil }
        try fixture.gate.finish(.success)
        try await waitUntil { !fixture.lyrics.isOutputting }
        fixture.lyrics.project.lines[0].text = "Current text after the export"
        let mayExit = await fixture.lyrics.flushForTermination()
        XCTAssertTrue(mayExit)
        let stored = try await fixture.store.loadKaraokeProject(documentID: document.id)
        XCTAssertEqual(stored, fixture.lyrics.project)
    }

    func testJSONSaveCannotBypassAnAssociatedSQLiteFailure() async throws {
        let fixture = try KaraokeTerminationFixture()
        fixture.file.documentID = "missing-document"
        fixture.lyrics.export(to: fixture.root.appending(path: "lyrics.json"), format: "json", overwrite: false)
        try await waitUntil { fixture.gate.continuation != nil }
        try fixture.gate.finish(.success)
        try await waitUntil { !fixture.lyrics.isOutputting }
        let mayExit = await fixture.lyrics.flushForTermination()
        XCTAssertFalse(mayExit)
        XCTAssertEqual(fixture.lyrics.saveState, "保存失败")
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
