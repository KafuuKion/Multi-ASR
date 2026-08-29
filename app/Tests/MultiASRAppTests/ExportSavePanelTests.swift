import XCTest
@testable import MultiASRApp

final class ExportSavePanelTests: XCTestCase {
    func testSuggestedNamesMatchEachOutputKind() {
        XCTAssertEqual(TranscriptExportFormat.all.suggestedName(sourceBaseName: "meeting"), "meeting")
        XCTAssertEqual(TranscriptExportFormat.txt.suggestedName(sourceBaseName: "meeting"), "meeting.txt")
        XCTAssertEqual(
            TranscriptExportFormat.txtTimed.suggestedName(sourceBaseName: "meeting"),
            "meeting.timestamps.txt"
        )
        XCTAssertEqual(TranscriptExportFormat.srt.suggestedName(sourceBaseName: "meeting"), "meeting.srt")
    }

    func testChangingFormatPreservesCustomStem() {
        XCTAssertEqual(
            TranscriptExportFormat.srt.replacingSuffix(
                in: "Meeting.final.timestamps.txt",
                from: .txtTimed
            ),
            "Meeting.final.srt"
        )
        XCTAssertEqual(
            TranscriptExportFormat.all.replacingSuffix(in: "Meeting.final.vtt", from: .vtt),
            "Meeting.final"
        )
    }

    func testTSVIsUnavailableWithoutRealWordsButAllRemainsAvailable() {
        let formats = TranscriptExportFormat.available(hasWords: false)
        XCTAssertTrue(formats.contains(.all))
        XCTAssertFalse(formats.contains(.tsv))
        XCTAssertEqual(formats.count, 6)
    }
}
