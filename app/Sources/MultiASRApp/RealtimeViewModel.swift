import Foundation

struct RealtimeTranscriptSegment: Identifiable, Sendable {
    let id: String
    let startSeconds: Double
    let endSeconds: Double
    let text: String
    let language: String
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
    @Published private(set) var state = RealtimeSessionState.idle
    @Published private(set) var stableText = ""
    @Published private(set) var partialText = ""
    @Published private(set) var segments: [RealtimeTranscriptSegment] = []
    @Published private(set) var detectedLanguage = "等待语音"
    @Published private(set) var elapsedSeconds = 0.0
    @Published private(set) var sessionID: String?
    @Published private(set) var errorMessage: String?
    @Published var selectedModelID = "qwen3-asr-0.6b-fp16"
    @Published private(set) var history: [RealtimeSessionSummary] = []
    @Published private(set) var selectedHistoryID: String?

    private let backend: BackendClient?
    private let store: TranscriptStore?
    private let capture: MicrophoneCaptureController
    private let requestMicrophonePermission: @Sendable () async -> Bool
    private let modelTasks: ModelTaskCoordinator
    private var invocation: InteractiveBackendInvocation?
    private var eventTask: Task<Void, Never>?
    private var ownsModelTask = false
    private var receivedTerminalEvent = false
    private var sessionGeneration = 0

    init(
        backend: BackendClient? = try? BackendClient(),
        store: TranscriptStore? = try? TranscriptStore.openDefault(),
        capture: MicrophoneCaptureController = MicrophoneCaptureController(),
        modelTasks: ModelTaskCoordinator,
        requestMicrophonePermission: (@Sendable () async -> Bool)? = nil
    ) {
        self.backend = backend
        self.store = store
        self.capture = capture
        self.requestMicrophonePermission = requestMicrophonePermission ?? {
            await capture.requestPermission()
        }
        self.modelTasks = modelTasks
        Task { await refreshHistory() }
    }

    var canStart: Bool {
        (state == .idle || state == .stopped || state == .failed) && modelTasks.isIdle
    }

    var isSessionActive: Bool {
        ownsModelTask || [.requestingPermission, .loading, .listening, .paused, .stopping].contains(state)
    }

    var confirmedText: String {
        segments.map(\.text).joined(separator: "\n")
    }

    var latestText: String {
        if !partialText.isEmpty { return partialText }
        if !stableText.isEmpty { return stableText }
        return segments.last?.text ?? ""
    }

    func start() {
        guard canStart else { return }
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

        eventTask?.cancel()
        eventTask = Task { [weak self] in
            guard let self else { return }
            await runSession(backend: backend)
            await invocation?.waitUntilExit()
            invocation = nil
            eventTask = nil
            capture.onPCM16 = nil
            capture.onError = nil
            if state == .stopping { state = .stopped }
            archiveCurrentSession()
            releaseModelTask()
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

        state = .loading
        let currentInvocation = backend.startInteractive(
            arguments: ["realtime.start", "--model-id", selectedModelID]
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
        state = .paused
        send(command: "realtime.pause", through: invocation)
    }

    func resume() {
        guard state == .paused, let invocation else { return }
        do {
            try capture.resume()
            state = .listening
            send(command: "realtime.resume", through: invocation)
        } catch {
            fail(error)
        }
    }

    func stop() {
        guard isSessionActive, state != .stopping, state != .failed else { return }
        if state == .requestingPermission || state == .loading {
            cancel()
            return
        }
        capture.stop()
        state = .stopping
        guard let invocation else {
            finishLocally()
            return
        }
        send(command: "realtime.stop", through: invocation)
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
        guard !isSessionActive else { return }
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

    func loadHistory(_ summary: RealtimeSessionSummary) {
        guard !isSessionActive, let store else { return }
        let generation = sessionGeneration
        Task {
            do {
                guard let stored = try await store.loadRealtimeSession(id: summary.id) else { return }
                guard !isSessionActive, sessionGeneration == generation else { return }
                segments = stored.segments
                stableText = ""
                partialText = ""
                selectedHistoryID = summary.id
                sessionID = summary.id
                selectedModelID = summary.modelID
                elapsedSeconds = summary.durationSeconds
                detectedLanguage = stored.segments.last?.language ?? "未知"
                state = .stopped
            } catch {
                guard !isSessionActive, sessionGeneration == generation else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func consume(_ message: BackendMessage) {
        guard state != .failed else { return }
        switch message.event {
        case "realtime.loading":
            state = .loading
            sessionID = message["sessionId"]?.stringValue
        case "realtime.started":
            sessionID = message["sessionId"]?.stringValue
            do {
                try capture.start()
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
            state = .paused
            updateCommonFields(message)
        case "realtime.resumed":
            state = .listening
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

    private func archiveCurrentSession() {
        guard let store, !segments.isEmpty else { return }
        let archiveID = sessionID ?? UUID().uuidString
        let snapshot = segments
        let modelID = selectedModelID
        let duration = elapsedSeconds
        Task {
            do {
                try await store.saveRealtimeSession(
                    id: archiveID,
                    modelID: modelID,
                    durationSeconds: duration,
                    segments: snapshot
                )
                await refreshHistory()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func releaseModelTask() {
        guard ownsModelTask else { return }
        ownsModelTask = false
        modelTasks.release(.realtime)
    }
}
