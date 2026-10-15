import AppKit
import SwiftUI

@MainActor
final class AppPreferences: ObservableObject {
    static let brandAccent = Color(red: 53 / 255, green: 199 / 255, blue: 195 / 255)
    static let brandAccentNSColor = NSColor(srgbRed: 53 / 255, green: 199 / 255, blue: 195 / 255, alpha: 1)
    static let supportedExportFormats = ["all", "txt", "txt_timed", "tsv", "json", "srt", "vtt"]
    static let supportedRealtimeRecordingFormats = ["wav", "m4a", "flac"]

    @Published var useSystemAccentColor: Bool {
        didSet { defaults.set(useSystemAccentColor, forKey: Key.useSystemAccentColor) }
    }
    @Published var clickStartsPlayback: Bool {
        didSet { defaults.set(clickStartsPlayback, forKey: Key.clickStartsPlayback) }
    }
    @Published var selectionMovesPlaybackPosition: Bool {
        didSet { defaults.set(selectionMovesPlaybackPosition, forKey: Key.selectionMovesPlaybackPosition) }
    }
    @Published var paragraphClickOffsetSeconds: Double {
        didSet { defaults.set(paragraphClickOffsetSeconds, forKey: Key.paragraphClickOffsetSeconds) }
    }
    @Published var sentenceClickOffsetSeconds: Double {
        didSet { defaults.set(sentenceClickOffsetSeconds, forKey: Key.sentenceClickOffsetSeconds) }
    }
    @Published var wordClickOffsetSeconds: Double {
        didSet { defaults.set(wordClickOffsetSeconds, forKey: Key.wordClickOffsetSeconds) }
    }
    @Published var autoGenerateWordTimings: Bool {
        didSet { defaults.set(autoGenerateWordTimings, forKey: Key.autoGenerateWordTimings) }
    }
    @Published var realtimeRecordingFormat: String {
        didSet { defaults.set(realtimeRecordingFormat, forKey: Key.realtimeRecordingFormat) }
    }
    @Published var realtimeKeepRecordingMaster: Bool {
        didSet { defaults.set(realtimeKeepRecordingMaster, forKey: Key.realtimeKeepRecordingMaster) }
    }
    @Published var fileModelSelectionMode: ModelSelectionMode {
        didSet { defaults.set(fileModelSelectionMode.rawValue, forKey: Key.fileModelSelectionMode) }
    }
    @Published var realtimeModelSelectionMode: ModelSelectionMode {
        didSet { defaults.set(realtimeModelSelectionMode.rawValue, forKey: Key.realtimeModelSelectionMode) }
    }
    @Published var waveformMemoryCacheMegabytes: Int {
        didSet {
            defaults.set(waveformMemoryCacheMegabytes, forKey: Key.waveformMemoryCacheMegabytes)
        }
    }
    @Published var waveformDiskCacheEnabled: Bool {
        didSet { defaults.set(waveformDiskCacheEnabled, forKey: Key.waveformDiskCacheEnabled) }
    }
    @Published var waveformDiskCacheRetentionDays: Int {
        didSet { defaults.set(waveformDiskCacheRetentionDays, forKey: Key.waveformDiskCacheRetentionDays) }
    }
    @Published var fileTimelineFraction: Double {
        didSet {
            defaults.set(fileTimelineFraction, forKey: Key.fileTimelineFraction)
        }
    }
    @Published var fileInspectorVisible: Bool {
        didSet { defaults.set(fileInspectorVisible, forKey: Key.fileInspectorVisible) }
    }
    @Published private(set) var exportFormat: String
    @Published private(set) var exportTimeline: String
    @Published private(set) var exportDirectoryPath: String?

    var controlTint: Color {
        useSystemAccentColor ? Color(nsColor: .controlAccentColor) : Self.brandAccent
    }

