import Foundation

struct RealtimeTranscriptSegment: Identifiable, Sendable {
    let id: String
    let startSeconds: Double
    let endSeconds: Double
    let text: String
    let language: String
}

struct RealtimeArchiveSnapshot: Sendable {
    let id: String
    let modelID: String
    let durationSeconds: Double
    let segments: [RealtimeTranscriptSegment]
    let recording: RealtimeRecordingMetadata?
}

enum RealtimeSessionState: String, Sendable {
    case idle
    case requestingPermission
    case loading
    case listening
    case paused
    case stopping
    case stopped
    case failed

    var label: String {
        switch self {
        case .idle: "尚未开始"
        case .requestingPermission: "正在请求麦克风权限"
        case .loading: "正在加载实时模型"
        case .listening: "正在聆听"
        case .paused: "已暂停"
        case .stopping: "正在结束"
        case .stopped: "已结束"
        case .failed: "实时转录失败"
        }
    }
}

@MainActor
final class RealtimeViewModel: ObservableObject {
    typealias HistorySessionLoader = @MainActor (String) async throws -> StoredRealtimeSession?
    @Published private(set) var state = RealtimeSessionState.idle
    @Published private(set) var stableText = ""
    @Published private(set) var partialText = ""
    @Published private(set) var segments: [RealtimeTranscriptSegment] = []
    @Published private(set) var detectedLanguage = "等待语音"
    @Published private(set) var elapsedSeconds = 0.0
    @Published private(set) var sessionID: String?
    @Published private(set) var errorMessage: String?
    @Published var selectedModelID = "qwen3-asr-0.6b-fp16"
    @Published var models: [ASRModel] = []
    @Published var modelMemoryPressure = ModelMemoryPressureLevel.unknown
    private var activeModelID = "qwen3-asr-0.6b-fp16"
    @Published private(set) var history: [RealtimeSessionSummary] = []
    @Published private(set) var selectedHistoryID: String?
    @Published private(set) var recordingMetadata: RealtimeRecordingMetadata?
    @Published private(set) var isConvertingRecording = false
    @Published private(set) var convertingRecordingSessionID: String?
    @Published private(set) var pendingArchive: RealtimeArchiveSnapshot?
    @Published private(set) var isRetryingArchive = false
    @Published private(set) var isPreparingToTerminate = false

    private let backend: BackendClient?
    private var store: TranscriptStore?
    private let capture: any MicrophoneCapturing
    private let requestMicrophonePermission: @Sendable () async -> Bool
    private let modelTasks: ModelTaskCoordinator
    private let preferences: AppPreferences
    private let recordingDirectory: URL?
    private let terminationTimeoutSeconds: TimeInterval
    private let archiveSession: (@Sendable (RealtimeArchiveSnapshot) async throws -> Void)?
    private let historySessionLoader: HistorySessionLoader?
    private var invocation: InteractiveBackendInvocation?
    private var eventTask: Task<Void, Never>?
    private var ownsModelTask = false
    private var receivedTerminalEvent = false
    private var sessionGeneration = 0
    private var historyRequestGeneration = 0
    private var historyLoadTask: Task<Void, Never>?
    private var captureControlTask: Task<Void, Never>?
    private var recordingConversionTask: Task<Void, Never>?
    private var recordingConversionInvocation: BackendInvocation?
    private var requestedRecordingFormat = "wav"
    private var keepRecordingMaster = true
    private var activeRecordingURL: URL?
    private var desiredCapturePaused = false
    private var recordingConversionCancellationRequested = false

    init(
        backend: BackendClient? = try? BackendClient(),
        store: TranscriptStore? = try? TranscriptStore.openDefault(),
        capture: any MicrophoneCapturing = MicrophoneCaptureController(),
        modelTasks: ModelTaskCoordinator,
        preferences: AppPreferences = AppPreferences(),
        recordingDirectory: URL? = nil,
        terminationTimeoutSeconds: TimeInterval = 15,
        archiveSession: (@Sendable (RealtimeArchiveSnapshot) async throws -> Void)? = nil,
        requestMicrophonePermission: (@Sendable () async -> Bool)? = nil,
        historySessionLoader: HistorySessionLoader? = nil
    ) {
        self.backend = backend
        self.store = store
        self.capture = capture
        self.requestMicrophonePermission = requestMicrophonePermission ?? {
            await capture.requestPermission()
        }
        self.modelTasks = modelTasks
        self.preferences = preferences
        self.recordingDirectory = recordingDirectory ?? (try? RealtimeRecordingFiles.defaultDirectory())
        self.terminationTimeoutSeconds = terminationTimeoutSeconds.isFinite && terminationTimeoutSeconds > 0 ? min(15, terminationTimeoutSeconds) : 15
        self.archiveSession = archiveSession
        self.historySessionLoader = historySessionLoader
        Task { await refreshHistory() }
    }

