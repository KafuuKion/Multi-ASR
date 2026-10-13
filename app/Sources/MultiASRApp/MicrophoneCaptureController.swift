@preconcurrency import AVFoundation
import Foundation

private final class ConverterInputState: @unchecked Sendable {
    var hasSuppliedInput = false
}

protocol MicrophoneCapturing: AnyObject, Sendable {
    var onPCM16: (@Sendable (Data) -> Void)? { get set }
    var onError: (@Sendable (Error) -> Void)? { get set }
    func requestPermission() async -> Bool
    func start(recordingURL: URL) throws
    func pause()
    func resume() throws
    func stop()
    func waitUntilDrained() async
    func finishRecording() async -> RealtimeRecordingCaptureResult?
}

final class MicrophoneCaptureController: MicrophoneCapturing, @unchecked Sendable {
    enum CaptureError: LocalizedError {
        case permissionDenied
        case invalidInputFormat
        case converterUnavailable
        case conversionFailed(String)

        var errorDescription: String? {
            switch self {
            case .permissionDenied:
                "没有麦克风权限。请在系统设置的「隐私与安全性」中允许 Multi-ASR 使用麦克风。"
            case .invalidInputFormat:
                "当前麦克风没有可用的音频输入格式。"
            case .converterUnavailable:
                "无法把麦克风音频转换为 16 kHz 单声道格式。"
            case let .conversionFailed(message):
                "麦克风音频转换失败：\(message)"
            }
        }
    }

    private let engine = AVAudioEngine()
    private let conversionQueue = DispatchQueue(
        label: "app.multi-asr.microphone-conversion",
        qos: .userInitiated
    )
    private let stateLock = NSLock()
    private var converter: AVAudioConverter?
    private var outputFormat: AVAudioFormat?
    private var tapInstalled = false
    private var running = false
    private var writer: RealtimeRecordingWriter?
    private var finishedRecording: RealtimeRecordingCaptureResult?

    var onPCM16: (@Sendable (Data) -> Void)?
    var onError: (@Sendable (Error) -> Void)?

    func requestPermission() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    func start(recordingURL: URL) throws {
        stateLock.lock()
        let alreadyRunning = running
        stateLock.unlock()
        if alreadyRunning { return }

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw CaptureError.invalidInputFormat
        }
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: inputFormat, to: target) else {
            throw CaptureError.converterUnavailable
        }
        // All recording and converter work stays on the same serial queue.
        // Setup happens before installing a tap, so no callback can race it.
        try conversionQueue.sync {
            writer = try RealtimeRecordingWriter(url: recordingURL, format: inputFormat)
            finishedRecording = nil
            self.converter = converter
            outputFormat = target
        }

        if !tapInstalled {
            input.installTap(onBus: 0, bufferSize: 2_048, format: inputFormat) { [weak self] buffer, _ in
                self?.enqueueCopy(of: buffer)
            }
            tapInstalled = true
        }
        engine.prepare()
        stateLock.lock()
        running = true
        stateLock.unlock()
        do {
            try engine.start()
        } catch {
            stop()
            throw error
        }
    }

    func pause() {
        stateLock.lock()
        let shouldPause = running
        running = false
        stateLock.unlock()
        if shouldPause { engine.pause() }
    }

    func resume() throws {
        stateLock.lock()
        let shouldResume = !running && tapInstalled
        stateLock.unlock()
        guard shouldResume else { return }
        stateLock.lock()
        running = true
        stateLock.unlock()
        do {
            try engine.start()
        } catch {
            pause()
            throw error
        }
    }

    func stop() {
        stateLock.lock()
        running = false
        let shouldRemoveTap = tapInstalled
        tapInstalled = false
        stateLock.unlock()
        engine.stop()
        if shouldRemoveTap {
            engine.inputNode.removeTap(onBus: 0)
        }
    }

    func finishRecording() async -> RealtimeRecordingCaptureResult? {
        await withCheckedContinuation { continuation in
            conversionQueue.async { [self] in
                flushConverter()
                if let writer {
                    finishedRecording = writer.finish()
                    self.writer = nil
                }
                converter = nil
                outputFormat = nil
                continuation.resume(returning: finishedRecording)
            }
        }
    }

    func waitUntilDrained() async {
        await withCheckedContinuation { continuation in
            conversionQueue.async { continuation.resume() }
        }
    }

    private func flushConverter() {
        guard let converter, let outputFormat else { return }
        // The resampler can retain a short tail. Send it before realtime.stop.
        for _ in 0..<8 {
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 2_048) else { return }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, statusPointer in
                statusPointer.pointee = .endOfStream
                return nil
            }
            if status == .error {
                onError?(CaptureError.conversionFailed(error?.localizedDescription ?? "未知错误"))
                return
            }
            if output.frameLength > 0, let channel = output.int16ChannelData?.pointee {
                onPCM16?(Data(bytes: channel, count: Int(output.frameLength) * MemoryLayout<Int16>.size))
            }
            if status == .endOfStream || output.frameLength == 0 { return }
        }
    }

    private func enqueueCopy(of buffer: AVAudioPCMBuffer) {
        // Hold the admission lock until enqueueing. stop() closes this gate before
        // queuing its drain barrier, which includes every admitted buffer.
        stateLock.lock()
        defer { stateLock.unlock() }
        guard running else { return }
        guard let copy = AVAudioPCMBuffer(
            pcmFormat: buffer.format,
            frameCapacity: buffer.frameLength
        ) else { return }
        copy.frameLength = buffer.frameLength
        let audioBufferList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        let sourceBufferList = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: buffer.audioBufferList)
        )
        for index in 0..<min(audioBufferList.count, sourceBufferList.count) {
            guard let destination = audioBufferList[index].mData,
                  let source = sourceBufferList[index].mData else { continue }
            memcpy(destination, source, Int(sourceBufferList[index].mDataByteSize))
            audioBufferList[index].mDataByteSize = sourceBufferList[index].mDataByteSize
        }

        conversionQueue.async { [weak self] in
            self?.convert(copy)
        }
    }

    private func convert(_ input: AVAudioPCMBuffer) {
        // Accepted frames must still be written and delivered after pause/stop.
        do {
            try writer?.append(input)
        } catch {
            onError?(error)
            return
        }
        guard let converter, let outputFormat else { return }

        let ratio = outputFormat.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio) + 32)
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return
        }
        let inputState = ConverterInputState()
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, statusPointer in
            if inputState.hasSuppliedInput {
                statusPointer.pointee = .noDataNow
                return nil
            }
            inputState.hasSuppliedInput = true
            statusPointer.pointee = .haveData
            return input
        }
        if status == .error {
            onError?(CaptureError.conversionFailed(conversionError?.localizedDescription ?? "未知错误"))
            return
        }
        guard output.frameLength > 0,
              let channel = output.int16ChannelData?.pointee else { return }
        onPCM16?(Data(bytes: channel, count: Int(output.frameLength) * MemoryLayout<Int16>.size))
    }
}