    var controlTintNSColor: NSColor {
        useSystemAccentColor ? .controlAccentColor : Self.brandAccentNSColor
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        useSystemAccentColor = defaults.bool(forKey: Key.useSystemAccentColor)
        clickStartsPlayback = defaults.object(forKey: Key.clickStartsPlayback) as? Bool ?? true
        selectionMovesPlaybackPosition = defaults.object(forKey: Key.selectionMovesPlaybackPosition) as? Bool ?? true
        paragraphClickOffsetSeconds = defaults.object(forKey: Key.paragraphClickOffsetSeconds) as? Double ?? -0.5
        sentenceClickOffsetSeconds = defaults.object(forKey: Key.sentenceClickOffsetSeconds) as? Double ?? -0.5
        wordClickOffsetSeconds = defaults.object(forKey: Key.wordClickOffsetSeconds) as? Double ?? -0.5
        autoGenerateWordTimings = defaults.object(forKey: Key.autoGenerateWordTimings) as? Bool ?? true
        let recordingFormat = defaults.string(forKey: Key.realtimeRecordingFormat) ?? "wav"
        realtimeRecordingFormat = Self.supportedRealtimeRecordingFormats.contains(recordingFormat) ? recordingFormat : "wav"
        realtimeKeepRecordingMaster = defaults.object(forKey: Key.realtimeKeepRecordingMaster) as? Bool ?? true
        fileModelSelectionMode = ModelSelectionMode(rawValue: defaults.string(forKey: Key.fileModelSelectionMode) ?? "") ?? .automatic
        realtimeModelSelectionMode = ModelSelectionMode(rawValue: defaults.string(forKey: Key.realtimeModelSelectionMode) ?? "") ?? .automatic
        waveformMemoryCacheMegabytes = defaults.object(forKey: Key.waveformMemoryCacheMegabytes) as? Int ?? 256
        waveformDiskCacheEnabled = defaults.object(forKey: Key.waveformDiskCacheEnabled) as? Bool ?? true
        waveformDiskCacheRetentionDays = defaults.object(forKey: Key.waveformDiskCacheRetentionDays) as? Int ?? 30
        fileTimelineFraction = defaults.object(forKey: Key.fileTimelineFraction) as? Double ?? 0.36
        fileInspectorVisible = defaults.object(forKey: Key.fileInspectorVisible) as? Bool ?? true
        let storedFormat = defaults.string(forKey: Key.exportFormat) ?? "txt_timed"
        exportFormat = Self.supportedExportFormats.contains(storedFormat) ? storedFormat : "txt_timed"
        let storedTimeline = defaults.string(forKey: Key.exportTimeline) ?? "source"
        exportTimeline = ["source", "selection"].contains(storedTimeline) ? storedTimeline : "source"
        exportDirectoryPath = defaults.string(forKey: Key.exportDirectoryPath)
    }

    var estimatedWaveformMemoryHoursAtFullResolution: Double {
        Double(waveformMemoryCacheMegabytes) * 1_024 * 1_024 / (1_000 * 8 * 3_600)
    }

    static var waveformCacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Multi-ASR", isDirectory: true)
            .appendingPathComponent("Waveforms", isDirectory: true)
    }

    func clearWaveformDiskCache() throws {
        let directory = Self.waveformCacheDirectory
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let contents = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        for url in contents {
            try FileManager.default.removeItem(at: url)
        }
    }

    func recordSuccessfulExport(format: String, timeline: String, parentDirectory: URL) {
        guard Self.supportedExportFormats.contains(format),
              ["source", "selection"].contains(timeline) else { return }
        exportFormat = format
        exportTimeline = timeline
        exportDirectoryPath = parentDirectory.path
        defaults.set(format, forKey: Key.exportFormat)
        defaults.set(timeline, forKey: Key.exportTimeline)
        defaults.set(parentDirectory.path, forKey: Key.exportDirectoryPath)
    }

    private enum Key {
        static let useSystemAccentColor = "preferences.useSystemAccentColor"
        static let clickStartsPlayback = "preferences.clickStartsPlayback"
        static let selectionMovesPlaybackPosition = "preferences.selectionMovesPlaybackPosition"
        static let paragraphClickOffsetSeconds = "preferences.paragraphClickOffsetSeconds"
        static let sentenceClickOffsetSeconds = "preferences.sentenceClickOffsetSeconds"
        static let wordClickOffsetSeconds = "preferences.wordClickOffsetSeconds"
        static let autoGenerateWordTimings = "preferences.autoGenerateWordTimings"
        static let realtimeRecordingFormat = "preferences.realtimeRecordingFormat"
        static let realtimeKeepRecordingMaster = "preferences.realtimeKeepRecordingMaster"
        static let fileModelSelectionMode = "preferences.fileModelSelectionMode"
        static let realtimeModelSelectionMode = "preferences.realtimeModelSelectionMode"
        static let waveformMemoryCacheMegabytes = "preferences.waveformMemoryCacheMegabytes"
        static let waveformDiskCacheEnabled = "preferences.waveformDiskCacheEnabled"
        static let waveformDiskCacheRetentionDays = "preferences.waveformDiskCacheRetentionDays"
        static let fileTimelineFraction = "preferences.fileTimelineFraction"
        static let fileInspectorVisible = "preferences.fileInspectorVisible"
        static let exportFormat = "preferences.exportFormat"
        static let exportTimeline = "preferences.exportTimeline"
        static let exportDirectoryPath = "preferences.exportDirectoryPath"
    }
}
