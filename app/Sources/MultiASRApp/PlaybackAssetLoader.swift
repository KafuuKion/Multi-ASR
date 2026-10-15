@preconcurrency import AVFoundation
import Foundation

struct PlaybackLoadRequest: Equatable, Sendable {
    let sourceURL: URL
    let audioStreamIndex: Int?
    let audioTrackOrdinal: Int?
    let expectedAudioTrackCount: Int?
}

struct PlaybackAssetLoadResult {
    let asset: AVAsset
    let durationSeconds: Double
    let hasVideo: Bool
    let isPlayable: Bool
}

enum PlaybackAssetError: LocalizedError {
    case audioSelectionRequired
    case invalidAudioSelection
    case nativeTrackMappingUnavailable
    case nativePlaybackUnavailable

    var errorDescription: String? {
        switch self {
        case .audioSelectionRequired: "此媒体有多个音轨，请先选择要播放和转录的音轨。"
        case .invalidAudioSelection: "所选音轨无效，请重新选择。"
        case .nativeTrackMappingUnavailable: "系统无法完整识别所选音轨，正在准备兼容音频。"
        case .nativePlaybackUnavailable: "系统无法直接播放此媒体。"
        }
    }

    var requiresUserSelection: Bool {
        switch self {
        case .audioSelectionRequired, .invalidAudioSelection: true
        case .nativeTrackMappingUnavailable, .nativePlaybackUnavailable: false
        }
    }
}

enum PlaybackTrackSelection {
    static func nativeOrdinal(request: PlaybackLoadRequest, nativeAudioTrackCount: Int) throws -> Int? {
        if let index = request.audioStreamIndex, index < 0 { throw PlaybackAssetError.invalidAudioSelection }
        if let ordinal = request.audioTrackOrdinal, ordinal < 0 { throw PlaybackAssetError.invalidAudioSelection }
        if let expected = request.expectedAudioTrackCount, expected > 1,
           request.audioStreamIndex == nil { throw PlaybackAssetError.audioSelectionRequired }
        if nativeAudioTrackCount > 1, request.audioStreamIndex == nil {
            throw PlaybackAssetError.audioSelectionRequired
        }
        guard request.audioStreamIndex != nil else {
            guard request.audioTrackOrdinal == nil else { throw PlaybackAssetError.invalidAudioSelection }
            return nil
        }
        guard let ordinal = request.audioTrackOrdinal,
              ordinal < nativeAudioTrackCount else { throw PlaybackAssetError.nativeTrackMappingUnavailable }
        if let expected = request.expectedAudioTrackCount, expected != nativeAudioTrackCount {
            throw PlaybackAssetError.nativeTrackMappingUnavailable
        }
        return ordinal
    }
}

@MainActor
enum PlaybackAssetLoader {
    static func load(_ request: PlaybackLoadRequest) async throws -> PlaybackAssetLoadResult {
        let asset = AVURLAsset(url: request.sourceURL)
        let duration = try await asset.load(.duration)
        try Task.checkCancellation()
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let selectedOrdinal = try PlaybackTrackSelection.nativeOrdinal(
            request: request,
            nativeAudioTrackCount: audioTracks.count
        )
        let isPlayable = try await asset.load(.isPlayable)
        try Task.checkCancellation()
        let seconds = duration.seconds.isFinite && duration.seconds >= 0 ? duration.seconds : 0
        guard isPlayable, let ordinal = selectedOrdinal else {
            return PlaybackAssetLoadResult(
                asset: asset, durationSeconds: seconds,
                hasVideo: !videoTracks.isEmpty, isPlayable: isPlayable
            )
        }

        let composition = AVMutableComposition()
        let selectedAudio = audioTracks[ordinal]
        try await insert(selectedAudio, mediaType: .audio, into: composition, duration: duration)
        for video in videoTracks {
            try await insert(video, mediaType: .video, into: composition, duration: duration)
        }
        if duration.isNumeric, duration > composition.duration {
            composition.insertEmptyTimeRange(CMTimeRange(
                start: composition.duration,
                duration: duration - composition.duration
            ))
        }
        return PlaybackAssetLoadResult(
            asset: composition, durationSeconds: seconds,
            hasVideo: !videoTracks.isEmpty, isPlayable: true
        )
    }

    private static func insert(
        _ source: AVAssetTrack,
        mediaType: AVMediaType,
        into composition: AVMutableComposition,
        duration: CMTime
    ) async throws {
        guard let destination = composition.addMutableTrack(
            withMediaType: mediaType,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else { throw PlaybackAssetError.nativePlaybackUnavailable }
        let sourceRange = try await source.load(.timeRange)
        let range = duration.isNumeric
            ? CMTimeRangeGetIntersection(sourceRange, otherRange: CMTimeRange(start: .zero, duration: duration))
            : sourceRange
        guard range.isValid, range.duration > .zero else { throw PlaybackAssetError.nativePlaybackUnavailable }
        try Task.checkCancellation()
        try destination.insertTimeRange(range, of: source, at: range.start)
        if mediaType == .video {
            destination.preferredTransform = try await source.load(.preferredTransform)
        }
    }
}
