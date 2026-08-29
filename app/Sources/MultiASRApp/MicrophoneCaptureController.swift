@preconcurrency import AVFoundation
import Foundation

private final class ConverterInputState: @unchecked Sendable {
    var hasSuppliedInput = false
}

final class MicrophoneCaptureController: @unchecked Sendable {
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

    var onPCM16: (@Sendable (Data) -> Void)?
    var onError: (@Sendable (Error) -> Void)?

    func requestPermission() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    func start() throws {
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
        self.converter = converter
        outputFormat = target

        if !tapInstalled {
            input.installTap(onBus: 0, bufferSize: 2_048, format: inputFormat) { [weak self] buffer, _ in
                self?.enqueueCopy(of: buffer)
            }
            tapInstalled = true
        }
        engine.prepare()
        try engine.start()
        stateLock.lock()
        running = true
        stateLock.unlock()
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
        try engine.start()
        stateLock.lock()
        running = true
        stateLock.unlock()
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
        converter = nil
        outputFormat = nil
    }

    private func enqueueCopy(of buffer: AVAudioPCMBuffer) {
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
        stateLock.lock()
        let isRunning = running
        let converter = converter
        let outputFormat = outputFormat
        stateLock.unlock()
        guard isRunning, let converter, let outputFormat else { return }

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
