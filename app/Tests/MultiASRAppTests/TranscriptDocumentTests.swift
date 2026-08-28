import Foundation
import XCTest
@testable import MultiASRApp

final class TranscriptDocumentTests: XCTestCase {
    func testExportDocumentUsesEditedSegmentsAndOmitsMissingWords() throws {
        let segments = [
            TranscriptSegment(
                id: "segment-1",
                startSeconds: 3,
                endSeconds: 4,
                text: "edited text",
                language: "English"
            ),
        ]
        let document = TranscriptExportDocument(
            sourcePath: "/tmp/source.wav",
            modelID: "model",
            selectionStartSeconds: 3,
            selectionEndSeconds: 4,
            segments: segments,
            words: []
        )

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: document.encodedData()) as? [String: Any]
        )
        XCTAssertEqual(object["text"] as? String, "edited text")
        XCTAssertNil(object["words"])
    }

    func testExportDocumentIncludesRealZeroDurationWord() throws {
        let document = TranscriptExportDocument(
            sourcePath: "/tmp/source.wav",
            modelID: "model",
            selectionStartSeconds: 0,
            selectionEndSeconds: 2,
            segments: [
                TranscriptSegment(
                    id: "segment-1",
                    startSeconds: 0,
                    endSeconds: 2,
                    text: "A R",
                    language: "English"
                ),
            ],
            words: [
                WordTiming(id: "word-1", startSeconds: 1.6, endSeconds: 1.6, text: "R"),
            ]
        )

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: document.encodedData()) as? [String: Any]
        )
        let words = try XCTUnwrap(object["words"] as? [[String: Any]])
        XCTAssertEqual(words.first?["startSeconds"] as? Double, 1.6)
        XCTAssertEqual(words.first?["endSeconds"] as? Double, 1.6)
    }

    func testBackendClientWritesAllFiveFormats() async throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let projectRoot = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-swift-export-tests", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        let inputURL = temporaryRoot.appending(path: "source.json")
        let outputURL = temporaryRoot.appending(path: "output", directoryHint: .isDirectory)
        let document = TranscriptExportDocument(
            sourcePath: "/tmp/source.wav",
            modelID: "model",
            selectionStartSeconds: 0,
            selectionEndSeconds: 2,
            segments: [
                TranscriptSegment(
                    id: "segment-1",
                    startSeconds: 0,
                    endSeconds: 2,
                    text: "hello",
                    language: "English"
                ),
            ],
            words: [
                WordTiming(id: "word-1", startSeconds: 0, endSeconds: 2, text: "hello"),
            ]
        )
        try document.encodedData().write(to: inputURL)
        let client = BackendClient(
            configuration: BackendConfiguration(
                projectRoot: projectRoot,
                pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"),
                pythonPath: projectRoot.appending(path: "backend/src").path
            )
        )
        var exportedPaths: [String] = []

        for try await message in client.events(
            arguments: [
                "export.write", inputURL.path,
                "--format", "all",
                "--output", outputURL.path,
                "--timeline", "source",
            ]
        ) {
            if message.event == "export.result" {
                exportedPaths = message["files"]?.arrayValue?.compactMap {
                    $0.objectValue?["path"]?.stringValue
                } ?? []
            }
        }

        XCTAssertEqual(exportedPaths.count, 5)
        XCTAssertTrue(exportedPaths.allSatisfy(FileManager.default.fileExists(atPath:)))
    }
}
