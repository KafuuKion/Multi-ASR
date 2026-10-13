import Foundation
import XCTest
@testable import MultiASRApp

final class RevisionComparisonTests: XCTestCase {
    func testInsertionDoesNotMarkLaterUnchangedParagraphsAsModified() {
        let before = structure([paragraph("a", "One"), paragraph("b", "Two")])
        let after = structure([paragraph("new", "Added"), paragraph("a", "One"), paragraph("b", "Two")])
        let comparison = RevisionComparison(historical: before, current: after)

        XCTAssertEqual(comparison.addedCount, 1)
        XCTAssertEqual(comparison.deletedCount, 0)
        XCTAssertEqual(comparison.modifiedCount, 0)
        XCTAssertEqual(comparison.unchangedCount, 2)
        XCTAssertEqual(comparison.affectedCount, 1)
    }

    func testStableIDsDistinguishAddedDeletedAndEditedDuplicateText() {
        let before = structure([paragraph("kept", "Same"), paragraph("deleted", "Same"), paragraph("edited", "Old")])
        let after = structure([paragraph("kept", "Same"), paragraph("added", "Same"), paragraph("edited", "New")])
        let comparison = RevisionComparison(historical: before, current: after)

        XCTAssertEqual(comparison.addedCount, 1)
        XCTAssertEqual(comparison.deletedCount, 1)
        XCTAssertEqual(comparison.modifiedCount, 1)
        XCTAssertEqual(comparison.unchangedCount, 1)
        XCTAssertEqual(comparison.paragraphs.first(where: { $0.id == "edited" })?.aspects, [.text])
    }

    func testReorderedSharedParagraphsAreReported() {
        let before = structure([paragraph("a", "One"), paragraph("b", "Two")])
        let after = structure([paragraph("b", "Two"), paragraph("a", "One")])
        let comparison = RevisionComparison(historical: before, current: after)

        XCTAssertEqual(comparison.modifiedCount, 2)
        XCTAssertTrue(comparison.paragraphs.allSatisfy { $0.aspects == [.order] })
    }

    func testSentenceAndWordTimingChangesCountParagraphOnlyOnce() {
        let sentence = ProjectSentence(id: "s", paragraphID: "p", text: "Same", language: "en", boundary: .unresolved)
        let word = ProjectWord(id: "w", paragraphID: nil, sentenceID: "s", text: "Same", boundary: .unresolved)
        let before = TranscriptStructure(paragraphs: [paragraph("p", "Same")], sentences: [sentence], words: [word])
        var after = before
        after.sentences[0].boundary = ProjectTextBoundary(startSeconds: 1, endSeconds: 2, state: .manual)
        after.words[0].boundary = ProjectTextBoundary(startSeconds: 1, endSeconds: 2, state: .aligned)
        let comparison = RevisionComparison(historical: before, current: after)

        XCTAssertEqual(comparison.modifiedCount, 1)
        XCTAssertEqual(comparison.paragraphs[0].aspects, [.sentences, .words])
        XCTAssertEqual(comparison.unassignedWordChangeCount, 0)
    }

    func testUnassignedWordChangesAreReportedOutsideParagraphCount() {
        var before = structure([paragraph("p", "Same")])
        before.words = [ProjectWord(id: "unassigned", paragraphID: nil, sentenceID: nil, text: "Old", boundary: .unresolved)]
        var after = before
        after.words[0].text = "New"
        let comparison = RevisionComparison(historical: before, current: after)

        XCTAssertEqual(comparison.affectedCount, 0)
        XCTAssertEqual(comparison.unassignedWordChangeCount, 1)
    }

    func testLegacySnapshotDoesNotTreatMissingSentenceAndWordSnapshotAsModification() {
        let before = structure([paragraph("p", "Same")])
        var after = before
        after.sentences = [ProjectSentence(id: "s", paragraphID: "p", text: "Same", language: "en", boundary: .unresolved)]
        after.words = [ProjectWord(id: "w", paragraphID: "p", sentenceID: "s", text: "Same", boundary: .unresolved)]

        XCTAssertEqual(RevisionComparison(historical: before, current: after).modifiedCount, 1)
        XCTAssertEqual(RevisionComparison(historical: before, current: after, compareFullStructure: false).modifiedCount, 0)
    }

    func testWorkingCopyOverlayPreservesUnresolvedWordsAndOriginalWordOrder() {
        let boundary = ProjectTextBoundary(startSeconds: 1, endSeconds: 2, state: .aligned)
        var saved = structure([paragraph("p", "One draft two")])
        saved.words = [
            ProjectWord(id: "first", paragraphID: "p", sentenceID: nil, text: "One", boundary: boundary),
            ProjectWord(id: "draft", paragraphID: "p", sentenceID: nil, text: "draft", boundary: .unresolved),
            ProjectWord(id: "last", paragraphID: "p", sentenceID: nil, text: "two", boundary: boundary),
        ]
        let current = saved.overlayWorkingCopy(
            segments: [TranscriptSegment(id: "p", startSeconds: 0, endSeconds: 4, text: "One draft two", language: "en")],
            words: [WordTiming(id: "first", startSeconds: 1, endSeconds: 2, text: "One"), WordTiming(id: "last", startSeconds: 1, endSeconds: 2, text: "two")],
            sentenceBoundaries: [:]
        )

        XCTAssertEqual(current, saved)
        XCTAssertEqual(RevisionComparison(historical: saved, current: current).affectedCount, 0)
    }

    func testWorkingCopyOverlayIncludesUnsavedTextAndSentenceBoundary() {
        var saved = structure([paragraph("p", "Old")])
        saved.sentences = [ProjectSentence(id: "s", paragraphID: "p", text: "Old", language: "en", boundary: .unresolved)]
        let current = saved.overlayWorkingCopy(
            segments: [TranscriptSegment(id: "p", startSeconds: 0, endSeconds: 4, text: "New", language: "en")],
            words: [],
            sentenceBoundaries: ["s": ProjectTextBoundary(startSeconds: 1, endSeconds: 2, state: .manual)]
        )
        let comparison = RevisionComparison(historical: saved, current: current)

        XCTAssertEqual(comparison.modifiedCount, 1)
        XCTAssertEqual(comparison.paragraphs[0].aspects, [.text, .sentences])
    }

    private func paragraph(_ id: String, _ text: String) -> ProjectParagraph {
        ProjectParagraph(id: id, text: text, language: "en", boundary: ProjectTextBoundary(startSeconds: 0, endSeconds: 4, state: .aligned))
    }

    private func structure(_ paragraphs: [ProjectParagraph]) -> TranscriptStructure {
        TranscriptStructure(paragraphs: paragraphs, sentences: [], words: [])
    }
}
