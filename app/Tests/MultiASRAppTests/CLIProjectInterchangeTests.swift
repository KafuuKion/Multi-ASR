import Darwin
import Foundation
import XCTest
@testable import MultiASRApp

final class CLIProjectInterchangeTests: XCTestCase {
    func testCLIJSONExportsOnBothTimelinesImportAtOriginalMediaTimes() async throws {
        let fixture = try CLIInterchangeFixture()
        let input = fixture.root.appending(path: "source.asrproj")
        let project = ProjectDocument(
            id: "timeline-project",
            media: ProjectMediaReference(path: fixture.root.appending(path: "reference-only.wav").path, displayName: "reference-only.wav", durationSeconds: 20, fileIdentifier: nil),
            language: "en",
            selection: ProjectSelection(startSeconds: 12, endSeconds: 16),
            paragraphs: [ProjectParagraph(id: "paragraph", text: "Hello.", language: "en", boundary: ProjectTextBoundary(startSeconds: 12.5, endSeconds: 15, state: .manual))],
            sentences: [],
            words: [ProjectWord(id: "word", paragraphID: "paragraph", sentenceID: nil, text: "Hello", boundary: ProjectTextBoundary(startSeconds: 12.75, endSeconds: 13, state: .manual))]
        )
        try project.encodedData().write(to: input, options: .atomic)

        for timeline in ["source", "selection"] {
            let output = fixture.root.appending(path: "\(timeline).json")
            try await fixture.run(["project", "export", input.path, "--format", "json", "--timeline", timeline, "--output", output.path])
            let data = try Data(contentsOf: output)
            let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(raw["timeline"] as? String, timeline)
            let rawSegments = try XCTUnwrap(raw["segments"] as? [[String: Any]])
            XCTAssertEqual(rawSegments.first?["startSeconds"] as? Double, timeline == "selection" ? 0.5 : 12.5)

            let payload = try TranscriptImportParser.parse(data: data, fileExtension: "json")
            let paragraph = try XCTUnwrap(payload.paragraphs?.first)
            let word = try XCTUnwrap(payload.words?.first)
            XCTAssertEqual(paragraph.text, "Hello.")
            XCTAssertEqual(paragraph.boundary.startSeconds, 12.5, timeline)
            XCTAssertEqual(paragraph.boundary.endSeconds, 15, timeline)
            XCTAssertEqual(word.boundary.startSeconds, 12.75, timeline)
            XCTAssertEqual(word.boundary.endSeconds, 13, timeline)
            XCTAssertEqual(word.paragraphID, paragraph.id, timeline)
            XCTAssertEqual(payload.selection, project.selection, timeline)
        }
    }

    func testCLITranscriptPartialImportAndIDEditDecodeInNativeProject() async throws {
        let fixture = try CLIInterchangeFixture()
        let empty = fixture.root.appending(path: "empty.asrproj")
        let imported = fixture.root.appending(path: "imported.asrproj")
        let withWords = fixture.root.appending(path: "words.asrproj")
        let edited = fixture.root.appending(path: "edited.asrproj")
        let subtitles = fixture.root.appending(path: "sample.srt")
        try Data("1\n00:00:01,000 --> 00:00:02,000\nHello.\n".utf8).write(to: subtitles)
        try await fixture.run(["project", "create", "--media", fixture.root.appending(path: "reference-only.mkv").path, "--duration", "8", "--language", "en", "--output", empty.path])
        try await fixture.run(["project", "import-text", empty.path, subtitles.path, "--output", imported.path])
        let initial = try ProjectDocument.decode(from: Data(contentsOf: imported))
        let paragraphID = try XCTUnwrap(initial.paragraphs.first?.id)
        let partial = fixture.root.appending(path: "partial.json")
        let boundary: [String: Any] = ["startSeconds": 1.0, "endSeconds": 1.6, "state": "manual"]
        let partialWord: [String: Any] = ["id": "fixture-word", "paragraphID": paragraphID, "sentenceID": NSNull(), "text": "Hello", "boundary": boundary]
        try fixture.writeJSON(["words": [partialWord]], to: partial)
        try await fixture.run(["project", "import-text", imported.path, partial.path, "--format", "json", "--output", withWords.path])
        let patch = fixture.root.appending(path: "patch.json")
        let edits: [[String: Any]] = [
            ["op": "add", "path": "/media/audioStreamIndex", "value": 2],
            ["op": "add", "path": "/media/fileIdentifier", "value": "fixture-file"],
            ["op": "replace", "path": "/words/@fixture-word/text", "value": "Hallo"],
            ["op": "replace", "path": "/paragraphs/@\(pointerToken(paragraphID))/boundary/endSeconds", "value": 2.5],
        ]
        try fixture.writeJSON(edits, to: patch)
        try await fixture.run(["project", "edit", withWords.path, "--patch", patch.path, "--output", edited.path])

        let project = try ProjectDocument.decode(from: Data(contentsOf: edited))
        XCTAssertEqual(project.version, 3)
        XCTAssertEqual(project.timeline, .originalFile)
        XCTAssertEqual(project.media.audioStreamIndex, 2)
        XCTAssertEqual(project.media.fileIdentifier, "fixture-file")
        XCTAssertEqual(project.paragraphs.first?.id, paragraphID)
        XCTAssertEqual(project.paragraphs.first?.text, "Hallo.")
        XCTAssertEqual(project.paragraphs.first?.boundary.startSeconds, 1)
        XCTAssertEqual(project.paragraphs.first?.boundary.endSeconds, 2.5)
        XCTAssertEqual(project.words?.first?.id, "fixture-word")
        XCTAssertEqual(project.words?.first?.paragraphID, paragraphID)
        XCTAssertEqual(project.words?.first?.text, "Hallo")
        XCTAssertEqual(project.words?.first?.boundary.startSeconds, 1)
        XCTAssertEqual(project.words?.first?.boundary.endSeconds, 1.6)
        XCTAssertEqual(project.words?.first?.boundary.state, .stale)
    }

