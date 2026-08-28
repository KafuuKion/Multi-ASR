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
