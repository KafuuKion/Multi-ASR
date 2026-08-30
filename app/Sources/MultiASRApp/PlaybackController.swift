import AVFoundation
import Foundation

@MainActor
final class PlaybackController: ObservableObject {
    @Published private(set) var currentTimeSeconds = 0.0
    @Published private(set) var durationSeconds = 0.0
    @Published private(set) var isPlaying = false
    @Published private(set) var playbackRate = 1.0

    private let player = AVPlayer()
    var previewPlayer: AVPlayer { player }
    private var timeObserver: Any?
    private var scopedURL: URL?
    private var hasSecurityScope = false

    init() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                currentTimeSeconds = Self.validSeconds(time.seconds)
                isPlaying = player.rate != 0
            }
        }
    }

    func load(_ url: URL) {
        releaseSecurityScope()
        scopedURL = url
        hasSecurityScope = url.startAccessingSecurityScopedResource()

        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .spectral
        player.replaceCurrentItem(with: item)
        currentTimeSeconds = 0
        durationSeconds = 0
        isPlaying = false

        Task {
            do {
                let duration = try await asset.load(.duration)
                guard scopedURL == url else { return }
                durationSeconds = Self.validSeconds(duration.seconds)
            } catch {
                guard scopedURL == url else { return }
                durationSeconds = 0
            }
        }
    }

    func setPlaybackRate(_ rate: Double) {
        playbackRate = min(max(rate, 0.5), 3.0)
        if isPlaying {
            player.rate = Float(playbackRate)
        }
    }

    func togglePlayback() {
        guard player.currentItem != nil else { return }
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
        seek(to: seconds)
        player.playImmediately(atRate: Float(playbackRate))
        isPlaying = true
    }

    func seek(to seconds: Double) {
        guard player.currentItem != nil else { return }
        let upperBound = durationSeconds > 0 ? durationSeconds : seconds
        let target = min(max(seconds, 0), upperBound)
        let time = CMTime(seconds: target, preferredTimescale: 1_000)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTimeSeconds = target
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

    private func releaseSecurityScope() {
        if hasSecurityScope, let scopedURL {
            scopedURL.stopAccessingSecurityScopedResource()
        }
        hasSecurityScope = false
        scopedURL = nil
    }

    private static func validSeconds(_ value: Double) -> Double {
        value.isFinite && value >= 0 ? value : 0
    }
}
