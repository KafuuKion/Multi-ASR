@preconcurrency import AVFoundation
import Foundation
import XCTest
@testable import MultiASRApp

private actor PlaybackConversionRecorder {
    private(set) var requests: [PlaybackPreparationRequest] = []
    private(set) var wasCanceled = false

    func convert(_ request: PlaybackPreparationRequest, to output: URL) throws {
        requests.append(request)
        var header = Data(repeating: 0, count: 44)
        header.replaceSubrange(0..<4, with: Data("RIFF".utf8))
        header.replaceSubrange(8..<12, with: Data("WAVE".utf8))
        try header.write(to: output)
    }

    func prepare(_ request: PlaybackPreparationRequest, output: URL) -> URL {
        requests.append(request)
        return output
    }

    func waitUntilCanceled(_ request: PlaybackPreparationRequest, output: URL) async throws -> URL {
        requests.append(request)
        do {
            try await Task.sleep(for: .seconds(10))
        } catch {
            wasCanceled = true
            throw error
        }
        return output
    }
}

@MainActor
private final class PlaybackAssetLoadGate {
    private(set) var continuation: CheckedContinuation<PlaybackAssetLoadResult, Never>?

    func wait() async -> PlaybackAssetLoadResult {
        await withCheckedContinuation { continuation = $0 }
    }

    func resume(_ value: PlaybackAssetLoadResult) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

@MainActor
final class PlaybackPreparationTests: XCTestCase {
    func testGlobalAudioIndexMapsByOrdinalRatherThanTrackID() throws {
        let request = PlaybackLoadRequest(
            sourceURL: URL(fileURLWithPath: "/fixture/movie.mkv"),
            audioStreamIndex: 17,
            audioTrackOrdinal: 1,
            expectedAudioTrackCount: 2
        )
        XCTAssertEqual(try PlaybackTrackSelection.nativeOrdinal(request: request, nativeAudioTrackCount: 2), 1)
    }

    func testMultipleAudioTracksRequireExplicitSelection() {
        let request = PlaybackLoadRequest(
            sourceURL: URL(fileURLWithPath: "/fixture/movie.mkv"),
            audioStreamIndex: nil,
            audioTrackOrdinal: nil,
            expectedAudioTrackCount: 2
        )
        XCTAssertThrowsError(try PlaybackTrackSelection.nativeOrdinal(request: request, nativeAudioTrackCount: 2)) { error in
            guard case PlaybackAssetError.audioSelectionRequired = error else {
                return XCTFail("Expected an explicit selection error")
            }
        }
    }

    func testPartialNativeAudioTrackListRequiresBackendMapping() {
        let request = PlaybackLoadRequest(
            sourceURL: URL(fileURLWithPath: "/fixture/movie.mkv"),
            audioStreamIndex: 8,
            audioTrackOrdinal: 0,
            expectedAudioTrackCount: 2
        )
        XCTAssertThrowsError(try PlaybackTrackSelection.nativeOrdinal(request: request, nativeAudioTrackCount: 1)) { error in
            guard case PlaybackAssetError.nativeTrackMappingUnavailable = error else {
                return XCTFail("A partial native track list cannot safely map the selected stream")
            }
        }
    }

    func testNativePlaybackPreservesVideoWithoutPreparingAudio() async throws {
        let playback = PlaybackController(
            assetLoader: { _ in Self.asset(duration: 30, video: true, playable: true) },
            audioPreparer: { _ in throw PlaybackPreparationError.failed("unexpected conversion") },
            installsPlayerItems: false
        )
        playback.load(URL(fileURLWithPath: "/fixture/native.mov"))
        try await waitUntil { playback.canPlay }
        XCTAssertTrue(playback.hasVideo)
        XCTAssertFalse(playback.usesAudioFallback)
        XCTAssertEqual(playback.durationSeconds, 30)
        XCTAssertNil(playback.errorMessage)
    }

