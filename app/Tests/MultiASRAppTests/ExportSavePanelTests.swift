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

    @MainActor
    func testNativeAccessoryKeepsDraftAndFormatCallbackInSync() {
        let draft = TranscriptExportPanelDraft(format: .txtTimed, timeline: "source", hasWords: true)
        var change: (TranscriptExportFormat, TranscriptExportFormat)?
        let accessory = TranscriptExportAccessoryNSView(draft: draft) { previous, next in
            change = (previous, next)
        }

        accessory.chooseFormat(.srt)
        accessory.chooseTimeline("selection")

        XCTAssertEqual(draft.format, .srt)
        XCTAssertEqual(draft.timeline, "selection")
        XCTAssertEqual(change?.0, .txtTimed)
        XCTAssertEqual(change?.1, .srt)
    }

    @MainActor
    func testNativeAccessoryOmitsTSVWithoutWordTimings() {
        let draft = TranscriptExportPanelDraft(format: .txtTimed, timeline: "source", hasWords: false)
        let accessory = TranscriptExportAccessoryNSView(draft: draft) { _, _ in }
        let values = accessory.formatPopUpButton.itemArray.compactMap {
            $0.representedObject as? String
        }

        XCTAssertFalse(values.contains(TranscriptExportFormat.tsv.rawValue))
    }
}
