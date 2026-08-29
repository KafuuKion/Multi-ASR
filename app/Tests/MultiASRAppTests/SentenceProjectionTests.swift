import Foundation
import XCTest
@testable import MultiASRApp

final class SentenceProjectionTests: XCTestCase {
    func testUsesTranscriptPunctuationAndParagraphBoundariesWhenWordsHaveNoPunctuation() {
        let segments = [
            TranscriptSegment(
                id: "first",
                startSeconds: 0,
                endSeconds: 4,
                text: "はい、出てきた。待ってたんだよ。",
                language: "Japanese"
            ),
            TranscriptSegment(
                id: "second",
                startSeconds: 4,
                endSeconds: 8,
                text: "早く帰る；また明日。",
                language: "Japanese"
            ),
        ]
        let tokens = ["はい", "出てきた", "待ってたんだよ", "早く帰る", "また明日"]
        let words = tokens.enumerated().map { index, token in
            WordTiming(
                id: "word-\(index)",
                startSeconds: Double(index),
                endSeconds: Double(index + 1),
                text: token
            )
        }

        let projections = SentenceProjectionBuilder.build(segments: segments, words: words)

        XCTAssertEqual(projections.map(\.text), ["はい、出てきた。", "待ってたんだよ。", "早く帰る；", "また明日。"])
        XCTAssertEqual(projections.map { $0.words.map(\.text) }, [
            ["はい", "出てきた"],
            ["待ってたんだよ"],
            ["早く帰る"],
            ["また明日"],
        ])
        XCTAssertEqual(projections.flatMap(\.words).map(\.id), words.map(\.id))
    }

    func testSentenceRangesUseUTF16OffsetsForEditableCJKText() {
        let text = "第一句。第二句！"
        let ranges = SentenceProjectionBuilder.sentenceRanges(in: text)
        let source = text as NSString

        XCTAssertEqual(ranges.map { source.substring(with: $0) }, ["第一句。", "第二句！"])
        XCTAssertEqual(NSMaxRange(ranges[1]), source.length)
    }
}