    func testAudioFallbackUsesGlobalStreamIndexAndKeepsOriginalDuration() async throws {
        let source = URL(fileURLWithPath: "/fixture/unsupported.mkv")
        let cached = URL(fileURLWithPath: "/fixture/prepared.wav")
        let recorder = PlaybackConversionRecorder()
        let playback = PlaybackController(
            assetLoader: { request in
                Self.asset(duration: request.sourceURL == source ? 30 : 29, video: request.sourceURL == source, playable: request.sourceURL != source)
            },
            audioPreparer: { request in await recorder.prepare(request, output: cached) },
            installsPlayerItems: false
        )
        playback.load(source, audioStreamIndex: 17, audioTrackOrdinal: 1, expectedAudioTrackCount: 2)
        try await waitUntil { playback.canPlay }
        let preparedRequests = await recorder.requests
        XCTAssertEqual(preparedRequests.map(\.audioStreamIndex), [17])
        XCTAssertTrue(playback.usesAudioFallback)
        XCTAssertFalse(playback.hasVideo)
        XCTAssertEqual(playback.durationSeconds, 30)
        XCTAssertNotNil(playback.fallbackNotice)
        XCTAssertNil(playback.errorMessage)
    }

    func testPreparationFailureIsVisibleAndDoesNotEnablePlayback() async throws {
        let playback = PlaybackController(
            assetLoader: { _ in Self.asset(duration: 30, video: true, playable: false) },
            audioPreparer: { _ in throw PlaybackPreparationError.failed("fixture preparation failure") },
            installsPlayerItems: false
        )
        playback.load(URL(fileURLWithPath: "/fixture/unsupported.mkv"))
        try await waitUntil { !playback.isPreparing }
        XCTAssertFalse(playback.canPlay)
        XCTAssertFalse(playback.hasVideo)
        XCTAssertEqual(playback.playbackStatus, "播放不可用")
        XCTAssertTrue(playback.errorMessage?.contains("fixture preparation failure") == true)
    }

