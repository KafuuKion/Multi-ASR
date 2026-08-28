import Foundation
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

    func testCancelableInvocationTerminatesChildAndReceivesCanceledEvent() async throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let projectRoot = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixtureRoot = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-cancel-tests", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let packageDirectory = fixtureRoot
            .appending(path: "src", directoryHint: .isDirectory)
            .appending(path: "multi_asr_backend", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
        try Data().write(to: packageDirectory.appending(path: "__init__.py"))
        let script = """
        import json
        import signal
        import time

        def cancel(_signum, _frame):
            print(json.dumps({"protocolVersion": 1, "event": "transcription.canceled", "reason": "user"}), flush=True)
            raise SystemExit(130)

        signal.signal(signal.SIGTERM, cancel)
        print(json.dumps({"protocolVersion": 1, "event": "transcription.started"}), flush=True)
        for _ in range(100):
            time.sleep(0.01)
        """
        try Data(script.utf8).write(to: packageDirectory.appending(path: "__main__.py"))

        let client = BackendClient(
            configuration: BackendConfiguration(
                projectRoot: fixtureRoot,
                pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"),
                pythonPath: fixtureRoot.appending(path: "src").path
            )
        )
        let invocation = client.start(arguments: ["transcription.start", "/tmp/fake.wav"])
        var eventNames: [String] = []
        for try await message in invocation.events {
            eventNames.append(message.event)
            if message.event == "transcription.started" {
                invocation.cancel()
            }
        }

        XCTAssertEqual(eventNames, ["transcription.started", "transcription.canceled"])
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
