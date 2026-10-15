@preconcurrency import AVFoundation
import Foundation

private final class PlaybackSecurityScopeLease: @unchecked Sendable {
    private let url: URL
    private let hasAccess: Bool

    init(_ url: URL) {
        self.url = url
        hasAccess = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if hasAccess { url.stopAccessingSecurityScopedResource() }
    }
}

@MainActor
final class PlaybackController: ObservableObject {
    typealias AssetLoader = @MainActor (PlaybackLoadRequest) async throws -> PlaybackAssetLoadResult
    typealias AudioPreparer = @Sendable (PlaybackPreparationRequest) async throws -> URL

    @Published private(set) var currentTimeSeconds = 0.0
    @Published private(set) var durationSeconds = 0.0
    @Published private(set) var isPlaying = false
    @Published private(set) var playbackRate = 1.0
    @Published private(set) var playbackStatus = "尚未载入媒体"
    @Published private(set) var errorMessage: String?
    @Published private(set) var isPreparing = false
    @Published private(set) var canPlay = false
    @Published private(set) var usesAudioFallback = false
    @Published private(set) var hasVideo = false

    var fallbackNotice: String? {
        usesAudioFallback ? "兼容播放仅保留所选音轨，不提供视频画面。" : nil
    }

    private let player = AVPlayer()
    var previewPlayer: AVPlayer { player }
    private var timeObserver: Any?
    private let assetLoader: AssetLoader
    private let audioPreparer: AudioPreparer
    private let installsPlayerItems: Bool
    private let modelTasks: ModelTaskCoordinator?
    private var securityScope: PlaybackSecurityScopeLease?
    private var loadTask: Task<Void, Never>?
    private var itemStatusObservation: NSKeyValueObservation?
    private var itemGeneration = 0
    private var loadGeneration = 0
    private var loadRequest: PlaybackLoadRequest?
    private var fallbackStarted = false
    private var seekGeneration = 0
    private var pendingSeekTarget: Double?

