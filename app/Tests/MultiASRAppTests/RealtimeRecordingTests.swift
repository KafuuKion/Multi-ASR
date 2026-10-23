@preconcurrency import AVFoundation
import Foundation
import XCTest
@testable import MultiASRApp

final class RealtimeRecordingWriterTests: XCTestCase {
    func testOriginalStereoSampleRateAndFramesSurviveSequentialWrites() throws {
        let root = temporaryRecordingRoot()
        let url = RealtimeRecordingFiles.newMasterURL(in: root)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let writer = try RealtimeRecordingWriter(url: url, format: format)
        try writer.append(makeRecordingBuffer(format: format, frames: 480, value: 0.25))
        // No append while paused: the next buffer directly follows the first.
        try writer.append(makeRecordingBuffer(format: format, frames: 240, value: -0.5))
        let result = writer.finish()
        XCTAssertEqual(result.frameCount, 720)
        XCTAssertEqual(result.sampleRate, 48_000)
        XCTAssertEqual(result.channelCount, 2)
        let saved = try AVAudioFile(forReading: url)
        XCTAssertEqual(saved.fileFormat.sampleRate, 48_000)
        XCTAssertEqual(saved.fileFormat.channelCount, 2)
        XCTAssertEqual(saved.length, 720)
        let read = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: saved.processingFormat, frameCapacity: 720))
        try saved.read(into: read)
        let channel = try XCTUnwrap(read.floatChannelData?[1])
        XCTAssertEqual(channel[479], 0.25, accuracy: 0.000_001)
        XCTAssertEqual(channel[480], -0.5, accuracy: 0.000_001)
    }

    func testWriterRefusesExistingDestinationAndRetainsPartialAudioOnFormatChange() throws {
        let root = temporaryRecordingRoot()
        let url = RealtimeRecordingFiles.newMasterURL(in: root)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let writer = try RealtimeRecordingWriter(url: url, format: format)
        try writer.append(makeRecordingBuffer(format: format, frames: 20, value: 0.125))
        let changed = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        XCTAssertThrowsError(try writer.append(makeRecordingBuffer(format: changed, frames: 20, value: 0)))
        let result = writer.finish()
        XCTAssertNotNil(result.errorMessage)
        XCTAssertEqual(try AVAudioFile(forReading: url).length, 20)
        let original = try Data(contentsOf: url)
        XCTAssertThrowsError(try RealtimeRecordingWriter(url: url, format: format))
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testDeprecationMovesMasterWithoutOverwritingOtherFiles() throws {
        let root = temporaryRecordingRoot()
        let source = RealtimeRecordingFiles.newMasterURL(in: root)
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data("retained audio".utf8)
        try data.write(to: source)
        let archived = try RealtimeRecordingFiles.deprecateMaster(source, in: root)
        XCTAssertTrue(archived.pathComponents.contains("__deprecated"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: archived), data)
        XCTAssertNotEqual(RealtimeRecordingFiles.newExportURL(masterURL: source, format: "m4a"), RealtimeRecordingFiles.newExportURL(masterURL: source, format: "m4a"))
    }
}

final class RealtimeRecordingStoreTests: XCTestCase {
    func testAudioOnlySessionRoundTripsAndConversionUpdatePreservesDateAndText() async throws {
        let root = temporaryRecordingRoot()
        let store = try TranscriptStore(databaseURL: root.appending(path: "transcripts.sqlite3"))
        var metadata = RealtimeRecordingMetadata(masterPath: root.appending(path: "master.wav").path, exportPath: nil, requestedFormat: "m4a", conversionState: .captured, conversionError: nil, sampleRate: 48_000, channelCount: 2, frameCount: 480)
        try await store.saveRealtimeSession(id: "audio-only", modelID: "fixture", durationSeconds: 0.01, segments: [], recording: metadata)
        let first = try await store.loadRealtimeSession(id: "audio-only")
        XCTAssertEqual(first?.summary.segmentCount, 0)
        XCTAssertEqual(first?.summary.recording, metadata)
        metadata.conversionState = .completed
        metadata.exportPath = root.appending(path: "recording.m4a").path
        try await store.updateRealtimeRecording(id: "audio-only", recording: metadata)
        let updated = try await store.loadRealtimeSession(id: "audio-only")
        XCTAssertEqual(updated?.summary.createdAt, first?.summary.createdAt)
        XCTAssertEqual(updated?.summary.recording, metadata)
        XCTAssertEqual(updated?.segments.count, 0)
    }