    func testCLIASSAndAdvancedSingerJSONDecodeAndRoundTripNatively() async throws {
        let fixture = try CLIInterchangeFixture()
        let empty = fixture.root.appending(path: "empty.asrproj")
        let imported = fixture.root.appending(path: "lyrics.asrproj")
        let edited = fixture.root.appending(path: "styled.asrproj")
        let ass = fixture.root.appending(path: "sample.ass")
        let source = #"""
        [V4+ Styles]
        Style: Main,Hiragino Sans,48,&H00332211,&H00665544,&H0,&H0,-1,0,0,0,100,100,0,0,1,4,2,8,20,20,70,1
        [Events]
        Dialogue: 0,0:00:01.00,0:00:02.00,Main,,0,0,0,,{\k150}日本語
        """#
        try Data(source.utf8).write(to: ass)
        try await fixture.run(["project", "create", "--media", fixture.root.appending(path: "reference-only.mp4").path, "--duration", "8", "--output", empty.path])
        try await fixture.run(["project", "import-text", empty.path, ass.path, "--target", "karaoke", "--output", imported.path])
        let initial = try ProjectDocument.decode(from: Data(contentsOf: imported))
        let lyrics = try XCTUnwrap(initial.karaoke)
        XCTAssertEqual(lyrics.style.fontName, "Hiragino Sans")
        XCTAssertEqual(lyrics.style.fontSize, 48)
        XCTAssertTrue(lyrics.style.isBold)
        XCTAssertEqual(lyrics.style.outlineWidth, 4)
        XCTAssertEqual(lyrics.style.shadowDepth, 2)
        XCTAssertEqual(lyrics.style.verticalPosition, .top)
        XCTAssertEqual(lyrics.style.marginVertical, 70)
        XCTAssertEqual(lyrics.units.first?.level, .syllable)
        XCTAssertEqual(lyrics.units.first?.boundary.startSeconds, 1)
        XCTAssertEqual(lyrics.units.first?.boundary.endSeconds, 2)
        let singerID = try XCTUnwrap(lyrics.lines.first?.singerID)
        let unitID = try XCTUnwrap(lyrics.units.first?.id)
        let stops: [[String: Any]] = [["colorHex": "#112233", "location": 0], ["colorHex": "#778899", "location": 1]]
        let paint: [String: Any] = ["kind": "linearGradient", "solidColorHex": "#112233", "gradientStops": stops, "angleDegrees": 45]
        let outline: [String: Any] = ["width": 3, "paint": paint]
        let shadow: [String: Any] = ["distance": 2, "angleDegrees": 90, "blurRadius": 2, "gamma": 1, "paint": paint]
        let visual: [String: Any] = ["fill": paint, "outline": outline, "shadow": shadow]
        let singerPath = "/karaoke/singers/@\(pointerToken(singerID))"
        let patch = fixture.root.appending(path: "style-patch.json")
        let styleEdits: [[String: Any]] = [
            ["op": "add", "path": singerPath + "/accentColorHex", "value": "#112233"],
            ["op": "add", "path": singerPath + "/automaticallyDerivesPalette", "value": false],
            ["op": "add", "path": singerPath + "/unsungStyle", "value": visual],
            ["op": "add", "path": singerPath + "/sungStyle", "value": visual],
            ["op": "replace", "path": "/karaoke/units/@\(pointerToken(unitID))/ruby", "value": "にほんご"],
            ["op": "replace", "path": "/karaoke/units/@\(pointerToken(unitID))/romanization", "value": "nihongo"],
        ]
        try fixture.writeJSON(styleEdits, to: patch)
        try await fixture.run(["project", "edit", imported.path, "--patch", patch.path, "--output", edited.path])

        let project = try ProjectDocument.decode(from: Data(contentsOf: edited))
        let styledLyrics = try XCTUnwrap(project.karaoke)
        let singer = try XCTUnwrap(styledLyrics.singers.first(where: { $0.id == singerID }))
        XCTAssertEqual(styledLyrics.units.first?.id, unitID)
        XCTAssertEqual(styledLyrics.units.first?.ruby, "にほんご")
        XCTAssertEqual(styledLyrics.units.first?.romanization, "nihongo")
        XCTAssertFalse(singer.automaticallyDerivesPalette)
        XCTAssertEqual(singer.sungStyle.fill.kind, .linearGradient)
        XCTAssertEqual(singer.sungStyle.fill.angleDegrees, 45)
        XCTAssertEqual(singer.sungStyle.fill.gradientStops.map(\.colorHex), ["#112233", "#778899"])
        XCTAssertEqual(singer.unsungStyle.outline.width, 3)
        XCTAssertEqual(singer.sungStyle.shadow.blurRadius, 2)
        XCTAssertEqual(singer.sungStyle.shadow.gamma, 1)
        XCTAssertEqual(try ProjectDocument.decode(from: project.encodedData()).karaoke, project.karaoke)
    }

    private func pointerToken(_ value: String) -> String {
        value.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
    }
}

private struct CLIInterchangeFixture {
    let root: URL
    let script: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "multi-asr-cli-interchange-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let projectRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        script = projectRoot.appending(path: "scripts/multi-asr")
    }

    func writeJSON(_ value: Any, to url: URL) throws {
        try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
    }

    func run(_ arguments: [String]) async throws {
        let process = Process()
        process.executableURL = script
        process.arguments = arguments
        process.currentDirectoryURL = root
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let diagnostic = Pipe()
        process.standardOutput = output
        process.standardError = diagnostic
        let handle = BackendProcessHandle()
        process.terminationHandler = { _ in handle.detach() }
        try process.run()
        handle.attach(process)
        // The child owns its inherited descriptors. Parent write ends must not keep EOF open.
        try? output.fileHandleForWriting.close()
        try? diagnostic.fileHandleForWriting.close()
        async let outputData = readPipe(output.fileHandleForReading)
        async let diagnosticData = readPipe(diagnostic.fileHandleForReading)
        let watchdog = DispatchWorkItem {
            guard process.isRunning else { return }
            handle.cancel()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(200)) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                // A timeout must unblock the test even if Foundation's exit callback is delayed.
                handle.detach()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(10), execute: watchdog)
        await handle.waitUntilExit()
        watchdog.cancel()
        let stdoutBytes = await outputData
        let stderrBytes = await diagnosticData
        let stdout = String(decoding: stdoutBytes, as: UTF8.self)
        let stderr = String(decoding: stderrBytes, as: UTF8.self)
        guard !handle.wasCancellationRequested else {
            XCTFail("Pure project CLI command exceeded its 10-second deadline: \(arguments)")
            throw CLIInterchangeError.timedOut
        }
        guard process.terminationStatus == 0 else {
            XCTFail("Pure project CLI command failed: \(stdout) \(stderr)")
            throw CLIInterchangeError.commandFailed
        }
        XCTAssertFalse(stdout.isEmpty)
    }

    private func readPipe(_ file: FileHandle) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: file.readDataToEndOfFile())
            }
        }
    }
}

private enum CLIInterchangeError: Error { case commandFailed, timedOut }
