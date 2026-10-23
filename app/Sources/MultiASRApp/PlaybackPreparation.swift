import CryptoKit
import Foundation

struct PlaybackPreparationRequest: Sendable {
    let sourceURL: URL
    let audioStreamIndex: Int?
    var maximumOutputBytes: Int64 = 512 * 1_024 * 1_024
}

enum PlaybackPreparationError: LocalizedError {
    case invalidSource
    case invalidAudioSelection
    case failed(String)
    case missingResult
    case invalidOutput
    case sourceChanged
    case cacheLimit(URL)
    case outputLimit(URL)

    var errorDescription: String? {
        switch self {
        case .invalidSource: "无法读取原媒体文件的大小或修改时间。"
        case .invalidAudioSelection: "所选音轨编号无效。"
        case let .failed(message): message
        case .missingResult: "兼容音频准备未返回完成结果。"
        case .invalidOutput: "兼容音频文件不完整，无法播放。"
        case .sourceChanged: "准备播放期间原媒体已变化，请重新载入。"
        case let .cacheLimit(directory): "兼容播放缓存最多使用1GiB，当前剩余容量不足。缓存位置：\(directory.path)。请先停止播放并关闭Multi-ASR，再检查和手动清理此目录，或使用可原生播放的媒体。应用不会自动删除已有缓存。"
        case let .outputLimit(directory): "兼容播放的单个WAV最多512MiB，或当前缓存剩余容量更小。请使用较短或可原生播放的媒体。缓存位置：\(directory.path)。"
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
    private let maximumFileBytes: Int64
    private let cacheBudgetBytes: Int64
    private var reservedBytes: Int64 = 0
    private static let metadataReservationBytes: Int64 = 16_384

    init(cacheDirectory: URL? = nil, maximumFileBytes: Int64 = 512 * 1_024 * 1_024, cacheBudgetBytes: Int64 = 1_024 * 1_024 * 1_024, converter: Converter? = nil) {
        self.cacheDirectory = cacheDirectory ?? (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory)
            .appending(path: "Multi-ASR/Playback", directoryHint: .isDirectory)
        self.converter = converter ?? Self.convertWithBackend
        self.maximumFileBytes = max(65_536, min(maximumFileBytes, 512 * 1_024 * 1_024))
        self.cacheBudgetBytes = max(0, cacheBudgetBytes)
    }

    func prepare(_ request: PlaybackPreparationRequest) async throws -> URL {
        try Task.checkCancellation()
        let identity = try PlaybackSourceIdentity.read(request)
        let key = try identity.cacheKey()
        let metadataURL = cacheDirectory.appending(path: "\(key).json")
        if let cached = cachedOutput(metadataURL: metadataURL, identity: identity) {
            try Task.checkCancellation()
            guard try outputIdentity(cached).size <= min(maximumFileBytes, request.maximumOutputBytes) else { throw PlaybackPreparationError.outputLimit(cacheDirectory) }
            return cached
        }
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let usedBytes = try cacheUsageBytes()
        let remainingBytes = cacheBudgetBytes - min(cacheBudgetBytes, usedBytes) - reservedBytes - Self.metadataReservationBytes
        guard remainingBytes >= 65_536 else { throw PlaybackPreparationError.cacheLimit(cacheDirectory) }
        var boundedRequest = request
        boundedRequest.maximumOutputBytes = min(maximumFileBytes, request.maximumOutputBytes, remainingBytes)
        guard boundedRequest.maximumOutputBytes >= 65_536 else { throw PlaybackPreparationError.outputLimit(cacheDirectory) }
        let reservation = boundedRequest.maximumOutputBytes + Self.metadataReservationBytes
        reservedBytes += reservation
        let outputURL = cacheDirectory.appending(path: "\(key)-\(UUID().uuidString).wav")
        var published = false
        defer {
            reservedBytes -= reservation
            // Only this new, unpublished output can be removed. Existing cache
            // files may still be used by a player, so they are never evicted.
            if !published { try? FileManager.default.removeItem(at: outputURL) }
        }
        try await converter(boundedRequest, outputURL)
        try Task.checkCancellation()
        guard try PlaybackSourceIdentity.read(request) == identity else { throw PlaybackPreparationError.sourceChanged }
        let output = try outputIdentity(outputURL)
        guard output.size <= boundedRequest.maximumOutputBytes else { throw PlaybackPreparationError.outputLimit(cacheDirectory) }
        let metadata = CacheMetadata(
            version: 1,
            source: identity,
            outputName: outputURL.lastPathComponent,
            outputSize: output.size,
            outputModificationTime: output.modificationTime
        )
        let metadataData = try JSONEncoder().encode(metadata)
        let usedAfterConversion = try cacheUsageBytes()
        let otherReservations = reservedBytes - reservation
        guard usedAfterConversion <= cacheBudgetBytes - otherReservations - Int64(metadataData.count) else { throw PlaybackPreparationError.cacheLimit(cacheDirectory) }
        try metadataData.write(to: metadataURL, options: .atomic)
        published = true
        return outputURL
    }

    /// Count file sizes in this cache using filesystem metadata only. Include
    /// abandoned temporary files; neither media bodies nor model files are read.
    func cacheUsageBytes() throws -> Int64 {
        guard FileManager.default.fileExists(atPath: cacheDirectory.path) else { return 0 }
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey]
        var directories = [cacheDirectory]
        var total: Int64 = 0
        var count = 0
        while let directory = directories.popLast() {
            let children = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)
            for url in children {
                count += 1
                guard count <= 10_000 else { throw PlaybackPreparationError.cacheLimit(cacheDirectory) }
                let values = try url.resourceValues(forKeys: Set(keys))
                if values.isSymbolicLink == true { continue }
                if values.isDirectory == true { directories.append(url) }
                if values.isRegularFile == true, let size = values.fileSize {
                    let sum = total.addingReportingOverflow(Int64(size))
                    guard !sum.overflow else { throw PlaybackPreparationError.cacheLimit(cacheDirectory) }
                    total = sum.partialValue
                }
            }
        }
        return total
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
        var arguments = ["media.prepare-playback", request.sourceURL.path, "--output", outputURL.path, "--max-output-bytes", String(request.maximumOutputBytes)]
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
                        let code = message["error"]?.objectValue?["code"]?.stringValue
                        if code == "output_too_large" || code == "invalid_output_limit" {
                            throw PlaybackPreparationError.outputLimit(outputURL.deletingLastPathComponent())
                        }
                        if code == "insufficient_disk_space" || code == "disk_space_unknown" {
                            throw PlaybackPreparationError.failed("兼容播放的磁盘空间不足或无法确认可用空间。缓存位置：\(outputURL.deletingLastPathComponent().path)。请先停止播放并关闭Multi-ASR，再检查此目录与磁盘剩余空间。")
                        }
                        if code == "output_size_unknown" {
                            throw PlaybackPreparationError.failed("无法估算兼容WAV的空间占用，未开始转换。请使用时长、采样率和声道信息完整，或可原生播放的媒体。")
                        }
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