    var modelSelection: ModelSelectionPolicy.SelectionResult {
        ModelSelectionPolicy.resolve(mode: preferences.realtimeModelSelectionMode, models: models, usage: .realtime, pressure: modelMemoryPressure, manualModelID: selectedModelID)
    }

    var canStart: Bool {
        !hasPendingArchive && !isRetryingArchive && !isPreparingToTerminate && (modelSelection.canStart || modelSelection.requiresConfirmation) && (state == .idle || state == .stopped || state == .failed) && modelTasks.isIdle && recordingConversionTask == nil
    }

    var hasPendingArchive: Bool { pendingArchive != nil }
    var pendingArchiveMessage: String { "当前实时会话尚未保存到历史。文字和录音路径仍保留，请点击「重试保存」；保存成功前不能开始新会话、清空或载入其他历史。" }

    var isSessionActive: Bool {
        ownsModelTask || isConvertingRecording || [.requestingPermission, .loading, .listening, .paused, .stopping].contains(state)
    }

    var confirmedText: String {
        segments.map(\.text).joined(separator: "\n")
    }

    var latestText: String {
        if !partialText.isEmpty { return partialText }
        if !stableText.isEmpty { return stableText }
        return segments.last?.text ?? ""
    }

    func start(confirmedModelID: String? = nil) {
        guard !hasPendingArchive else { errorMessage = pendingArchiveMessage; return }
        let selection = modelSelection
        guard let taskModelID = selection.modelID,
              selection.canStart || (selection.requiresConfirmation && confirmedModelID == taskModelID) else {
            errorMessage = selection.reason ?? "当前模型不可用。"
            return
        }
        guard canStart else { return }
        activeModelID = taskModelID
        guard let backend else {
            state = .failed
            errorMessage = "找不到本地转录后端。"
            return
        }
        guard modelTasks.acquire(.realtime) else {
            errorMessage = "另一个模型任务正在运行，请先结束后再开始实时转录。"
            return
        }
        ownsModelTask = true
        invalidateHistoryLoad()
        sessionGeneration += 1
        receivedTerminalEvent = false
        state = .requestingPermission
        stableText = ""
        partialText = ""
        segments = []
        detectedLanguage = "等待语音"
        elapsedSeconds = 0
        sessionID = nil
        selectedHistoryID = nil
        errorMessage = nil
        recordingMetadata = nil
        activeRecordingURL = nil
        desiredCapturePaused = false
        requestedRecordingFormat = AppPreferences.supportedRealtimeRecordingFormats.contains(preferences.realtimeRecordingFormat) ? preferences.realtimeRecordingFormat : "wav"
        keepRecordingMaster = preferences.realtimeKeepRecordingMaster

        eventTask?.cancel()
        eventTask = Task { [weak self] in
            guard let self else { return }
            await runSession(backend: backend)
            await invocation?.waitUntilExit()
            invocation = nil
            await captureControlTask?.value
            captureControlTask = nil
            capture.stop()
            let captureResult = await capture.finishRecording()
            let recording = captureResult?.url == activeRecordingURL ? captureResult : nil
            capture.onPCM16 = nil
            capture.onError = nil
            if state == .stopping { state = .stopped }
            let archiveID = await archiveCurrentSession(recording: recording)
            eventTask = nil
            releaseModelTask()
            if let archiveID, let recordingMetadata,
               recordingMetadata.frameCount > 0,
               recordingMetadata.conversionState == .captured,
               requestedRecordingFormat != "wav", state == .stopped, !Task.isCancelled, !isPreparingToTerminate {
                // Acquire the conversion slot before yielding to another model task.
                await performRecordingConversion(sessionID: archiveID, metadata: recordingMetadata, format: requestedRecordingFormat, keepMaster: keepRecordingMaster)
            }
        }
    }