    func testInterruptedConversionRecoversToCapturedAndLegacyTextSessionRemainsReadable() async throws {
        let root = temporaryRecordingRoot()
        let store = try TranscriptStore(databaseURL: root.appending(path: "transcripts.sqlite3"))
        let metadata = RealtimeRecordingMetadata(masterPath: root.appending(path: "master.wav").path, exportPath: nil, requestedFormat: "flac", conversionState: .converting, conversionError: nil, sampleRate: 44_100, channelCount: 1, frameCount: 441)
        try await store.saveRealtimeSession(id: "interrupted", modelID: "fixture", durationSeconds: 0.01, segments: [], recording: metadata)
        try await store.saveRealtimeSession(id: "old-text", modelID: "fixture", durationSeconds: 1, segments: [RealtimeTranscriptSegment(id: "old-text-0", startSeconds: 0, endSeconds: 1, text: "retained text", language: "English")])
        let interrupted = try await store.loadRealtimeSession(id: "interrupted")
        let legacy = try await store.loadRealtimeSession(id: "old-text")
        XCTAssertEqual(interrupted?.summary.recording?.conversionState, .captured)
        XCTAssertNotNil(interrupted?.summary.recording?.conversionError)
        XCTAssertNil(legacy?.summary.recording)
        XCTAssertEqual(legacy?.segments.map(\.text), ["retained text"])
    }
}

private func temporaryRecordingRoot() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "multi-asr-recording-tests", directoryHint: .isDirectory).appending(path: UUID().uuidString, directoryHint: .isDirectory)
}

private func makeRecordingBuffer(format: AVAudioFormat, frames: AVAudioFrameCount, value: Float) throws -> AVAudioPCMBuffer {
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    buffer.frameLength = frames
    let channels = try XCTUnwrap(buffer.floatChannelData)
    for channel in 0..<Int(format.channelCount) {
        for frame in 0..<Int(frames) { channels[channel][frame] = value }
    }
    return buffer
}

/// No audio engine, permissions or model loading: captures a few synthetic PCM frames.
private final class SyntheticMicrophoneCapture: MicrophoneCapturing, @unchecked Sendable {
    var onPCM16: (@Sendable (Data) -> Void)?
    var onError: (@Sendable (Error) -> Void)?
    private var writer: RealtimeRecordingWriter?
    private var result: RealtimeRecordingCaptureResult?
    private(set) var didDrain = false
    private(set) var resumeCount = 0

    func requestPermission() async -> Bool { true }
    func start(recordingURL: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        writer = try RealtimeRecordingWriter(url: recordingURL, format: format)
        try writer?.append(makeRecordingBuffer(format: format, frames: 480, value: 0.25))
        result = nil
    }
    func pause() {}
    func resume() throws { resumeCount += 1 }
    func stop() {}
    func waitUntilDrained() async { didDrain = true }
    func finishRecording() async -> RealtimeRecordingCaptureResult? {
        // A small asynchronous boundary exercises stop ordering without real work.
        await Task.yield()
        if let writer {
            result = writer.finish()
            self.writer = nil
            onPCM16?(Data([0, 0]))
        }
        return result
    }
}

private actor RecordingArchiveRetryFixture {
    let store: TranscriptStore
    private var fails = true
    init(store: TranscriptStore) { self.store = store }
    func permitSave() { fails = false }
    func save(_ snapshot: RealtimeArchiveSnapshot) async throws {
        if fails { throw TranscriptStoreError.database("fixture archive write failed") }
        try await store.saveRealtimeSession(id: snapshot.id, modelID: snapshot.modelID, durationSeconds: snapshot.durationSeconds, segments: snapshot.segments, recording: snapshot.recording)
    }
}