    init(
        assetLoader: AssetLoader? = nil,
        audioPreparer: AudioPreparer? = nil,
        installsPlayerItems: Bool = true,
        modelTasks: ModelTaskCoordinator? = nil
    ) {
        self.assetLoader = assetLoader ?? PlaybackAssetLoader.load
        self.audioPreparer = audioPreparer ?? { try await PlaybackPreparationService.shared.prepare($0) }
        self.installsPlayerItems = installsPlayerItems
        self.modelTasks = modelTasks
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1.0 / 30.0, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, player.currentItem != nil else { return }
                if pendingSeekTarget == nil {
                    currentTimeSeconds = Self.validSeconds(time.seconds)
                }
                isPlaying = player.rate != 0
            }
        }
    }

    func load(
        _ url: URL,
        audioStreamIndex: Int? = nil,
        audioTrackOrdinal: Int? = nil,
        expectedAudioTrackCount: Int? = nil
    ) {
        let request = PlaybackLoadRequest(
            sourceURL: url,
            audioStreamIndex: audioStreamIndex,
            audioTrackOrdinal: audioTrackOrdinal,
            expectedAudioTrackCount: expectedAudioTrackCount
        )
        if loadRequest == request, isPreparing || canPlay { return }
        loadTask?.cancel()
        itemStatusObservation = nil
        itemGeneration += 1
        player.pause()
        player.replaceCurrentItem(with: nil)
        loadGeneration += 1
        let generation = loadGeneration
        let scope = PlaybackSecurityScopeLease(url)
        securityScope = scope
        loadRequest = request
        fallbackStarted = false
        seekGeneration += 1
        pendingSeekTarget = nil
        currentTimeSeconds = 0
        durationSeconds = 0
        isPlaying = false
        canPlay = false
        hasVideo = false
        usesAudioFallback = false
        isPreparing = true
        errorMessage = nil
        playbackStatus = "正在检查播放兼容性"

        loadTask = Task { [weak self, scope] in
            defer { withExtendedLifetime(scope) {} }
            guard let self else { return }
            do {
                let result = try await assetLoader(request)
                guard generation == loadGeneration, !Task.isCancelled else { return }
                durationSeconds = Self.validSeconds(result.durationSeconds)
                if result.isPlayable {
                    hasVideo = result.hasVideo
                    install(result.asset, generation: generation)
                } else {
                    await prepareFallback(request, generation: generation)
                }
            } catch {
                guard generation == loadGeneration, !Task.isCancelled else { return }
                if let selectionError = error as? PlaybackAssetError, selectionError.requiresUserSelection {
                    failPlayback(error.localizedDescription, generation: generation)
                } else {
                    await prepareFallback(request, generation: generation)
                }
            }
        }
    }

    func reset() {
        loadTask?.cancel()
        loadTask = nil
        loadGeneration += 1
        itemGeneration += 1
        itemStatusObservation = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        securityScope = nil
        loadRequest = nil
        fallbackStarted = false
        seekGeneration += 1
        pendingSeekTarget = nil
        currentTimeSeconds = 0
        durationSeconds = 0
        isPlaying = false
        isPreparing = false
        canPlay = false
        hasVideo = false
        usesAudioFallback = false
        errorMessage = nil
        playbackStatus = "尚未载入媒体"
    }

    private func install(_ asset: AVAsset, generation: Int) {
        guard generation == loadGeneration else { return }
        guard installsPlayerItems else {
            markReady(generation: generation)
            return
        }
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .spectral
        itemGeneration += 1
        let observedItemGeneration = itemGeneration
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            let status = item.status
            let diagnostic = item.error?.localizedDescription ?? "系统播放器无法打开此媒体。"
            Task { @MainActor [weak self] in
                guard let self, generation == loadGeneration, observedItemGeneration == itemGeneration else { return }
                switch status {
                case .readyToPlay: markReady(generation: generation)
                case .failed:
                    if fallbackStarted {
                        failPlayback(diagnostic, generation: generation)
                    } else if let request = loadRequest, beginFallback(generation: generation) {
                        let scope = securityScope
                        loadTask = Task { [weak self, scope] in
                            defer { withExtendedLifetime(scope) {} }
                            await self?.completeFallback(request, generation: generation)
                        }
                    }
                default: break
                }
            }
        }
        player.replaceCurrentItem(with: item)
    }

    private func prepareFallback(_ request: PlaybackLoadRequest, generation: Int) async {
        guard beginFallback(generation: generation) else { return }
        await completeFallback(request, generation: generation)
    }

    private func beginFallback(generation: Int) -> Bool {
        guard generation == loadGeneration, !Task.isCancelled, !fallbackStarted else { return false }
        fallbackStarted = true
        itemStatusObservation = nil
        itemGeneration += 1
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        canPlay = false
        hasVideo = false
        isPreparing = true
        playbackStatus = "正在准备兼容音频"
        return true
    }

    private func completeFallback(_ request: PlaybackLoadRequest, generation: Int) async {
        if let modelTasks, !modelTasks.acquire(.playbackPreparation) {
            failPlayback("另一个后台任务正在运行，结束后可重试兼容播放。", generation: generation)
            return
        }
        defer { modelTasks?.release(.playbackPreparation) }
        do {
            let outputURL = try await audioPreparer(PlaybackPreparationRequest(
                sourceURL: request.sourceURL,
                audioStreamIndex: request.audioStreamIndex
            ))
            guard generation == loadGeneration, !Task.isCancelled else { return }
            let prepared = try await assetLoader(PlaybackLoadRequest(
                sourceURL: outputURL,
                audioStreamIndex: nil,
                audioTrackOrdinal: nil,
                expectedAudioTrackCount: 1
            ))
            guard generation == loadGeneration, !Task.isCancelled else { return }
            guard prepared.isPlayable else { throw PlaybackAssetError.nativePlaybackUnavailable }
            if durationSeconds == 0 { durationSeconds = Self.validSeconds(prepared.durationSeconds) }
            usesAudioFallback = true
            hasVideo = false
            install(prepared.asset, generation: generation)
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            failPlayback("无法播放此媒体：\(error.localizedDescription)", generation: generation)
        }
    }

    private func markReady(generation: Int) {
        guard generation == loadGeneration else { return }
        canPlay = true
        isPreparing = false
        errorMessage = nil
        playbackStatus = usesAudioFallback ? "兼容音频已就绪（仅音频，视频画面不可用）" : "可播放"
    }

    private func failPlayback(_ message: String, generation: Int) {
        guard generation == loadGeneration else { return }
        player.pause()
        isPlaying = false
        canPlay = false
        hasVideo = false
        isPreparing = false
        playbackStatus = "播放不可用"
        errorMessage = message
    }

    func setPlaybackRate(_ rate: Double) {
        guard rate.isFinite else { return }
        playbackRate = min(max(rate, 0.5), 3.0)
        if isPlaying {
            player.rate = Float(playbackRate)
        }
    }

    func togglePlayback() {
        guard canPlay, player.currentItem != nil else { return }
        if isPlaying {
            pause()
        } else {
            if durationSeconds > 0, currentTimeSeconds >= durationSeconds {
                seek(to: 0)
            }
            player.playImmediately(atRate: Float(playbackRate))
            isPlaying = true
        }
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func play(from seconds: Double) {
        guard canPlay, player.currentItem != nil else { return }
        seek(to: seconds)
        player.playImmediately(atRate: Float(playbackRate))
        isPlaying = true
    }

    func seek(to seconds: Double) {
        performSeek(to: seconds, precise: true)
    }

    func seekInteractively(to seconds: Double) {
        performSeek(to: seconds, precise: false)
    }

    func finishInteractiveSeek(at seconds: Double) {
        performSeek(to: seconds, precise: true)
    }

    private func performSeek(to seconds: Double, precise: Bool) {
        guard seconds.isFinite, player.currentItem != nil else { return }
        let upperBound = durationSeconds > 0 ? durationSeconds : seconds
        let target = min(max(seconds, 0), upperBound)
        seekGeneration += 1
        let generation = seekGeneration
        pendingSeekTarget = target
        currentTimeSeconds = target
        let time = CMTime(seconds: target, preferredTimescale: 1_000)
        let tolerance = precise ? CMTime.zero : CMTime(seconds: 1.0 / 60.0, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, generation == seekGeneration else { return }
                pendingSeekTarget = nil
                currentTimeSeconds = target
            }
        }
    }

    func skip(seconds: Double) {
        seek(to: currentTimeSeconds + seconds)
    }

    func playSegmentStart(_ segment: TranscriptSegment?, fallback: Double) {
        play(from: segment?.startSeconds ?? fallback)
    }

    func playSegmentTail(_ segment: TranscriptSegment?, fallbackStart: Double, fallbackEnd: Double) {
        let start = segment?.startSeconds ?? fallbackStart
        let end = segment?.endSeconds ?? fallbackEnd
        play(from: max(start, end - 2))
    }

    private static func validSeconds(_ value: Double) -> Double {
        value.isFinite && value >= 0 ? value : 0
    }
}
