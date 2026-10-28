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

    func testExplicitExportTimelinesRestoreSourceTimesBeforeMatchingWordOwnership() throws {
        for timeline in ["source", "selection"] {
            let offset = timeline == "selection" ? 12.0 : 0
            let object: [String: Any] = [
                "sourcePath": "/media/source.wav",
                "timeline": timeline,
                "selectionStartSeconds": 12,
                "selectionEndSeconds": 16,
                "segments": [["text": "Segment", "startSeconds": 12.5 - offset, "endSeconds": 15.0 - offset]],
                "words": [["text": "Word", "startSeconds": 12.75 - offset, "endSeconds": 13.0 - offset]],
            ]
            let data = try JSONSerialization.data(withJSONObject: object)
            let payload = try TranscriptImportParser.parse(data: data, fileExtension: "json")
            let paragraph = try XCTUnwrap(payload.paragraphs?.first)
            let word = try XCTUnwrap(payload.words?.first)
            XCTAssertEqual(paragraph.boundary.startSeconds, 12.5, timeline)
            XCTAssertEqual(paragraph.boundary.endSeconds, 15, timeline)
            XCTAssertEqual(word.boundary.startSeconds, 12.75, timeline)
            XCTAssertEqual(word.boundary.endSeconds, 13, timeline)
            XCTAssertEqual(word.paragraphID, paragraph.id, timeline)
            XCTAssertEqual(word.sentenceID, payload.sentences?.first?.id, timeline)
            XCTAssertEqual(payload.selection, ProjectSelection(startSeconds: 12, endSeconds: 16), timeline)

            let project = try ProjectDocument.decode(from: data)
            let normalized = try ProjectDocument.decode(from: project.encodedData())
            XCTAssertEqual(normalized, project, "Normalized project times must not be offset twice: \(timeline)")
            XCTAssertEqual(normalized.timeline, .originalFile)
        }
    }

    func testSelectionTimelineRequiresAnExplicitValidSourceOffset() throws {
        let invalidOffsets: [Double?] = [nil, -1]
        for offset in invalidOffsets {
            var object: [String: Any] = ["sourcePath": "/media/source.wav", "timeline": "selection", "segments": []]
            if let offset { object["selectionStartSeconds"] = offset }
            let data = try JSONSerialization.data(withJSONObject: object)
            XCTAssertThrowsError(try TranscriptImportParser.parse(data: data, fileExtension: "json")) { error in
                XCTAssertTrue(error.localizedDescription.contains("selectionStartSeconds"))
            }
        }
    }

    func testExplicitJSONTimelineRejectsUnknownTimeBasisAndOffsetOverflow() throws {
        let unknown = Data(#"{"sourcePath":"/media/source.wav","timeline":"unknown","segments":[]}"#.utf8)
        XCTAssertThrowsError(try TranscriptImportParser.parse(data: unknown, fileExtension: "json")) { error in
            XCTAssertTrue(error.localizedDescription.contains("不支持的转录时间轴"))
        }
        let overflow = Data(#"{"sourcePath":"/media/source.wav","timeline":"selection","selectionStartSeconds":1e308,"segments":[{"text":"Segment","startSeconds":1e308,"endSeconds":1e308}]}"#.utf8)
        XCTAssertThrowsError(try TranscriptImportParser.parse(data: overflow, fileExtension: "json")) { error in
            XCTAssertTrue(error.localizedDescription.contains("原文件时间范围"))
        }
    }

    func testLegacyJSONPreservesGlobalAudioStreamIndexAcrossTimelinesAndProjectRoundTrip() throws {
        for timeline in ["source", "selection"] {
            let data = Data("""
            {"sourcePath":"/media/source.mov","timeline":"\(timeline)","audioStreamIndex":7,"selectionStartSeconds":12,"segments":[{"text":"Segment","startSeconds":0,"endSeconds":1}]}
            """.utf8)
            let project = try ProjectDocument.decode(from: data)
            XCTAssertEqual(project.media.audioStreamIndex, 7, timeline)
            XCTAssertEqual(project.paragraphs.first?.boundary.startSeconds, timeline == "selection" ? 12 : 0, timeline)
            let roundTrip = try ProjectDocument.decode(from: project.encodedData())
            XCTAssertEqual(roundTrip.media.audioStreamIndex, 7, timeline)
            XCTAssertEqual(roundTrip, project, timeline)
        }
    }

    func testLegacyJSONWithoutAudioStreamIndexRetainsOptionalSelection() throws {
        for field in ["", ",\"audioStreamIndex\":null"] {
            let data = Data("{\"sourcePath\":\"/media/source.wav\",\"segments\":[]\(field)}".utf8)
            let project = try ProjectDocument.decode(from: data)
            XCTAssertNil(project.media.audioStreamIndex)
            XCTAssertNil(try ProjectDocument.decode(from: project.encodedData()).media.audioStreamIndex)
        }
        let zero = Data(#"{"sourcePath":"/media/source.mov","audioStreamIndex":0,"segments":[]}"#.utf8)
        XCTAssertEqual(try ProjectDocument.decode(from: zero).media.audioStreamIndex, 0)
    }

    func testLegacyJSONRejectsInvalidAudioStreamIndices() throws {
        for timeline in ["source", "selection"] {
            for value in ["true", "false", "-1", "9223372036854775808", "1.5", "\"7\""] {
                let data = Data("""
                {"sourcePath":"/media/source.mov","timeline":"\(timeline)","selectionStartSeconds":0,"audioStreamIndex":\(value),"segments":[]}
                """.utf8)
                XCTAssertThrowsError(try ProjectDocument.decode(from: data), "\(timeline): \(value)")
                XCTAssertThrowsError(try TranscriptImportParser.parse(data: data, fileExtension: "json"), "\(timeline): \(value)")
            }
        }
    }

    func testLegacyJSONPreservesTopLevelLanguageWithoutReplacingPerSegmentLanguage() throws {
        for timeline in ["source", "selection"] {
            let data = Data("""
            {"sourcePath":"/media/source.wav","timeline":"\(timeline)","selectionStartSeconds":0,"language":"English","segments":[{"text":"Japanese text","language":"Japanese"},{"text":"English text"}]}
            """.utf8)
            let project = try ProjectDocument.decode(from: data)
            XCTAssertEqual(project.language, "English", timeline)
            XCTAssertEqual(project.paragraphs.map(\.language), ["Japanese", "English"], timeline)
            let roundTrip = try ProjectDocument.decode(from: project.encodedData())
            XCTAssertEqual(roundTrip, project, timeline)
        }
    }

    func testLegacyJSONWithoutTopLevelLanguageRetainsSegmentFallback() throws {
        let withSegmentLanguage = Data(#"{"sourcePath":"/media/source.wav","segments":[{"text":"Japanese text","language":"Japanese"},{"text":"Other text"}]}"#.utf8)
        let inferred = try ProjectDocument.decode(from: withSegmentLanguage)
        XCTAssertEqual(inferred.language, "Japanese")
        XCTAssertEqual(inferred.paragraphs.map(\.language), ["Japanese", "Japanese"])
        let withoutLanguages = Data(#"{"sourcePath":"/media/source.wav","segments":[{"text":"Unknown language"}]}"#.utf8)
        let unknown = try ProjectDocument.decode(from: withoutLanguages)
        XCTAssertEqual(unknown.language, "und")
        XCTAssertEqual(unknown.paragraphs.first?.language, "und")
    }

    func testVTTSupportsMultilineCueText() throws {
        let data = Data("WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nline one\nline two\n".utf8)
        let payload = try TranscriptImportParser.parse(data: data, fileExtension: "vtt")
        XCTAssertEqual(payload.paragraphs?.first?.text, "line one\nline two")
    }
}
