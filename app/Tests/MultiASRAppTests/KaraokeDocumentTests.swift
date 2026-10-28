import Foundation
import XCTest
@testable import MultiASRApp

final class KaraokeDocumentTests: XCTestCase {
    func testProjectV3RoundTripPreservesKaraokeAndV1RemainsReadable() throws {
        let karaoke = KaraokeProject(
            lines: [
                KaraokeLine(
                    id: "line-1",
                    text: "君の声",
                    language: "ja",
                    singerID: "lead",
                    boundary: ProjectTextBoundary(startSeconds: 1, endSeconds: 3, state: .manual)
                )
            ],
            units: [
                KaraokeUnit(
                    id: "unit-1",
                    lineID: "line-1",
                    text: "君",
                    ruby: "きみ",
                    romanization: "kimi",
                    level: .word,
                    boundary: ProjectTextBoundary(startSeconds: 1, endSeconds: 2, state: .aligned)
                )
            ],
            singers: [.defaultSinger],
            style: .default,
            preview: .default
        )
        let document = ProjectDocument(
            id: "project",
            media: ProjectMediaReference(path: "/tmp/song.mp4", displayName: "song.mp4", durationSeconds: 10, fileIdentifier: nil),
            language: "ja",
            selection: ProjectSelection(startSeconds: 0, endSeconds: 10),
            paragraphs: [],
            sentences: [],
            words: nil,
            karaoke: karaoke
        )
        let decoded = try ProjectDocument.decode(from: document.encodedData())
        XCTAssertEqual(decoded.version, 3)
        XCTAssertEqual(decoded.karaoke, karaoke)

        let v1 = """
        {"format":"multi-asr-project","version":1,"id":"old","timeline":"original-file","media":{"path":"/tmp/song.mp4","displayName":"song.mp4","durationSeconds":10},"language":"ja","selection":{"startSeconds":0,"endSeconds":10},"paragraphs":[],"sentences":[]}
        """.data(using: .utf8)!
        let legacy = try ProjectDocument.decode(from: v1)
        XCTAssertNil(legacy.karaoke)
    }

    func testEnhancedLRCImportsLineAndWordTiming() {
        let project = KaraokeImportParser.parseLRC("[00:01.00]<00:01.00>君<00:02.00>の声\n[00:04.00]次の行")
        XCTAssertEqual(project.lines.map(\.text), ["君の声", "次の行"])
        XCTAssertEqual(project.units.count, 2)
        XCTAssertEqual(project.units[0].boundary.startSeconds, 1)
        XCTAssertEqual(project.units[0].boundary.endSeconds, 2)
        XCTAssertEqual(project.lines[0].boundary.endSeconds, 4)
    }

    func testASSImportsKaraokeCentisecondsAsUnits() {
        let ass = "Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,{\\kf50}君{\\kf150}の声"
        let project = KaraokeImportParser.parseASS(ass)
        XCTAssertEqual(project.lines.first?.text, "君の声")
        XCTAssertEqual(project.units.map(\.text), ["君", "の声"])
        XCTAssertEqual(project.units[0].boundary.endSeconds, 1.5)
        XCTAssertEqual(project.units[1].boundary.endSeconds, 3)
    }

    func testPlainLyricsRemainUnresolved() {
        let project = KaraokeImportParser.parseTXT("第一行\n\n第二行")
        XCTAssertEqual(project.lines.count, 2)
        XCTAssertTrue(project.lines.allSatisfy { $0.boundary.state == .unresolved })
        XCTAssertTrue(project.units.isEmpty)
    }

    func testLegacySingerColorsMigrateWithoutLosingOriginalFill() throws {
        let data = """
        {
          "lines": [],
          "units": [],
          "singers": [{
            "id": "lead",
            "name": "主唱",
            "baseColorHex": "#F5F7F8",
            "wipeColorHex": "#35C7C3"
          }],
          "style": {
            "fontName": "Hiragino Sans",
            "fontSize": 42,
            "isBold": true,
            "outlineWidth": 3,
            "shadowDepth": 1,
            "verticalPosition": "bottom",
            "marginVertical": 60
          },
          "preview": {
            "showsRuby": true,
            "showsRomanization": false,
            "showsSafeArea": false
          }
        }
        """.data(using: .utf8)!
        let project = try JSONDecoder().decode(KaraokeProject.self, from: data)
        let singer = try XCTUnwrap(project.singers.first)
        XCTAssertEqual(singer.accentColorHex, "#35C7C3")
        XCTAssertEqual(singer.baseColorHex, "#F5F7F8")
        XCTAssertEqual(singer.wipeColorHex, "#35C7C3")
        XCTAssertTrue(singer.automaticallyDerivesPalette)
    }

