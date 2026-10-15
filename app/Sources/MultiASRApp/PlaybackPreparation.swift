import CryptoKit
import Foundation

struct PlaybackPreparationRequest: Sendable {
    let sourceURL: URL
    let audioStreamIndex: Int?
}

enum PlaybackPreparationError: LocalizedError {
    case invalidSource
    case invalidAudioSelection
    case failed(String)
    case missingResult
    case invalidOutput
    case sourceChanged

    var errorDescription: String? {
        switch self {
        case .invalidSource: "无法读取原媒体文件的大小或修改时间。"
        case .invalidAudioSelection: "所选音轨编号无效。"
        case let .failed(message): message
        case .missingResult: "兼容音频准备未返回完成结果。"
        case .invalidOutput: "兼容音频文件不完整，无法播放。"
        case .sourceChanged: "准备播放期间原媒体已变化，请重新载入。"
        }
    }
}

struct PlaybackSourceIdentity: Codable, Equatable, Sendable {
    let path: String
    let size: Int64
    let modificationTime: Double
    let audioStreamIndex: Int?

    static func read(_ request: PlaybackPreparationRequest) throws -> PlaybackSourceIdentity {
        if let index = request.audioStreamIndex, index < 0 {
            throw PlaybackPreparationError.invalidAudioSelection
        }
        let sourceURL = request.sourceURL.standardizedFileURL
        let values = try sourceURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
        guard values.isRegularFile == true,
              let size = values.fileSize,
              let modified = values.contentModificationDate else { throw PlaybackPreparationError.invalidSource }
        return PlaybackSourceIdentity(
            path: sourceURL.path,
            size: Int64(size),
            modificationTime: modified.timeIntervalSince1970,
            audioStreamIndex: request.audioStreamIndex
        )
    }

    func cacheKey() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(self)).map { String(format: "%02x", $0) }.joined()
    }
}

actor PlaybackPreparationService {
    typealias Converter = @Sendable (PlaybackPreparationRequest, URL) async throws -> Void

    static let shared = PlaybackPreparationService()

    private struct CacheMetadata: Codable {
        let version: Int
        let source: PlaybackSourceIdentity
        let outputName: String
        let outputSize: Int64
        let outputModificationTime: Double
    }

    private let cacheDirectory: URL
    private let converter: Converter

    init(cacheDirectory: URL? = nil, converter: Converter? = nil) {
        self.cacheDirectory = cacheDirectory ?? (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory)
            .appending(path: "Multi-ASR/Playback", directoryHint: .isDirectory)
        self.converter = converter ?? Self.convertWithBackend
    }

    func prepare(_ request: PlaybackPreparationRequest) async throws -> URL {
        try Task.checkCancellation()
        let identity = try PlaybackSourceIdentity.read(request)
        let key = try identity.cacheKey()
        let metadataURL = cacheDirectory.appending(path: "\(key).json")
        if let cached = cachedOutput(metadataURL: metadataURL, identity: identity) {
            try Task.checkCancellation()
            return cached
        }
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let outputURL = cacheDirectory.appending(path: "\(key)-\(UUID().uuidString).wav")
        try await converter(request, outputURL)
        try Task.checkCancellation()
        guard try PlaybackSourceIdentity.read(request) == identity else { throw PlaybackPreparationError.sourceChanged }
        let output = try outputIdentity(outputURL)
        let metadata = CacheMetadata(
            version: 1,
            source: identity,
            outputName: outputURL.lastPathComponent,
            outputSize: output.size,
            outputModificationTime: output.modificationTime
        )
        try JSONEncoder().encode(metadata).write(to: metadataURL, options: .atomic)
        return outputURL
    }

    private func cachedOutput(metadataURL: URL, identity: PlaybackSourceIdentity) -> URL? {
        guard let metadataSize = try? metadataURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              metadataSize <= 16_384,
              let data = try? Data(contentsOf: metadataURL),
              let metadata = try? JSONDecoder().decode(CacheMetadata.self, from: data),
              metadata.version == 1,
              metadata.source == identity,
              metadata.outputName == URL(fileURLWithPath: metadata.outputName).lastPathComponent,
              metadata.outputName.hasSuffix(".wav") else { return nil }
        let outputURL = cacheDirectory.appending(path: metadata.outputName)
        guard let output = try? outputIdentity(outputURL),
              output.size == metadata.outputSize,
              output.modificationTime == metadata.outputModificationTime else { return nil }
        return outputURL
    }

    private func outputIdentity(_ url: URL) throws -> (size: Int64, modificationTime: Double) {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
        guard values.isRegularFile == true,
              let size = values.fileSize, size >= 44,
              let modification = values.contentModificationDate else { throw PlaybackPreparationError.invalidOutput }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: 12) ?? Data()
        guard header.count == 12,
              [Data("RIFF".utf8), Data("RF64".utf8)].contains(Data(header.prefix(4))),
              Data(header.suffix(4)) == Data("WAVE".utf8) else { throw PlaybackPreparationError.invalidOutput }
        return (Int64(size), modification.timeIntervalSince1970)
    }

    private static func convertWithBackend(_ request: PlaybackPreparationRequest, _ outputURL: URL) async throws {
        let backend = try BackendClient()
        var arguments = ["media.prepare-playback", request.sourceURL.path, "--output", outputURL.path]
        if let index = request.audioStreamIndex { arguments += ["--audio-stream-index", String(index)] }
        let invocation = backend.start(arguments: arguments)
        try await withTaskCancellationHandler {
            do {
                var completed = false
                for try await message in invocation.events {
                    try Task.checkCancellation()
                    if message.event == "media.prepare-playback.result" {
                        completed = true
                    } else if message.event.hasSuffix(".error") {
                        throw PlaybackPreparationError.failed(message.errorMessage ?? "无法准备兼容音频。")
                    } else if message.event.hasSuffix(".canceled") {
                        throw CancellationError()
                    }
                }
                await invocation.waitUntilExit()
                try Task.checkCancellation()
                guard completed else { throw PlaybackPreparationError.missingResult }
            } catch {
                invocation.cancel()
                await invocation.waitUntilExit()
                throw error
            }
        } onCancel: {
            invocation.cancel()
        }
    }
}
