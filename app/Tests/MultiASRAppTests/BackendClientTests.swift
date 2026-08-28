import XCTest
@testable import MultiASRApp

final class BackendClientTests: XCTestCase {
    func testModelListReturnsAvailableASRModel() async throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let projectRoot = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let configuration = BackendConfiguration(
            projectRoot: projectRoot,
            pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"),
            pythonPath: projectRoot.appending(path: "backend/src").path
        )
        let client = BackendClient(configuration: configuration)
        var result: BackendMessage?

        for try await message in client.events(arguments: ["model.list"]) {
            if message.event == "model.list.result" {
                result = message
            }
        }

        let models = try XCTUnwrap(result?["models"]?.arrayValue)
        let asr = try XCTUnwrap(models.first { model in
            model.objectValue?["id"]?.stringValue == "qwen3-asr-0.6b-fp16"
        }?.objectValue)
        XCTAssertEqual(asr["downloadState"]?.stringValue, "available")
        XCTAssertEqual(asr["validationState"]?.stringValue, "smoke_passed")
    }
}


final class ActiveSegmentTests: XCTestCase {
    func testPlaybackPositionUsesMostRecentSegmentAcrossGaps() {
        let segments = [
            TranscriptSegment(id: "first", startSeconds: 1, endSeconds: 2, text: "A", language: "English"),
            TranscriptSegment(id: "second", startSeconds: 4, endSeconds: 5, text: "B", language: "English"),
        ]

        XCTAssertNil(AppViewModel.activeSegmentID(in: segments, at: 0.5))
        XCTAssertEqual(AppViewModel.activeSegmentID(in: segments, at: 1.5), "first")
        XCTAssertEqual(AppViewModel.activeSegmentID(in: segments, at: 3.0), "first")
        XCTAssertEqual(AppViewModel.activeSegmentID(in: segments, at: 4.5), "second")
    }
}