    private func runSession(backend: BackendClient) async {
        let generation = sessionGeneration
        let granted = await requestMicrophonePermission()
        guard !Task.isCancelled else { return }
        guard granted else {
            fail(MicrophoneCaptureController.CaptureError.permissionDenied)
            return
        }

        if let reason = ModelSelectionPolicy.launchBlockReason(modelID: activeModelID, models: models, pressure: modelMemoryPressure) {
            failMessage(reason)
            return
        }
        state = .loading
        let currentInvocation = backend.startInteractive(
            arguments: ["realtime.start", "--model-id", activeModelID]
        )
        invocation = currentInvocation
        capture.onPCM16 = { data in
            let message: [String: Any] = [
                "command": "audio.append",
                "sampleRate": 16_000,
                "pcm16": data.base64EncodedString(),
            ]
            guard let payload = try? JSONSerialization.data(withJSONObject: message) else { return }
            currentInvocation.sendJSON(payload)
        }
        capture.onError = { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, sessionGeneration == generation, ownsModelTask else { return }
                fail(error)
            }
        }

        do {
            for try await message in currentInvocation.events {
                guard !Task.isCancelled else { break }
                consume(message)
            }
            if !receivedTerminalEvent && state != .failed {
                fail(BackendClientError.processFailed(-1, "实时后端在完成事件前退出。"))
            }
        } catch {
            if !Task.isCancelled, state != .failed { fail(error) }
        }
    }

    func pause() {
        guard state == .listening, let invocation else { return }
        capture.pause()
        desiredCapturePaused = true
        state = .paused
        let generation = sessionGeneration
        captureControlTask = Task {
            await capture.waitUntilDrained()
            guard sessionGeneration == generation, state == .paused else { return }
            send(command: "realtime.pause", through: invocation)
        }
    }

    func resume() {
        guard state == .paused, let invocation else { return }
        let pending = captureControlTask
        let generation = sessionGeneration
        captureControlTask = Task {
            await pending?.value
            guard sessionGeneration == generation, state == .paused else { return }
            do {
                // Send resume before reopening audio admission.
                desiredCapturePaused = false
                send(command: "realtime.resume", through: invocation)
                try capture.resume()
                state = .listening
            } catch {
                fail(error)
            }
        }
    }

    func stop() {
        guard isSessionActive, state != .stopping, state != .failed, !isConvertingRecording else { return }
        if state == .requestingPermission || state == .loading {
            cancel()
            return
        }
        capture.stop()
        state = .stopping
        let pending = captureControlTask
        captureControlTask = Task {
            await pending?.value
            if desiredCapturePaused, let invocation {
                // Restore only backend admission for the resampler tail. The
                // microphone stays stopped and cannot capture additional audio.
                send(command: "realtime.resume", through: invocation)
                desiredCapturePaused = false
            }
            _ = await capture.finishRecording()
            guard state == .stopping else { return }
            if let invocation {
                send(command: "realtime.stop", through: invocation)
            } else {
                finishLocally()
            }
        }
    }

    func cancel() {
        guard eventTask != nil else { return }
        eventTask?.cancel()
        capture.stop()
        invocation?.cancel()
        receivedTerminalEvent = true
        state = .stopping
    }

    func dismissError() {
        errorMessage = nil
    }

    func clearTranscript() {
        guard !hasPendingArchive else { errorMessage = pendingArchiveMessage; return }
        guard !isSessionActive else { return }
        invalidateHistoryLoad()
        stableText = ""
        partialText = ""
        segments = []
        detectedLanguage = "等待语音"
        elapsedSeconds = 0
    }

    func refreshHistory() async {
        guard let store else { return }
        do {
            history = try await store.loadRealtimeSessions()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func loadHistory(_ summary: RealtimeSessionSummary) -> Task<Void, Never>? {
        guard !hasPendingArchive else { errorMessage = pendingArchiveMessage; return nil }
        guard !isSessionActive, !isPreparingToTerminate, let store else { return nil }
        invalidateHistoryLoad()
        let generation = sessionGeneration
        let requestGeneration = historyRequestGeneration
        let task = Task {
            defer {
                if historyRequestGeneration == requestGeneration { historyLoadTask = nil }
            }
            do {
                guard isCurrentHistoryRequest(requestGeneration, sessionGeneration: generation) else { return }
                let stored: StoredRealtimeSession?
                if let historySessionLoader {
                    stored = try await historySessionLoader(summary.id)
                } else {
                    stored = try await store.loadRealtimeSession(id: summary.id)
                }
                guard isCurrentHistoryRequest(requestGeneration, sessionGeneration: generation), let stored else { return }
                segments = stored.segments
                stableText = ""
                partialText = ""
                selectedHistoryID = summary.id
                sessionID = summary.id
                selectedModelID = summary.modelID
                elapsedSeconds = summary.durationSeconds
                recordingMetadata = stored.summary.recording
                detectedLanguage = stored.segments.last?.language ?? "未知"
                state = .stopped
            } catch {
                guard isCurrentHistoryRequest(requestGeneration, sessionGeneration: generation) else { return }
                errorMessage = error.localizedDescription
            }
        }
        historyLoadTask = task
        return task
    }

    private func invalidateHistoryLoad() {
        historyRequestGeneration &+= 1
        historyLoadTask?.cancel()
        historyLoadTask = nil
    }

    private func isCurrentHistoryRequest(_ requestGeneration: Int, sessionGeneration generation: Int) -> Bool {
        !Task.isCancelled && !isSessionActive && !hasPendingArchive && !isPreparingToTerminate
            && sessionGeneration == generation && historyRequestGeneration == requestGeneration
    }

    private func consume(_ message: BackendMessage) {
        guard state != .failed else { return }
        switch message.event {
        case "realtime.loading":
            state = .loading
            sessionID = message["sessionId"]?.stringValue
        case "realtime.started":
            guard activeRecordingURL == nil, state != .stopping else { return }
            sessionID = message["sessionId"]?.stringValue
            do {
                guard let recordingDirectory else { throw RealtimeRecordingError.conversionFailed("无法创建录音保存目录。") }
                let masterURL = RealtimeRecordingFiles.newMasterURL(in: recordingDirectory)
                activeRecordingURL = masterURL
                try capture.start(recordingURL: masterURL)
                state = .listening
            } catch {
                fail(error)
            }
        case "realtime.partial":
            stableText = message["stableText"]?.stringValue ?? ""
            partialText = message["text"]?.stringValue ?? ""
            updateCommonFields(message)
        case "realtime.segment":
            let index = message["segmentIndex"]?.intValue ?? segments.count
            let start = message["startSeconds"]?.doubleValue ?? elapsedSeconds
            let text = message["text"]?.stringValue ?? ""
            segments.append(
                RealtimeTranscriptSegment(
                    id: "\(sessionID ?? "session")-\(index)",
                    startSeconds: start,
                    endSeconds: message["endSeconds"]?.doubleValue ?? start,
                    text: text,
                    language: message["language"]?.stringValue ?? "unknown"
                )
            )
            stableText = ""
            partialText = ""
            updateCommonFields(message)
        case "realtime.paused":
            if state != .stopping, desiredCapturePaused { state = .paused }
            updateCommonFields(message)
        case "realtime.resumed":
            if state != .stopping, !desiredCapturePaused { state = .listening }
            updateCommonFields(message)
        case "realtime.complete", "realtime.canceled":
            receivedTerminalEvent = true
            capture.stop()
            state = .stopping
            updateCommonFields(message)
        case "realtime.error":
            receivedTerminalEvent = true
            failMessage(message.errorMessage ?? "实时转录失败。")
        default:
            break
        }
    }

    private func updateCommonFields(_ message: BackendMessage) {
        if let language = message["language"]?.stringValue,
           !language.isEmpty, language != "unknown" {
            detectedLanguage = language
        }
        if let seconds = message["audioSeconds"]?.doubleValue {
            elapsedSeconds = seconds
        }
    }

    private func send(command: String, through invocation: InteractiveBackendInvocation) {
        guard let payload = try? JSONSerialization.data(
            withJSONObject: ["command": command]
        ) else { return }
        invocation.sendJSON(payload)
    }

    private func fail(_ error: Error) {
        failMessage(error.localizedDescription)
    }

    private func failMessage(_ message: String) {
        capture.stop()
        invocation?.cancel()
        receivedTerminalEvent = true
        state = .failed
        errorMessage = message
    }

    private func finishLocally() {
        receivedTerminalEvent = true
        state = .stopping
    }

    private func archiveCurrentSession(recording: RealtimeRecordingCaptureResult?) async -> String? {
        if let recording {
            recordingMetadata = RealtimeRecordingMetadata(masterPath: recording.url.path, exportPath: requestedRecordingFormat == "wav" ? recording.url.path : nil, requestedFormat: requestedRecordingFormat, conversionState: recording.errorMessage == nil ? (requestedRecordingFormat == "wav" ? .completed : .captured) : .failed, conversionError: recording.errorMessage, sampleRate: recording.sampleRate, channelCount: recording.channelCount, frameCount: recording.frameCount)
            elapsedSeconds = max(elapsedSeconds, recordingMetadata?.durationSeconds ?? 0)
        }
        guard !segments.isEmpty || recordingMetadata != nil else { return nil }
        let archiveID = sessionID ?? UUID().uuidString
        sessionID = archiveID
        let snapshot = RealtimeArchiveSnapshot(id: archiveID, modelID: activeModelID, durationSeconds: elapsedSeconds, segments: segments, recording: recordingMetadata)
        pendingArchive = snapshot
        do {
            try await saveArchiveSnapshot(snapshot)
            pendingArchive = nil
            await refreshHistory()
            return archiveID
        } catch {
            errorMessage = "实时会话保存失败：\(error.localizedDescription)。\(pendingArchiveMessage)"
            return nil
        }
    }

    @discardableResult
    func retryPendingArchive() async -> Bool {
        guard let snapshot = pendingArchive else { return true }
        guard !isSessionActive, !isRetryingArchive else { return false }
        isRetryingArchive = true
        defer { isRetryingArchive = false }
        do {
            try await saveArchiveSnapshot(snapshot)
            pendingArchive = nil
            errorMessage = nil
            await refreshHistory()
            return true
        } catch {
            errorMessage = "实时会话保存失败：\(error.localizedDescription)。\(pendingArchiveMessage)"
            return false
        }
    }

    private func saveArchiveSnapshot(_ snapshot: RealtimeArchiveSnapshot) async throws {
        if let archiveSession {
            try await archiveSession(snapshot)
            return
        }
        if store == nil { store = try TranscriptStore.openDefault() }
        guard let store else { throw TranscriptStoreError.database("无法打开实时历史数据库，当前会话尚未保存。") }
        try await store.saveRealtimeSession(id: snapshot.id, modelID: snapshot.modelID, durationSeconds: snapshot.durationSeconds, segments: snapshot.segments, recording: snapshot.recording)
    }

    /// Finish the microphone queue and archive before the application can exit.
    /// The model lock may be released while an unsuccessful archive stays protected.
    func prepareForTermination() async -> Bool {
        invalidateHistoryLoad()
        let alreadyPending = hasPendingArchive
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(terminationTimeoutSeconds))
        isPreparingToTerminate = true
        defer { isPreparingToTerminate = false }
        if isConvertingRecording { cancelRecordingConversion() }
        if isSessionActive, !isConvertingRecording { stop() }
        // Awaiting Task.value directly cannot be timed out without waiting for
        // the same stalled worker again. Observe its actual cleanup instead.
        while eventTask != nil || recordingConversionTask != nil || isConvertingRecording || ownsModelTask || isRetryingArchive {
            guard clock.now < deadline else {
                errorMessage = "实时任务仍在收尾，已取消退出，窗口已恢复操作。音频排空和保存会继续，请稍后重试退出；当前任务结束前不能开始新会话。"
                return false
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard !isSessionActive else {
            errorMessage = "实时会话尚未结束，已取消退出。请先停止当前会话后重试。"
            return false
        }
        if hasPendingArchive {
            if alreadyPending { return await retryPendingArchive() }
            errorMessage = "已取消退出。\(pendingArchiveMessage)"
            return false
        }
        return true
    }

    var currentRecordingURL: URL? { recordingMetadata?.preferredFileURL }
    var canConvertRecordings: Bool {
        !hasPendingArchive && !isPreparingToTerminate && !isSessionActive && modelTasks.isIdle && backend != nil && recordingConversionTask == nil
    }

    func convertRecording(sessionID: String, format: String? = nil) {
        guard canConvertRecordings, let store else { return }
        let selectedFormat = format ?? preferences.realtimeRecordingFormat
        guard AppPreferences.supportedRealtimeRecordingFormats.contains(selectedFormat) else { return }
        let keepMaster = preferences.realtimeKeepRecordingMaster
        recordingConversionTask = Task {
            defer { recordingConversionTask = nil }
            do {
                guard let stored = try await store.loadRealtimeSession(id: sessionID), let metadata = stored.summary.recording else { return }
                guard !isSessionActive else { return }
                await performRecordingConversion(sessionID: sessionID, metadata: metadata, format: selectedFormat, keepMaster: keepMaster)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func cancelRecordingConversion() {
        recordingConversionCancellationRequested = true
        recordingConversionTask?.cancel()
        recordingConversionInvocation?.cancel()
    }

    private func performRecordingConversion(sessionID: String, metadata: RealtimeRecordingMetadata, format: String, keepMaster: Bool) async {
        guard let store, let backend, modelTasks.acquire(.recordingConversion) else { return }
        isConvertingRecording = true
        convertingRecordingSessionID = sessionID
        recordingConversionCancellationRequested = false
        var recording = metadata
        recording.requestedFormat = format
        recording.conversionState = .converting
        recording.conversionError = nil
        if self.sessionID == sessionID { recordingMetadata = recording }
        let source = URL(fileURLWithPath: metadata.masterPath)
        // Later conversions use the active session directory when the master
        // has already been moved to the recoverable deprecated directory.
        let outputReference = URL(fileURLWithPath: metadata.exportPath ?? metadata.masterPath)
        let output = format == "wav" ? source : RealtimeRecordingFiles.newExportURL(masterURL: outputReference, format: format)
        var backendInvocation: BackendInvocation?
        do {
            guard FileManager.default.fileExists(atPath: source.path) else { throw RealtimeRecordingError.missingMaster }
            try await store.updateRealtimeRecording(id: sessionID, recording: recording)
            guard !Task.isCancelled, !recordingConversionCancellationRequested else { throw CancellationError() }
            if format != "wav" {
                let conversion = backend.start(arguments: ["recording.convert", source.path, "--format", format, "--output", output.path])
                backendInvocation = conversion
                recordingConversionInvocation = conversion
                var completed = false
                for try await message in conversion.events {
                    if message.event == "recording.convert.error" { throw RealtimeRecordingError.conversionFailed(message.errorMessage ?? "未知错误") }
                    if message.event == "recording.convert.result" {
                        guard message["path"]?.stringValue == output.path, message["format"]?.stringValue == format else {
                            throw RealtimeRecordingError.conversionFailed("后端返回的录音路径或格式不匹配。")
                        }
                        completed = true
                    }
                }
                await conversion.waitUntilExit()
                guard !Task.isCancelled, !recordingConversionCancellationRequested else { throw CancellationError() }
                guard completed, FileManager.default.fileExists(atPath: output.path) else {
                    throw RealtimeRecordingError.conversionFailed("未收到完整的转换结果。")
                }
            }
            recording.exportPath = output.path
            recording.conversionState = .completed
            // Persist the successful target before moving the master. No failed
            // conversion changes or removes the original capture.
            try await store.updateRealtimeRecording(id: sessionID, recording: recording)
            if !keepMaster, format != "wav", !source.pathComponents.contains("__deprecated"), let recordingDirectory {
                do {
                    let archived = try RealtimeRecordingFiles.deprecateMaster(source, in: recordingDirectory)
                    recording.masterPath = archived.path
                    do {
                        try await store.updateRealtimeRecording(id: sessionID, recording: recording)
                    } catch {
                        // The database still points at source. Restore that path
                        // if the new location cannot be persisted.
                        do {
                            try FileManager.default.moveItem(at: archived, to: source)
                            recording.masterPath = source.path
                        } catch {
                            // Keep the actual path in memory and retry the metadata
                            // write below. The audio remains recoverable either way.
                            recording.masterPath = archived.path
                        }
                        throw error
                    }
                } catch {
                    recording.conversionError = "目标录音已保存，母版位置更新失败，母版仍保留于\(recording.masterPath)：\(error.localizedDescription)"
                }
            }
        } catch {
            backendInvocation?.cancel()
            await backendInvocation?.waitUntilExit()
            recording.conversionState = .failed
            recording.conversionError = error is CancellationError ? "格式转换已取消，母版已保留。" : error.localizedDescription
            errorMessage = recording.conversionError
        }
        do {
            try await store.updateRealtimeRecording(id: sessionID, recording: recording)
        } catch {
            errorMessage = "录音仍保留在磁盘，但历史信息更新失败：\(error.localizedDescription)"
        }
        if self.sessionID == sessionID { recordingMetadata = recording }
        await refreshHistory()
        recordingConversionInvocation = nil
        convertingRecordingSessionID = nil
        isConvertingRecording = false
        modelTasks.release(.recordingConversion)
    }

    private func releaseModelTask() {
        guard ownsModelTask else { return }
        ownsModelTask = false
        modelTasks.release(.realtime)
    }
}