    func testDefaultPaletteUsesPaleAccentAndGradientRoundTrips() throws {
        var singer = KaraokeSinger.defaultSinger
        XCTAssertEqual(singer.baseColorHex, "#E2E9E9")
        XCTAssertNotEqual(singer.baseColorHex, "#F5F7F8")
        singer.sungStyle.fill = .gradient("#35C7C3", "#F178AB", angleDegrees: 115)
        let data = try JSONEncoder().encode(singer)
        let decoded = try JSONDecoder().decode(KaraokeSinger.self, from: data)
        XCTAssertEqual(decoded, singer)
        XCTAssertEqual(decoded.sungStyle.fill.kind, .linearGradient)
        XCTAssertEqual(decoded.sungStyle.fill.angleDegrees, 115)
    }
    @MainActor
    func testSingerPaletteRecalculationSupportsUndoAndRedo() throws {
        let undoManager = UndoManager()
        let fileViewModel = try makeIsolatedFileViewModel()
        let viewModel = KaraokeViewModel(
            fileViewModel: fileViewModel,
            undoManager: undoManager,
            outputEventSource: { _ in AsyncThrowingStream { $0.finish() } }
        )
        viewModel.project.singers[0].automaticallyDerivesPalette = false
        viewModel.project.singers[0].unsungStyle.fill = .solid("#102030")

        viewModel.recalculateSingerPalette(id: KaraokeSinger.defaultSinger.id)
        XCTAssertNotEqual(viewModel.project.singers[0].baseColorHex, "#102030")
        undoManager.undo()
        XCTAssertEqual(viewModel.project.singers[0].baseColorHex, "#102030")
        undoManager.redo()
        XCTAssertEqual(viewModel.project.singers[0].baseColorHex, "#E2E9E9")
    }


    @MainActor
    func testGeneratingFromVideoTranscriptPreservesSingerAndPreviewStyles() throws {
        let fileViewModel = try makeIsolatedFileViewModel()
        fileViewModel.segments = [
            TranscriptSegment(
                id: "line-1",
                startSeconds: 1,
                endSeconds: 3,
                text: "新歌词",
                language: "ja",
                timingState: .manual
            )
        ]
        var singer = KaraokeSinger.defaultSinger
        singer.accentColorHex = "#FF5500"
        singer.sungStyle.fill = .gradient("#FF5500", "#35C7C3", angleDegrees: 45)
        var style = KaraokeStyle.default
        style.fontName = "Hiragino Mincho ProN"
        var preview = KaraokePreviewSettings.default
        preview.showsSafeArea = true
        let viewModel = KaraokeViewModel(
            fileViewModel: fileViewModel,
            outputEventSource: { _ in AsyncThrowingStream { $0.finish() } }
        )
        viewModel.project = KaraokeProject(
            lines: [
                KaraokeLine(
                    id: "line-1",
                    text: "旧歌词",
                    language: "ja",
                    singerID: singer.id,
                    boundary: .unresolved
                )
            ],
            units: [],
            singers: [singer],
            style: style,
            preview: preview
        )

        viewModel.generateFromTranscript()

        XCTAssertEqual(viewModel.project.lines.map(\.text), ["新歌词"])
        XCTAssertEqual(viewModel.project.lines.first?.singerID, singer.id)
        XCTAssertEqual(viewModel.project.singers, [singer])
        XCTAssertEqual(viewModel.project.style, style)
        XCTAssertEqual(viewModel.project.preview, preview)
    }

    @MainActor
    private func makeIsolatedFileViewModel() throws -> AppViewModel {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-karaoke-document-\(UUID().uuidString)", directoryHint: .isDirectory)
        let suiteName = "KaraokeDocumentTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let store = try TranscriptStore(databaseURL: root.appending(path: "transcripts.sqlite3"))
        let backend = BackendClient(configuration: BackendConfiguration(
            projectRoot: root,
            pythonURL: root.appending(path: "no-backend-executable"),
            pythonPath: root.path
        ))
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }
        let preferences = AppPreferences(defaults: defaults)
        preferences.waveformDiskCacheEnabled = false
        preferences.waveformDiskCacheRetentionDays = 0
        return AppViewModel(backend: backend, store: store, preferences: preferences, waveformCacheDirectory: root.appending(path: "view-model-waveforms"))
    }
}
