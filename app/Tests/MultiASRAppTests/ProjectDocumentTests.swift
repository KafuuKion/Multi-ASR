import Foundation
import XCTest
@testable import MultiASRApp

final class ProjectDocumentTests: XCTestCase {
    func testCurrentRoundTripPreservesStableIDsOriginalTimelineAndOptionalWords() throws {
        let document = ProjectDocument(
            id: "project-1",
            media: ProjectMediaReference(
                path: "/media/original.wav",
                displayName: "original.wav",
                durationSeconds: 30,
                fileIdentifier: "media-1"
            ),
            language: "zh-Hans",
            selection: ProjectSelection(startSeconds: 2, endSeconds: 20),
            paragraphs: [
                ProjectParagraph(
                    id: "paragraph-1",
                    text: "第一段",
                    language: "zh-Hans",
                    boundary: ProjectTextBoundary(startSeconds: 2, endSeconds: 10, state: .manual)
                ),
            ],
            sentences: [
                ProjectSentence(
                    id: "sentence-1",
                    paragraphID: "paragraph-1",
                    text: "第一段",
                    language: "zh-Hans",
                    boundary: ProjectTextBoundary(startSeconds: 2, endSeconds: 10, state: .aligned)
                ),
            ],
            words: nil
        )

        let decoded = try ProjectDocument.decode(from: document.encodedData())

        XCTAssertEqual(decoded, document)
        XCTAssertEqual(decoded.format, "multi-asr-project")
        XCTAssertEqual(decoded.version, 3)
        XCTAssertEqual(decoded.timeline, .originalFile)
        XCTAssertNil(decoded.words)
    }

    func testRelinkingMediaDoesNotChangeTranscriptData() {
        let document = ProjectDocument(
            id: "project-1",
            media: ProjectMediaReference(
                path: "/old/source.wav",
                displayName: "source.wav",
                durationSeconds: 30,
                fileIdentifier: nil
            ),
            language: "en",
            selection: ProjectSelection(startSeconds: 0, endSeconds: 30),
            paragraphs: [],
            sentences: [],
            words: []
        )

        let relinked = document.relinkingMedia(to: URL(fileURLWithPath: "/new/moved.wav"))

        XCTAssertEqual(relinked.id, document.id)
        XCTAssertEqual(relinked.media.path, "/new/moved.wav")
        XCTAssertEqual(relinked.media.displayName, "moved.wav")
        XCTAssertEqual(relinked.selection, document.selection)
        XCTAssertEqual(relinked.paragraphs, document.paragraphs)
        XCTAssertEqual(relinked.sentences, document.sentences)
        XCTAssertEqual(relinked.words, document.words)
    }

    func testLegacyCoarseJSONDoesNotInventSentenceTiming() throws {
        let data = Data(
            """
            {
              "sourcePath": "/media/legacy.wav",
              "modelID": "legacy-model",
              "text": "Hello world",
              "selectionStartSeconds": 1.0,
              "selectionEndSeconds": 4.0,
              "segments": [
                {"text": "Hello world", "startSeconds": 1.0, "endSeconds": 4.0}
              ]
            }
            """.utf8
        )

        let decoded = try ProjectDocument.decode(from: data)

        XCTAssertEqual(decoded.format, "multi-asr-project")
        XCTAssertEqual(decoded.timeline, .originalFile)
        XCTAssertEqual(decoded.paragraphs[0].boundary.state, .aligned)
        XCTAssertEqual(decoded.sentences.count, 1)
        XCTAssertEqual(decoded.sentences[0].boundary, .unresolved)
        XCTAssertNil(decoded.words)
    }

    func testLegacyMissingBoundariesRemainUnresolvedAndNil() throws {
        let data = Data(
            """
            {
              "sourcePath": "/media/legacy.wav",
              "segments": [{"text": "No timing"}],
              "words": [{"text": "No"}]
            }
            """.utf8
        )

        let decoded = try ProjectDocument.decode(from: data)

        XCTAssertEqual(decoded.paragraphs[0].boundary, .unresolved)
        XCTAssertEqual(decoded.sentences[0].boundary, .unresolved)
        XCTAssertEqual(decoded.words?[0].boundary, .unresolved)
        XCTAssertNil(decoded.words?[0].boundary.startSeconds)
        XCTAssertNil(decoded.words?[0].boundary.endSeconds)
    }

    func testProjectFileExtensionIsASRProj() {
        XCTAssertEqual(ProjectDocument.fileExtension, "asrproj")
    }
}
