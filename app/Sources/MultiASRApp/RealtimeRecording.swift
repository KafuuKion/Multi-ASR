@preconcurrency import AVFoundation
import Foundation

enum RealtimeRecordingConversionState: String, Codable, Sendable {
    case captured
    case converting
    case completed
    case failed

    var label: String {
        switch self {
        case .captured: "母版已保存"
        case .converting: "正在转换"
        case .completed: "录音已保存"
        case .failed: "转换失败，母版已保留"
        }
    }
}

struct RealtimeRecordingMetadata: Codable, Sendable, Equatable {
    var masterPath: String
    var exportPath: String?
    var requestedFormat: String
    var conversionState: RealtimeRecordingConversionState
    var conversionError: String?
    var sampleRate: Double
    var channelCount: Int
    var frameCount: Int64

    var durationSeconds: Double { sampleRate > 0 ? Double(frameCount) / sampleRate : 0 }
    var playbackURL: URL {
        URL(fileURLWithPath: exportPath ?? masterPath)
    }

    var preferredFileURL: URL? {
        for path in [exportPath, masterPath].compactMap({ $0 }) {
            if FileManager.default.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }

    var statusText: String { conversionState.label }
}

struct RealtimeRecordingCaptureResult: Sendable {
    let url: URL
    let sampleRate: Double
    let channelCount: Int
    let frameCount: Int64
    let errorMessage: String?
}

enum RealtimeRecordingError: LocalizedError {
    case destinationExists
    case formatChanged
    case missingMaster
    case conversionFailed(String)

    var errorDescription: String? {
        switch self {
        case .destinationExists: "录音目标文件已存在，未覆盖现有文件。"
        case .formatChanged: "麦克风输入格式在录音期间发生变化，已有录音已保留。"
        case .missingMaster: "找不到录音母版，请先确认文件仍在原位置。"
        case let .conversionFailed(message): "录音转换失败：\(message)"
        }
    }
}

/// Used only on the microphone conversion queue. Each write appends captured frames,
/// so time spent paused never inserts silence into the archived recording.
final class RealtimeRecordingWriter {
    private var file: AVAudioFile?
    private let url: URL
    private let inputFormat: AVAudioFormat
    private var frameCount: Int64 = 0
    private var errorMessage: String?

    init(url: URL, format: AVAudioFormat) throws {
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw RealtimeRecordingError.destinationExists
        }
        self.url = url
        inputFormat = format
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bitDepth: Int
        let isFloat: Bool
        switch format.commonFormat {
        case .pcmFormatFloat32: (bitDepth, isFloat) = (32, true)
        case .pcmFormatFloat64: (bitDepth, isFloat) = (64, true)
        case .pcmFormatInt16: (bitDepth, isFloat) = (16, false)
        case .pcmFormatInt32: (bitDepth, isFloat) = (32, false)
        default: throw MicrophoneCaptureController.CaptureError.invalidInputFormat
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVLinearPCMBitDepthKey: bitDepth,
            AVLinearPCMIsFloatKey: isFloat,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved)
    }

    func append(_ buffer: AVAudioPCMBuffer) throws {
        guard buffer.format == inputFormat else {
            errorMessage = RealtimeRecordingError.formatChanged.localizedDescription
            throw RealtimeRecordingError.formatChanged
        }
        guard let file else { return }
        do {
            try file.write(from: buffer)
            frameCount += Int64(buffer.frameLength)
        } catch {
            errorMessage = error.localizedDescription
            throw error
        }
    }

    func finish() -> RealtimeRecordingCaptureResult {
        // Releasing AVAudioFile closes the handle and finalizes the WAV header.
        file = nil
        return RealtimeRecordingCaptureResult(url: url, sampleRate: inputFormat.sampleRate, channelCount: Int(inputFormat.channelCount), frameCount: frameCount, errorMessage: errorMessage)
    }
}

enum RealtimeRecordingFiles {
    static func defaultDirectory() throws -> URL {
        try TranscriptStore.defaultDatabaseURL().deletingLastPathComponent().appending(path: "Recordings", directoryHint: .isDirectory)
    }

    static func newMasterURL(in root: URL) -> URL {
        root.appending(path: UUID().uuidString, directoryHint: .isDirectory).appending(path: "master.wav")
    }

    static func newExportURL(masterURL: URL, format: String) -> URL {
        masterURL.deletingLastPathComponent().appending(path: "recording-\(UUID().uuidString).\(format)")
    }

    static func deprecateMaster(_ source: URL, in root: URL) throws -> URL {
        let directory = root.appending(path: "__deprecated", directoryHint: .isDirectory).appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appending(path: source.lastPathComponent)
        try FileManager.default.moveItem(at: source, to: destination)
        return destination
    }
}