    func testOldAssetResultCannotReplaceNewMediaOrTriggerFallback() async throws {
        let gate = PlaybackAssetLoadGate()
        let first = URL(fileURLWithPath: "/fixture/first.bin")
        let second = URL(fileURLWithPath: "/fixture/second.bin")
        let recorder = PlaybackConversionRecorder()
        let playback = PlaybackController(
            assetLoader: { request in
                if request.sourceURL == first { return await gate.wait() }
                return Self.asset(duration: 20, video: false, playable: true)
            },
            audioPreparer: { request in await recorder.prepare(request, output: first) },
            installsPlayerItems: false
        )
        playback.load(first)
        try await waitUntil { gate.continuation != nil }
        playback.load(second)
        try await waitUntil { playback.canPlay }
        gate.resume(Self.asset(duration: 90, video: true, playable: false))
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(playback.durationSeconds, 20)
        XCTAssertFalse(playback.hasVideo)
        let requests = await recorder.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testLoadingNewMediaCancelsOldAudioPreparation() async throws {
        let first = URL(fileURLWithPath: "/fixture/first.bin")
        let second = URL(fileURLWithPath: "/fixture/second.bin")
        let recorder = PlaybackConversionRecorder()
        let playback = PlaybackController(
            assetLoader: { request in
                Self.asset(duration: 20, video: false, playable: request.sourceURL != first)
            },
            audioPreparer: { request in try await recorder.waitUntilCanceled(request, output: first) },
            installsPlayerItems: false
        )
        playback.load(first)
        try await waitUntil { await recorder.requests.count == 1 }
        playback.load(second)
        try await waitUntil { playback.canPlay && !playback.usesAudioFallback }
        try await waitUntil { await recorder.wasCanceled }
        XCTAssertNil(playback.errorMessage)
        XCTAssertEqual(playback.durationSeconds, 20)
    }

    func testResetCancelsPreparationAndRepeatedLoadDoesNotRestartIt() async throws {
        let source = URL(fileURLWithPath: "/fixture/first.bin")
        let recorder = PlaybackConversionRecorder()
        let playback = PlaybackController(
            assetLoader: { _ in Self.asset(duration: 20, video: false, playable: false) },
            audioPreparer: { request in try await recorder.waitUntilCanceled(request, output: source) },
            installsPlayerItems: false
        )
        playback.load(source)
        try await waitUntil { await recorder.requests.count == 1 }
        playback.load(source)
        playback.reset()
        try await waitUntil { await recorder.wasCanceled }
        let requests = await recorder.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertFalse(playback.isPreparing)
        XCTAssertFalse(playback.canPlay)
        XCTAssertEqual(playback.durationSeconds, 0)
        XCTAssertEqual(playback.playbackStatus, "尚未载入媒体")
        XCTAssertNil(playback.errorMessage)
    }

    func testCompatibilityPreparationCannotOverlapModelTaskAndCanBeRetried() async throws {
        let coordinator = ModelTaskCoordinator()
        XCTAssertTrue(coordinator.acquire(.realtime))
        let source = URL(fileURLWithPath: "/fixture/unsupported.bin")
        let output = URL(fileURLWithPath: "/fixture/prepared.wav")
        let recorder = PlaybackConversionRecorder()
        let playback = PlaybackController(
            assetLoader: { request in Self.asset(duration: 20, video: false, playable: request.sourceURL == output) },
            audioPreparer: { request in await recorder.prepare(request, output: output) },
            installsPlayerItems: false,
            modelTasks: coordinator
        )
        playback.load(source)
        try await waitUntil { !playback.isPreparing }
        let blockedRequests = await recorder.requests
        XCTAssertTrue(blockedRequests.isEmpty)
        XCTAssertEqual(coordinator.activeTask, .realtime)
        XCTAssertTrue(playback.errorMessage?.contains("后台任务") == true)
        coordinator.release(.realtime)
        playback.load(source)
        try await waitUntil { playback.canPlay }
        XCTAssertTrue(coordinator.isIdle)
        XCTAssertTrue(playback.usesAudioFallback)
    }

    func testCanceledPreparationReleasesTaskSlotOnlyAfterPreparerUnwinds() async throws {
        let coordinator = ModelTaskCoordinator()
        let source = URL(fileURLWithPath: "/fixture/unsupported.bin")
        let recorder = PlaybackConversionRecorder()
        let playback = PlaybackController(
            assetLoader: { _ in Self.asset(duration: 20, video: false, playable: false) },
            audioPreparer: { request in try await recorder.waitUntilCanceled(request, output: source) },
            installsPlayerItems: false,
            modelTasks: coordinator
        )
        playback.load(source)
        try await waitUntil { await recorder.requests.count == 1 }
        XCTAssertEqual(coordinator.activeTask, .playbackPreparation)
        XCTAssertFalse(coordinator.acquire(.fileTranscription))
        playback.reset()
        XCTAssertEqual(coordinator.activeTask, .playbackPreparation)
        try await waitUntil { coordinator.isIdle }
        let canceled = await recorder.wasCanceled
        XCTAssertTrue(canceled)
    }

    func testCacheReusesMatchingSourceAndSeparatesSelectedStreams() async throws {
        let root = try makeTemporaryDirectory()
        let source = root.appending(path: "source.bin")
        try Data("source".utf8).write(to: source)
        let recorder = PlaybackConversionRecorder()
        let service = PlaybackPreparationService(
            cacheDirectory: root.appending(path: "cache"),
            converter: { request, output in try await recorder.convert(request, to: output) }
        )
        let request = PlaybackPreparationRequest(sourceURL: source, audioStreamIndex: 2)
        let first = try await service.prepare(request)
        let second = try await service.prepare(request)
        XCTAssertEqual(first, second)
        let otherStream = try await service.prepare(PlaybackPreparationRequest(sourceURL: source, audioStreamIndex: 5))
        XCTAssertNotEqual(first, otherStream)
        let requests = await recorder.requests
        XCTAssertEqual(requests.map(\.audioStreamIndex), [2, 5])
    }

    func testChangedSourceAndDamagedOutputInvalidateCacheMetadata() async throws {
        let root = try makeTemporaryDirectory()
        let source = root.appending(path: "source.bin")
        try Data("source".utf8).write(to: source)
        let recorder = PlaybackConversionRecorder()
        let service = PlaybackPreparationService(
            cacheDirectory: root.appending(path: "cache"),
            converter: { request, output in try await recorder.convert(request, to: output) }
        )
        let request = PlaybackPreparationRequest(sourceURL: source, audioStreamIndex: 2)
        let first = try await service.prepare(request)
        try Data(repeating: 0, count: 44).write(to: first)
        let repaired = try await service.prepare(request)
        XCTAssertNotEqual(first, repaired)
        try Data("changed-source".utf8).write(to: source)
        let changed = try await service.prepare(request)
        XCTAssertNotEqual(repaired, changed)
        let requests = await recorder.requests
        XCTAssertEqual(requests.count, 3)
    }

    func testCacheBudgetRejectsNewConversionWithoutRemovingExistingOrActiveOutput() async throws {
        let root = try makeTemporaryDirectory()
        let source = root.appending(path: "source.bin")
        let cache = root.appending(path: "cache")
        try Data("source".utf8).write(to: source)
        let recorder = PlaybackConversionRecorder()
        let service = PlaybackPreparationService(cacheDirectory: cache, maximumFileBytes: 65_536, cacheBudgetBytes: 100_000, converter: { request, output in try await recorder.convert(request, to: output) })
        let request = PlaybackPreparationRequest(sourceURL: source, audioStreamIndex: 2)
        let active = try await service.prepare(request)
        let orphan = cache.appending(path: "existing-orphan.wav")
        try Data(repeating: 0, count: 80_000).write(to: orphan)
        let cached = try await service.prepare(request)
        XCTAssertEqual(active, cached)
        do {
            _ = try await service.prepare(PlaybackPreparationRequest(sourceURL: source, audioStreamIndex: 5))
            XCTFail("A new conversion must not exceed the cache budget")
        } catch let error as PlaybackPreparationError {
            XCTAssertTrue(error.localizedDescription.contains(cache.path))
        }
        let requests = await recorder.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: active.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
    }

    func testCanceledUnpublishedConversionRemovesOnlyItsOwnNewOutput() async throws {
        let root = try makeTemporaryDirectory()
        let source = root.appending(path: "source.bin")
        let cache = root.appending(path: "cache")
        try Data("source".utf8).write(to: source)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let existing = cache.appending(path: "already-playing.wav")
        try Data("keep existing media".utf8).write(to: existing)
        let service = PlaybackPreparationService(cacheDirectory: cache, converter: { _, output in
            try Data(repeating: 0, count: 128).write(to: output)
            throw CancellationError()
        })
        do {
            _ = try await service.prepare(PlaybackPreparationRequest(sourceURL: source, audioStreamIndex: 2))
            XCTFail("The canceled conversion must not publish")
        } catch is CancellationError {
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: cache.path)
        XCTAssertEqual(names, [existing.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep existing media".utf8))
    }

    func testOversizedOutputIsRemovedBeforeMetadataPublication() async throws {
        let root = try makeTemporaryDirectory()
        let source = root.appending(path: "source.bin")
        let cache = root.appending(path: "cache")
        try Data("source".utf8).write(to: source)
        let service = PlaybackPreparationService(cacheDirectory: cache, maximumFileBytes: 65_536, converter: { _, output in
            var data = Data(repeating: 0, count: 65_537)
            data.replaceSubrange(0..<4, with: Data("RIFF".utf8))
            data.replaceSubrange(8..<12, with: Data("WAVE".utf8))
            try data.write(to: output)
        })
        do {
            _ = try await service.prepare(PlaybackPreparationRequest(sourceURL: source, audioStreamIndex: 2))
            XCTFail("An oversized output must not publish")
        } catch let error as PlaybackPreparationError {
            XCTAssertTrue(error.localizedDescription.contains("512MiB"))
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: cache.path).isEmpty)
    }

    func testCapacityUsesFileMetadataAndIncludesAbandonedNestedFiles() async throws {
        let root = try makeTemporaryDirectory()
        let cache = root.appending(path: "cache")
        let nested = cache.appending(path: ".abandoned-stage")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 128).write(to: nested.appending(path: "unpublished.wav"))
        let outside = root.appending(path: "outside-model.bin")
        try Data(repeating: 0, count: 256).write(to: outside)
        try FileManager.default.createSymbolicLink(at: cache.appending(path: "unrelated-model"), withDestinationURL: outside)
        let service = PlaybackPreparationService(cacheDirectory: cache)
        let used = try await service.cacheUsageBytes()
        XCTAssertEqual(used, 128)
    }

    private static func asset(duration: Double, video: Bool, playable: Bool) -> PlaybackAssetLoadResult {
        PlaybackAssetLoadResult(asset: AVMutableComposition(), durationSeconds: duration, hasVideo: video, isPlayable: playable)
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-playback-tests", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !(await condition()) {
            guard Date() < deadline else { throw WaitError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private enum WaitError: Error { case timedOut }
}