@MainActor
final class RealtimeRecordingLifecycleTests: XCTestCase {
    func testTerminationTimeoutReturnsWithoutReleasingModelLockOrAbandoningArchive() async throws {
        let fixture = try RecordingBackendFixture(emitSegment: true, stopDelay: 0.5)
        let coordinator = ModelTaskCoordinator()
        let store = try TranscriptStore(databaseURL: fixture.root.appending(path: "transcripts.sqlite3"))
        let preferences = AppPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: "termination-timeout-\(UUID().uuidString)")))
        preferences.realtimeRecordingFormat = "wav"
        let viewModel = RealtimeViewModel(backend: fixture.client, store: store, capture: SyntheticMicrophoneCapture(), modelTasks: coordinator, preferences: preferences, recordingDirectory: fixture.root.appending(path: "Recordings"), terminationTimeoutSeconds: 0.03)
        viewModel.models = [verifiedPolicyTestModel()]
        viewModel.start()
        try await waitForRecording { viewModel.state == .listening && viewModel.segments.count == 1 }
        let started = ContinuousClock.now
        let allowed = await viewModel.prepareForTermination()
        XCTAssertFalse(allowed)
        XCTAssertLessThan(started.duration(to: ContinuousClock.now), .seconds(1))
        XCTAssertFalse(viewModel.isPreparingToTerminate)
        XCTAssertEqual(coordinator.activeTask, .realtime)
        XCTAssertFalse(viewModel.canStart)
        XCTAssertTrue(viewModel.errorMessage?.contains("仍在收尾") == true)
        try await waitForRecording { coordinator.isIdle }
        let saved = try await store.loadRealtimeSession(id: "recording-fixture")
        XCTAssertEqual(saved?.segments.first?.text, "fixture confirmed text")
        XCTAssertEqual(saved?.summary.recording?.frameCount, 480)
        XCTAssertFalse(viewModel.hasPendingArchive)
        let retriedQuit = await viewModel.prepareForTermination()
        XCTAssertTrue(retriedQuit)
    }

    func testConversionTimeoutRetainsLockUntilCanceledProcessActuallyExits() async throws {
        let fixture = try RecordingBackendFixture(conversionDelay: 0.5)
        let coordinator = ModelTaskCoordinator()
        let store = try TranscriptStore(databaseURL: fixture.root.appending(path: "transcripts.sqlite3"))
        let master = fixture.root.appending(path: "Recordings/session/master.wav")
        try FileManager.default.createDirectory(at: master.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("keep master".utf8).write(to: master)
        let metadata = RealtimeRecordingMetadata(masterPath: master.path, exportPath: nil, requestedFormat: "m4a", conversionState: .captured, conversionError: nil, sampleRate: 48_000, channelCount: 2, frameCount: 480)
        try await store.saveRealtimeSession(id: "timeout-convert", modelID: "fixture", durationSeconds: 0.01, segments: [], recording: metadata)
        let viewModel = RealtimeViewModel(backend: fixture.client, store: store, capture: SyntheticMicrophoneCapture(), modelTasks: coordinator, recordingDirectory: fixture.root.appending(path: "Recordings"), terminationTimeoutSeconds: 0.03)
        viewModel.convertRecording(sessionID: "timeout-convert", format: "m4a")
        try await waitForRecording { FileManager.default.fileExists(atPath: fixture.root.appending(path: "conversion-ready").path) }
        let allowed = await viewModel.prepareForTermination()
        XCTAssertFalse(allowed)
        XCTAssertEqual(coordinator.activeTask, .recordingConversion)
        XCTAssertFalse(viewModel.isPreparingToTerminate)
        XCTAssertTrue(FileManager.default.fileExists(atPath: master.path))
        try await waitForRecording { coordinator.isIdle }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.root.appending(path: "conversion-exited").path))
        let saved = try await store.loadRealtimeSession(id: "timeout-convert")
        XCTAssertEqual(saved?.summary.recording?.conversionState, .failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: master.path))
    }

    func testFailedArchiveRetainsSnapshotAndBlocksReplacementUntilRetrySucceeds() async throws {
        let fixture = try RecordingBackendFixture(emitSegment: true)
        let coordinator = ModelTaskCoordinator()
        let store = try TranscriptStore(databaseURL: fixture.root.appending(path: "transcripts.sqlite3"))
        let archive = RecordingArchiveRetryFixture(store: store)
        let preferences = AppPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: "archive-retry-\(UUID().uuidString)")))
        preferences.realtimeRecordingFormat = "wav"
        let viewModel = RealtimeViewModel(backend: fixture.client, store: store, capture: SyntheticMicrophoneCapture(), modelTasks: coordinator, preferences: preferences, recordingDirectory: fixture.root.appending(path: "Recordings"), archiveSession: { try await archive.save($0) })
        viewModel.models = [verifiedPolicyTestModel()]
        viewModel.start()
        try await waitForRecording { viewModel.state == .listening && viewModel.segments.count == 1 }
        viewModel.stop()
        try await waitForRecording { coordinator.isIdle && viewModel.hasPendingArchive }
        XCTAssertFalse(viewModel.canStart)
        XCTAssertEqual(viewModel.pendingArchive?.segments.first?.text, "fixture confirmed text")
        let path = try XCTUnwrap(viewModel.pendingArchive?.recording?.masterPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        viewModel.dismissError()
        viewModel.clearTranscript()
        viewModel.start()
        viewModel.loadHistory(RealtimeSessionSummary(id: "older", createdAt: Date(), modelID: "old", durationSeconds: 1, segmentCount: 0, preview: "old"))
        XCTAssertEqual(viewModel.segments.first?.text, "fixture confirmed text")
        let blockedQuit = await viewModel.prepareForTermination()
        XCTAssertFalse(blockedQuit)
        XCTAssertTrue(viewModel.hasPendingArchive)
        await archive.permitSave()
        let retried = await viewModel.retryPendingArchive()
        XCTAssertTrue(retried)
        XCTAssertFalse(viewModel.hasPendingArchive)
        XCTAssertTrue(viewModel.canStart)
        let saved = try await store.loadRealtimeSession(id: "recording-fixture")
        XCTAssertEqual(saved?.segments.first?.text, "fixture confirmed text")
        XCTAssertEqual(saved?.summary.recording?.masterPath, path)
    }

    func testTerminationStopsCaptureAndArchivesBeforeAllowingExitWithoutStartingConversion() async throws {
        let fixture = try RecordingBackendFixture(emitSegment: true)
        let coordinator = ModelTaskCoordinator()
        let store = try TranscriptStore(databaseURL: fixture.root.appending(path: "transcripts.sqlite3"))
        let preferences = AppPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: "termination-recording-\(UUID().uuidString)")))
        preferences.realtimeRecordingFormat = "m4a"
        let viewModel = RealtimeViewModel(backend: fixture.client, store: store, capture: SyntheticMicrophoneCapture(), modelTasks: coordinator, preferences: preferences, recordingDirectory: fixture.root.appending(path: "Recordings"))
        viewModel.models = [verifiedPolicyTestModel()]
        viewModel.start()
        try await waitForRecording { viewModel.state == .listening && viewModel.segments.count == 1 }
        let allowed = await viewModel.prepareForTermination()
        XCTAssertTrue(allowed)
        XCTAssertTrue(coordinator.isIdle)
        XCTAssertEqual(viewModel.state, .stopped)
        XCTAssertFalse(viewModel.hasPendingArchive)
        let saved = try await store.loadRealtimeSession(id: "recording-fixture")
        XCTAssertEqual(saved?.segments.first?.text, "fixture confirmed text")
        XCTAssertEqual(saved?.summary.recording?.frameCount, 480)
        XCTAssertEqual(saved?.summary.recording?.conversionState, .captured)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appending(path: "conversion-exited").path))
    }

    func testTerminationArchiveFailureCancelsExitAndKeepsMicrophoneMaster() async throws {
        let fixture = try RecordingBackendFixture(emitSegment: true)
        let coordinator = ModelTaskCoordinator()
        let store = try TranscriptStore(databaseURL: fixture.root.appending(path: "transcripts.sqlite3"))
        let preferences = AppPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: "termination-failure-\(UUID().uuidString)")))
        preferences.realtimeRecordingFormat = "wav"
        let viewModel = RealtimeViewModel(backend: fixture.client, store: store, capture: SyntheticMicrophoneCapture(), modelTasks: coordinator, preferences: preferences, recordingDirectory: fixture.root.appending(path: "Recordings"), archiveSession: { _ in throw TranscriptStoreError.database("fixture archive write failed") })
        viewModel.models = [verifiedPolicyTestModel()]
        viewModel.start()
        try await waitForRecording { viewModel.state == .listening && viewModel.segments.count == 1 }
        let allowed = await viewModel.prepareForTermination()
        XCTAssertFalse(allowed)
        XCTAssertTrue(coordinator.isIdle)
        XCTAssertTrue(viewModel.hasPendingArchive)
        XCTAssertEqual(viewModel.segments.first?.text, "fixture confirmed text")
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(viewModel.pendingArchive?.recording?.masterPath)))
        XCTAssertTrue(viewModel.errorMessage?.contains("已取消退出") == true)
    }

    func testStoppingPausedSessionResumesOnlyBackendBeforeSendingTail() async throws {
        let fixture = try RecordingBackendFixture()
        let capture = SyntheticMicrophoneCapture()
        let coordinator = ModelTaskCoordinator()
        let store = try TranscriptStore(databaseURL: fixture.root.appending(path: "transcripts.sqlite3"))
        let viewModel = RealtimeViewModel(backend: fixture.client, store: store, capture: capture, modelTasks: coordinator, recordingDirectory: fixture.root.appending(path: "Recordings"))
        viewModel.models = [verifiedPolicyTestModel()]
        viewModel.start()
        try await waitForRecording { viewModel.state == .listening }
        viewModel.pause()
        try await waitForRecording { capture.didDrain && (try? String(contentsOf: fixture.root.appending(path: "commands"), encoding: .utf8)) == "realtime.pause\n" }
        viewModel.stop()
        try await waitForRecording { coordinator.isIdle }
        XCTAssertEqual(try String(contentsOf: fixture.root.appending(path: "commands"), encoding: .utf8), "realtime.pause\nrealtime.resume\naudio.append\nrealtime.stop\n")
        XCTAssertEqual(capture.resumeCount, 0)
        let stored = try await store.loadRealtimeSession(id: "recording-fixture")
        XCTAssertEqual(stored?.summary.recording?.frameCount, 480)
        XCTAssertEqual(viewModel.state, .stopped)
    }

    func testPauseDrainsAcceptedAudioAndResumeKeepsOneContinuousMaster() async throws {
        let fixture = try RecordingBackendFixture()
        let capture = SyntheticMicrophoneCapture()
        let coordinator = ModelTaskCoordinator()
        let store = try TranscriptStore(databaseURL: fixture.root.appending(path: "transcripts.sqlite3"))
        let viewModel = RealtimeViewModel(backend: fixture.client, store: store, capture: capture, modelTasks: coordinator, recordingDirectory: fixture.root.appending(path: "Recordings"))
        viewModel.models = [verifiedPolicyTestModel()]
        viewModel.start()
        try await waitForRecording { viewModel.state == .listening }
        viewModel.pause()
        viewModel.resume()
        try await waitForRecording { capture.didDrain && viewModel.state == .listening }
        viewModel.stop()
        try await waitForRecording { coordinator.isIdle }
        XCTAssertEqual(try String(contentsOf: fixture.root.appending(path: "commands"), encoding: .utf8), "realtime.pause\nrealtime.resume\naudio.append\nrealtime.stop\n")
        let stored = try await store.loadRealtimeSession(id: "recording-fixture")
        XCTAssertEqual(stored?.summary.recording?.frameCount, 480)
    }

    func testCanceledSessionArchivesAudioWithoutStartingTargetConversion() async throws {
        let fixture = try RecordingBackendFixture()
        let coordinator = ModelTaskCoordinator()
        let store = try TranscriptStore(databaseURL: fixture.root.appending(path: "transcripts.sqlite3"))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "multi-asr-recording-\(UUID().uuidString)"))
        let preferences = AppPreferences(defaults: defaults)
        preferences.realtimeRecordingFormat = "m4a"
        let viewModel = RealtimeViewModel(backend: fixture.client, store: store, capture: SyntheticMicrophoneCapture(), modelTasks: coordinator, preferences: preferences, recordingDirectory: fixture.root.appending(path: "Recordings"))
        viewModel.models = [verifiedPolicyTestModel()]
        viewModel.start()
        try await waitForRecording { viewModel.state == .listening }
        viewModel.cancel()
        try await waitForRecording { coordinator.isIdle }
        let stored = try await store.loadRealtimeSession(id: "recording-fixture")
        let recording = try XCTUnwrap(stored?.summary.recording)
        XCTAssertEqual(recording.conversionState, .captured)
        XCTAssertEqual(recording.frameCount, 480)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recording.masterPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appending(path: "conversion-exited").path))
        XCTAssertEqual(viewModel.state, .stopped)
    }

    func testStopArchivesAudioWithoutTextAndSendsPendingAudioBeforeStop() async throws {
        let fixture = try RecordingBackendFixture()
        let capture = SyntheticMicrophoneCapture()
        let coordinator = ModelTaskCoordinator()
        let store = try TranscriptStore(databaseURL: fixture.root.appending(path: "transcripts.sqlite3"))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "multi-asr-recording-\(UUID().uuidString)"))
        let preferences = AppPreferences(defaults: defaults)
        let viewModel = RealtimeViewModel(backend: fixture.client, store: store, capture: capture, modelTasks: coordinator, preferences: preferences, recordingDirectory: fixture.root.appending(path: "Recordings"))
        viewModel.models = [verifiedPolicyTestModel()]
        viewModel.start()
        try await waitForRecording { viewModel.state == .listening }
        preferences.realtimeRecordingFormat = "m4a"
        preferences.realtimeKeepRecordingMaster = false
        viewModel.stop()
        try await waitForRecording { coordinator.isIdle }
        let stored = try await store.loadRealtimeSession(id: "recording-fixture")
        let recording = try XCTUnwrap(stored?.summary.recording)
        XCTAssertEqual(stored?.summary.segmentCount, 0)
        XCTAssertEqual(recording.requestedFormat, "wav")
        XCTAssertEqual(recording.exportPath, recording.masterPath)
        XCTAssertEqual(recording.conversionState, .completed)
        XCTAssertEqual(recording.sampleRate, 48_000)
        XCTAssertEqual(recording.channelCount, 2)
        XCTAssertEqual(recording.frameCount, 480)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recording.masterPath))
        XCTAssertEqual(try String(contentsOf: fixture.root.appending(path: "commands"), encoding: .utf8), "audio.append\nrealtime.stop\n")
    }

    func testFailedConversionRetainsMasterAndSuccessfulConversionDeprecatesOnlyAfterExit() async throws {
        let fixture = try RecordingBackendFixture()
        let coordinator = ModelTaskCoordinator()
        let store = try TranscriptStore(databaseURL: fixture.root.appending(path: "transcripts.sqlite3"))
        let source = fixture.root.appending(path: "Recordings/session/master.wav")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data("fixture audio".utf8)
        try original.write(to: source)
        let metadata = RealtimeRecordingMetadata(masterPath: source.path, exportPath: nil, requestedFormat: "m4a", conversionState: .captured, conversionError: nil, sampleRate: 48_000, channelCount: 2, frameCount: 480)
        try await store.saveRealtimeSession(id: "convert-fixture", modelID: "fixture", durationSeconds: 0.01, segments: [], recording: metadata)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "multi-asr-recording-\(UUID().uuidString)"))
        let preferences = AppPreferences(defaults: defaults)
        preferences.realtimeKeepRecordingMaster = false
        let viewModel = RealtimeViewModel(backend: fixture.client, store: store, capture: SyntheticMicrophoneCapture(), modelTasks: coordinator, preferences: preferences, recordingDirectory: fixture.root.appending(path: "Recordings"))
        viewModel.convertRecording(sessionID: "convert-fixture", format: "flac")
        try await waitForRecording { viewModel.history.first?.recording?.conversionState == .failed && coordinator.isIdle }
        XCTAssertEqual(try Data(contentsOf: source), original)
        viewModel.convertRecording(sessionID: "convert-fixture", format: "m4a")
        try await waitForRecording { viewModel.history.first?.recording?.conversionState == .completed && coordinator.isIdle }
        let converted = try XCTUnwrap(viewModel.history.first?.recording)
        XCTAssertTrue(converted.masterPath.contains("/__deprecated/"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: converted.masterPath)), original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(converted.exportPath)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.root.appending(path: "conversion-exited").path))
    }

    func testCanceledConversionWaitsForExitAndRetainsMaster() async throws {
        let fixture = try RecordingBackendFixture(conversionDelay: 2)
        let coordinator = ModelTaskCoordinator()
        let store = try TranscriptStore(databaseURL: fixture.root.appending(path: "transcripts.sqlite3"))
        let source = fixture.root.appending(path: "Recordings/session/master.wav")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture audio".utf8).write(to: source)
        let metadata = RealtimeRecordingMetadata(masterPath: source.path, exportPath: nil, requestedFormat: "m4a", conversionState: .captured, conversionError: nil, sampleRate: 48_000, channelCount: 2, frameCount: 480)
        try await store.saveRealtimeSession(id: "cancel-convert", modelID: "fixture", durationSeconds: 0.01, segments: [], recording: metadata)
        let viewModel = RealtimeViewModel(backend: fixture.client, store: store, capture: SyntheticMicrophoneCapture(), modelTasks: coordinator, recordingDirectory: fixture.root.appending(path: "Recordings"))
        viewModel.convertRecording(sessionID: "cancel-convert", format: "m4a")
        try await waitForRecording { FileManager.default.fileExists(atPath: fixture.root.appending(path: "conversion-ready").path) }
        viewModel.cancelRecordingConversion()
        XCTAssertEqual(coordinator.activeTask, .recordingConversion)
        XCTAssertFalse(viewModel.canStart)
        try await waitForRecording { coordinator.isIdle }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.root.appending(path: "conversion-exited").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        let stored = try await store.loadRealtimeSession(id: "cancel-convert")
        XCTAssertEqual(stored?.summary.recording?.conversionState, .failed)
        XCTAssertTrue(stored?.summary.recording?.conversionError?.contains("取消") ?? false)
    }

    private func waitForRecording(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !condition() {
            guard Date() < deadline else { throw RecordingTestError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private enum RecordingTestError: Error { case timedOut }

private struct RecordingBackendFixture {
    let root: URL
    let client: BackendClient

    init(conversionDelay: Double = 0, emitSegment: Bool = false, stopDelay: Double = 0) throws {
        root = temporaryRecordingRoot()
        let package = root.appending(path: "src/multi_asr_backend", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data().write(to: package.appending(path: "__init__.py"))
        var script = #"""
        import json
        import signal
        import sys
        import time
        from pathlib import Path

        root = Path(__file__).resolve().parents[2]
        args = sys.argv[1:]
        if args[0] == 'recording.convert':
            def cancel(_signal, _frame):
                time.sleep(0.2)
                (root / 'conversion-exited').write_text('canceled')
                raise SystemExit(130)
            signal.signal(signal.SIGTERM, cancel)
            format = args[args.index('--format') + 1]
            output = Path(args[args.index('--output') + 1])
            if format == 'flac':
                print(json.dumps({'event': 'recording.convert.error', 'error': {'message': 'fixture conversion failure'}}), flush=True)
                raise SystemExit(1)
            output.write_bytes(b'converted fixture')
            print(json.dumps({'event': 'recording.convert.result', 'path': str(output), 'format': format}), flush=True)
            (root / 'conversion-ready').write_text('ready')
            time.sleep(CONVERSION_DELAY)
            (root / 'conversion-exited').write_text('done')
        else:
            print(json.dumps({'event': 'realtime.started', 'sessionId': 'recording-fixture'}), flush=True)
            if EMIT_SEGMENT:
                print(json.dumps({'event': 'realtime.segment', 'segmentIndex': 0, 'startSeconds': 0, 'endSeconds': 0.01, 'audioSeconds': 0.01, 'text': 'fixture confirmed text', 'language': 'English'}), flush=True)
            with (root / 'commands').open('w') as commands:
                for line in sys.stdin:
                    command = json.loads(line)['command']
                    commands.write(command + '\n')
                    commands.flush()
                    if command == 'realtime.stop':
                        time.sleep(STOP_DELAY)
                        print(json.dumps({'event': 'realtime.complete', 'audioSeconds': 0.01}), flush=True)
                        break
        """#
        script = script.replacingOccurrences(of: "CONVERSION_DELAY", with: String(conversionDelay))
        script = script.replacingOccurrences(of: "EMIT_SEGMENT", with: emitSegment ? "True" : "False")
        script = script.replacingOccurrences(of: "STOP_DELAY", with: String(stopDelay))
        try Data(script.utf8).write(to: package.appending(path: "__main__.py"))
        let projectRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        client = BackendClient(configuration: BackendConfiguration(projectRoot: root, pythonURL: projectRoot.appending(path: "backend/.venv/bin/python"), pythonPath: root.appending(path: "src").path))
    }
}
