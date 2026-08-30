import XCTest
@testable import MultiASRApp

final class TranscriptImportTests: XCTestCase {
    func testTimedTextAndSubtitleFilesProduceAlignedParagraphs() throws {
        let timed = try TranscriptImportParser.parse(
            data: Data("[00:00:01.250 --> 00:00:02.500] 第一段\n".utf8),
            fileExtension: "txt"
        )
        XCTAssertEqual(timed.paragraphs?.first?.text, "第一段")
        XCTAssertEqual(timed.paragraphs?.first?.boundary.startSeconds, 1.25)
        XCTAssertEqual(timed.paragraphs?.first?.boundary.state, .aligned)

        let srt = try TranscriptImportParser.parse(
            data: Data("1\n00:00:03,000 --> 00:00:04,500\nSecond line\n\n".utf8),
            fileExtension: "srt"
        )
        XCTAssertEqual(srt.paragraphs?.first?.text, "Second line")
        XCTAssertEqual(srt.paragraphs?.first?.boundary.endSeconds, 4.5)
    }

    func testPlainTextProducesUnresolvedParagraphs() throws {
        let payload = try TranscriptImportParser.parse(
            data: Data("第一段\n第二段\n".utf8),
            fileExtension: "txt"
        )
        XCTAssertEqual(payload.paragraphs?.map(\.text), ["第一段", "第二段"])
        XCTAssertTrue(payload.paragraphs?.allSatisfy { $0.boundary.state == .unresolved } == true)
        XCTAssertEqual(payload.sentences, [])
        XCTAssertNil(payload.words)
    }

    func testTSVOnlyReplacesWordData() throws {
        let payload = try TranscriptImportParser.parse(
            data: Data("start\tend\ttext\n1.250\t1.500\thello\n".utf8),
            fileExtension: "tsv"
        )
        XCTAssertNil(payload.paragraphs)
        XCTAssertEqual(payload.words?.first?.text, "hello")
        XCTAssertEqual(payload.words?.first?.boundary.startSeconds, 1.25)
    }

    func testExportJSONPreservesAvailableSegmentsWordsAndSelection() throws {
        let data = Data("""
        {
          "sourcePath": "/media/source.wav",
          "selectionStartSeconds": 1,
          "selectionEndSeconds": 5,
          "segments": [{"text":"Segment","startSeconds":1,"endSeconds":3}],
          "words": [{"text":"Word","startSeconds":1.2,"endSeconds":1.6}]
        }
        """.utf8)
        let payload = try TranscriptImportParser.parse(data: data, fileExtension: "json")
        XCTAssertEqual(payload.paragraphs?.first?.text, "Segment")
        XCTAssertEqual(payload.words?.first?.text, "Word")
        XCTAssertEqual(payload.selection?.startSeconds, 1)
        XCTAssertEqual(payload.selection?.endSeconds, 5)
    }

    func testVTTSupportsMultilineCueText() throws {
        let data = Data("WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nline one\nline two\n".utf8)
        let payload = try TranscriptImportParser.parse(data: data, fileExtension: "vtt")
        XCTAssertEqual(payload.paragraphs?.first?.text, "line one\nline two")
    }
}
