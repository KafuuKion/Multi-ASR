import Foundation

struct WaveformCacheEntry: Codable, Sendable {
    let id: String
    let sourcePath: String
    let fileSize: Int64
    let modificationMilliseconds: Int64
    let startSeconds: Double
    let endSeconds: Double
    let sampleCount: Int
    let peakAmplitude: Double
    let samples: [Double]
    let createdAt: Date
    var audioStreamIndex: Int? = nil

    var bytesInMemory: Int { samples.count * MemoryLayout<Double>.stride + 256 }

    func covers(start: Double, end: Double, sampleCount requestedCount: Int) -> Bool {
        guard startSeconds <= start + 0.000_5,
              endSeconds >= end - 0.000_5,
              endSeconds > startSeconds,
              end > start else { return false }
        let availableDensity = Double(sampleCount) / (endSeconds - startSeconds)
        let requestedDensity = Double(requestedCount) / (end - start)
        return availableDensity >= requestedDensity * 0.98
    }
}

@MainActor
final class WaveformCache {
    private struct SourceIdentity {
        let path: String
        let fileSize: Int64
        let modificationMilliseconds: Int64
    }

    private unowned let preferences: AppPreferences
    private let cacheDirectory: URL
    private var memoryEntries: [String: WaveformCacheEntry] = [:]
    private var recency: [String] = []

    init(preferences: AppPreferences, cacheDirectory: URL? = nil) {
        self.preferences = preferences
        self.cacheDirectory = cacheDirectory ?? AppPreferences.waveformCacheDirectory
        removeExpiredDiskEntries()
    }

    func entry(
        for sourceURL: URL,
        start: Double,
        end: Double,
        sampleCount: Int,
        audioStreamIndex: Int? = nil
    ) -> WaveformCacheEntry? {
        guard let identity = sourceIdentity(for: sourceURL) else { return nil }
        if let cached = bestEntry(
            in: Array(memoryEntries.values).filter { $0.audioStreamIndex == audioStreamIndex },
            identity: identity,
            start: start,
            end: end,
            sampleCount: sampleCount
        ) {
            touch(cached.id)
            return cached
        }
        guard preferences.waveformDiskCacheEnabled,
              let cached = diskEntry(
                identity: identity,
                start: start,
                end: end,
                sampleCount: sampleCount,
                audioStreamIndex: audioStreamIndex
              ) else { return nil }
        insertIntoMemory(cached)
        return cached
    }

    func store(
        sourceURL: URL,
        start: Double,
        end: Double,
        sampleCount: Int,
        peakAmplitude: Double,
        samples: [Double],
        audioStreamIndex: Int? = nil
    ) {
        guard !samples.isEmpty,
              let identity = sourceIdentity(for: sourceURL) else { return }
        var entry = WaveformCacheEntry(
            id: UUID().uuidString,
            sourcePath: identity.path,
            fileSize: identity.fileSize,
            modificationMilliseconds: identity.modificationMilliseconds,
            startSeconds: start,
            endSeconds: end,
            sampleCount: sampleCount,
            peakAmplitude: peakAmplitude,
            samples: samples,
            createdAt: Date()
        )
        entry.audioStreamIndex = audioStreamIndex
        insertIntoMemory(entry)
        guard preferences.waveformDiskCacheEnabled else { return }
        do {
            let directory = cacheDirectory
            guard let startMilliseconds = Int(exactly: (start * 1_000).rounded()),
                  let endMilliseconds = Int(exactly: (end * 1_000).rounded()) else { return }
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let filename = [
                "w",
                String(identity.fileSize),
                String(identity.modificationMilliseconds),
                String(startMilliseconds),
                String(endMilliseconds),
                String(sampleCount),
                entry.id,
            ].joined(separator: "-") + ".json"
            let data = try JSONEncoder().encode(entry)
            try data.write(to: directory.appendingPathComponent(filename), options: .atomic)
            removeExpiredDiskEntries()
        } catch {
            // Disk caching is an optimization; waveform extraction remains usable.
        }
    }

    private func sourceIdentity(for url: URL) -> SourceIdentity? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else {
            return nil
        }
        return SourceIdentity(
            path: url.standardizedFileURL.path,
            fileSize: Int64(values.fileSize ?? 0),
            modificationMilliseconds: Int64(
                ((values.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1_000).rounded()
            )
        )
    }

    private func bestEntry(
        in entries: [WaveformCacheEntry],
        identity: SourceIdentity,
        start: Double,
        end: Double,
        sampleCount: Int
    ) -> WaveformCacheEntry? {
        entries
            .filter {
                $0.sourcePath == identity.path
                    && $0.fileSize == identity.fileSize
                    && $0.modificationMilliseconds == identity.modificationMilliseconds
                    && $0.covers(start: start, end: end, sampleCount: sampleCount)
            }
            .min { lhs, rhs in
                (lhs.endSeconds - lhs.startSeconds) < (rhs.endSeconds - rhs.startSeconds)
            }
    }

    private func diskEntry(
        identity: SourceIdentity,
        start: Double,
        end: Double,
        sampleCount: Int,
        audioStreamIndex: Int?
    ) -> WaveformCacheEntry? {
        let directory = cacheDirectory
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        let prefix = "w-\(identity.fileSize)-\(identity.modificationMilliseconds)-"
        let candidates = urls.filter { $0.lastPathComponent.hasPrefix(prefix) }
        for url in candidates {
            guard let data = try? Data(contentsOf: url),
                  let entry = try? JSONDecoder().decode(WaveformCacheEntry.self, from: data),
                  entry.sourcePath == identity.path,
                  entry.audioStreamIndex == audioStreamIndex,
                  entry.covers(start: start, end: end, sampleCount: sampleCount) else { continue }
            return entry
        }
        return nil
    }

    private func insertIntoMemory(_ entry: WaveformCacheEntry) {
        memoryEntries[entry.id] = entry
        touch(entry.id)
        let limit = preferences.waveformMemoryCacheMegabytes * 1_024 * 1_024
        while memoryEntries.values.reduce(0, { $0 + $1.bytesInMemory }) > limit,
              let oldest = recency.first {
            recency.removeFirst()
            memoryEntries.removeValue(forKey: oldest)
        }
    }

    private func touch(_ id: String) {
        recency.removeAll { $0 == id }
        recency.append(id)
    }

    private func removeExpiredDiskEntries() {
        let days = preferences.waveformDiskCacheRetentionDays
        guard preferences.waveformDiskCacheEnabled, days > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        let directory = cacheDirectory
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for url in urls {
            let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let date, date < cutoff {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}
