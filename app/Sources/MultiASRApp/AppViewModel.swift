import Foundation

struct TranscriptSegment: Identifiable, Sendable {
    let id: String
    let startSeconds: Double
    let endSeconds: Double
    var text: String
    let language: String
    var isActive = false
}

struct ASRModel: Identifiable, Sendable {
    let id: String
    let displayName: String
    let downloadState: String
    let validationState: String

    var isAvailable: Bool { downloadState == "available" }
}

@MainActor
final class AppViewModel: ObservableObject {
    @Published var importedURL: URL?
    @Published var mediaDurationSeconds = 0.0
    @Published var selectionStart = "00:00:00.000"
    @Published var selectionEnd = "00:00:00.000"
    @Published var segments: [TranscriptSegment] = []
    @Published private(set) var activeSegmentID: String?
    @Published var models: [ASRModel] = []
    @Published var selectedModelID = "qwen3-asr-0.6b-fp16"
    @Published var taskState = "等待文件"
    @Published var progress = 0.0
    @Published var isWorking = false
    @Published var errorMessage: String?
    @Published private(set) var saveState = "未保存"
    @Published private(set) var revisions: [RevisionSummary] = []

    private let backend: BackendClient?
    private let store: TranscriptStore?
    private var documentID: String?
    private var autosaveTask: Task<Void, Never>?
    private var revisionTask: Task<Void, Never>?
    private var transcriptionInvocation: BackendInvocation?
    private var cancellationRequested = false

    init() {
        do {
            backend = try BackendClient()
        } catch {
            backend = nil
            errorMessage = error.localizedDescription
        }
        do {
            store = try TranscriptStore.openDefault()
        } catch {
            store = nil
            if errorMessage == nil { errorMessage = error.localizedDescription }
        }
        Task { await refreshModels() }
    }

    func importFile(_ url: URL) {
        autosaveTask?.cancel()
        revisionTask?.cancel()
        importedURL = url
        documentID = nil
        mediaDurationSeconds = 0
        selectionStart = Self.formatTimestamp(0)
        selectionEnd = "读取时长中"
        segments = []
        revisions = []
        activeSegmentID = nil
        progress = 0
        saveState = "读取记录"
        taskState = "读取文件"
        errorMessage = nil

        Task {
            await probeAndOpen(url)
        }
    }

    func refreshModels() async {
        guard let backend else { return }
        do {
            for try await message in backend.events(arguments: ["model.list"]) {
                if message.event == "model.list.result" {
                    models = message["models"]?.arrayValue?.compactMap(Self.decodeModel) ?? []
                    if !models.contains(where: { $0.id == selectedModelID && $0.isAvailable }),
                       let available = models.first(where: \.isAvailable) {
                        selectedModelID = available.id
                    }
                } else if message.event.hasSuffix(".error") {
                    errorMessage = message.errorMessage ?? "读取模型目录失败。"
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func startTranscription() {
        guard let backend, let importedURL else { return }
        guard let start = Self.parseTimestamp(selectionStart),
              let end = Self.parseTimestamp(selectionEnd),
              start >= 0, end > start,
              mediaDurationSeconds == 0 || end <= mediaDurationSeconds else {
            errorMessage = "请输入文件时长范围内的有效开始和结束时间。"
            return
        }

        autosaveTask?.cancel()
        revisionTask?.cancel()
        cancellationRequested = false
        isWorking = true
        progress = 0
        taskState = "正在转录"
        errorMessage = nil

        Task {
            defer {
                transcriptionInvocation = nil
                isWorking = false
            }
            if !segments.isEmpty {
                await createRevision(reason: "重新转录前")
            }
            segments = []
            activeSegmentID = nil
            await saveWorkingCopy()
            guard !cancellationRequested else {
                taskState = "已取消"
                return
            }

            let accessed = importedURL.startAccessingSecurityScopedResource()
            defer {
                if accessed { importedURL.stopAccessingSecurityScopedResource() }
            }
            do {
                let arguments = [
                    "transcription.start", importedURL.path,
                    "--model-id", selectedModelID,
                    "--start-seconds", String(start),
                    "--end-seconds", String(end),
                ]
                let invocation = backend.start(arguments: arguments)
                transcriptionInvocation = invocation
                if cancellationRequested { invocation.cancel() }
                for try await message in invocation.events {
                    consumeTranscription(message)
                }
            } catch {
                if cancellationRequested {
                    taskState = "已取消"
                } else {
                    taskState = "转录失败"
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    func cancelTranscription() {
        guard isWorking else { return }
        cancellationRequested = true
        taskState = "正在取消"
        transcriptionInvocation?.cancel()
    }

    func updateSegmentText(id: String, text: String) {
        guard let index = segments.firstIndex(where: { $0.id == id }),
              segments[index].text != text else { return }
        segments[index].text = text
        scheduleAutosave()
        scheduleRevision()
    }

    func commitPendingRevision() {
        autosaveTask?.cancel()
        revisionTask?.cancel()
        Task {
            await saveWorkingCopy()
            await createRevision(reason: "文字编辑")
        }
    }

    func restoreRevision(_ revision: RevisionSummary) {
        guard let store, let documentID else { return }
        autosaveTask?.cancel()
        revisionTask?.cancel()
        saveState = "正在恢复"
        Task {
            do {
                let restored = try await store.restoreRevision(
                    documentID: documentID,
                    revisionID: revision.id
                )
                segments = restored.segments
                activeSegmentID = nil
                revisions.insert(restored.createdRevision, at: 0)
                saveState = "已保存"
            } catch {
                saveState = "保存失败"
                errorMessage = error.localizedDescription
            }
        }
    }

    func updateActiveSegment(at seconds: Double) {
        let nextID = Self.activeSegmentID(in: segments, at: seconds)
        guard nextID != activeSegmentID else { return }
        activeSegmentID = nextID
        for index in segments.indices {
            segments[index].isActive = segments[index].id == nextID
        }
    }

    var selectedModel: ASRModel? {
        models.first(where: { $0.id == selectedModelID })
    }

    var activeSegment: TranscriptSegment? {
        guard let activeSegmentID else { return nil }
        return segments.first(where: { $0.id == activeSegmentID })
    }

    var canTranscribe: Bool {
        importedURL != nil && selectedModel?.isAvailable == true && !isWorking && documentID != nil
    }

    var parsedSelectionStart: Double {
        Self.parseTimestamp(selectionStart) ?? 0
    }

    var parsedSelectionEnd: Double {
        Self.parseTimestamp(selectionEnd) ?? mediaDurationSeconds
    }

    nonisolated static func activeSegmentID(in segments: [TranscriptSegment], at seconds: Double) -> String? {
        segments.last(where: { $0.startSeconds <= seconds })?.id
    }

    private func probeAndOpen(_ url: URL) async {
        guard let backend else { return }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            for try await message in backend.events(arguments: ["file.probe", url.path]) {
                if message.event == "file.probe.result",
                   let file = message["file"]?.objectValue,
                   let duration = file["durationSeconds"]?.doubleValue {
                    mediaDurationSeconds = duration
                    selectionEnd = Self.formatTimestamp(duration)
                    if let store {
                        let stored = try await store.openDocument(url: url, durationSeconds: duration)
                        documentID = stored.id
                        segments = stored.segments
                        revisions = stored.revisions
                        saveState = "已保存"
                    } else {
                        saveState = "保存不可用"
                    }
                    taskState = "准备就绪"
                } else if message.event.hasSuffix(".error") {
                    taskState = "文件不可用"
                    saveState = "未保存"
                    errorMessage = message.errorMessage ?? "无法读取媒体文件。"
                }
            }
        } catch {
            taskState = "文件不可用"
            saveState = "未保存"
            errorMessage = error.localizedDescription
        }
    }

    private func consumeTranscription(_ message: BackendMessage) {
        switch message.event {
        case "transcription.started":
            taskState = "模型正在处理"
        case "transcription.progress":
            if let value = message["progress"]?.doubleValue {
                progress = value > 1 ? value / 100 : value
            } else if let processed = message["processedAudioSeconds"]?.doubleValue,
                      let duration = message["audioDurationSeconds"]?.doubleValue,
                      duration > 0 {
                progress = processed / duration
            }
        case "transcription.segment":
            let start = message["startSeconds"]?.doubleValue ?? 0
            let end = message["endSeconds"]?.doubleValue ?? start
            let index = message["segmentIndex"]?.intValue ?? segments.count
            segments.append(
                TranscriptSegment(
                    id: "\(index)-\(start)",
                    startSeconds: start,
                    endSeconds: end,
                    text: message["text"]?.stringValue ?? "",
                    language: message["language"]?.stringValue ?? "自动"
                )
            )
            scheduleAutosave()
        case "transcription.complete":
            progress = 1
            taskState = "转录完成"
            autosaveTask?.cancel()
            Task {
                await saveWorkingCopy()
                await createRevision(reason: "模型转录")
            }
        case "transcription.canceled":
            taskState = "已取消"
            autosaveTask?.cancel()
            Task {
                await saveWorkingCopy()
                await createRevision(reason: "取消转录")
            }
        case "transcription.error":
            taskState = "转录失败"
            errorMessage = message.errorMessage ?? "转录失败。"
        default:
            break
        }
    }

    private func scheduleAutosave() {
        autosaveTask?.cancel()
        saveState = "等待保存"
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await self?.saveWorkingCopy()
        }
    }

    private func scheduleRevision() {
        revisionTask?.cancel()
        revisionTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            await saveWorkingCopy()
            await createRevision(reason: "文字编辑")
        }
    }

    private func saveWorkingCopy() async {
        guard let store, let documentID else { return }
        autosaveTask = nil
        saveState = "正在保存"
        do {
            try await store.replaceSegments(documentID: documentID, segments: segments)
            saveState = "已保存"
        } catch {
            saveState = "保存失败"
            errorMessage = error.localizedDescription
        }
    }

    private func createRevision(reason: String) async {
        guard let store, let documentID, !segments.isEmpty else { return }
        do {
            let revision = try await store.createRevision(
                documentID: documentID,
                segments: segments,
                reason: reason
            )
            revisions.insert(revision, at: 0)
        } catch {
            saveState = "保存失败"
            errorMessage = error.localizedDescription
        }
    }

    private static func decodeModel(_ value: JSONValue) -> ASRModel? {
        guard let object = value.objectValue,
              let id = object["id"]?.stringValue,
              let displayName = object["displayName"]?.stringValue else { return nil }
        return ASRModel(
            id: id,
            displayName: displayName,
            downloadState: object["downloadState"]?.stringValue ?? "unknown",
            validationState: object["validationState"]?.stringValue ?? "unverified"
        )
    }

    static func formatTimestamp(_ seconds: Double) -> String {
        let milliseconds = max(0, Int((seconds * 1_000).rounded()))
        let hours = milliseconds / 3_600_000
        let minutes = (milliseconds / 60_000) % 60
        let wholeSeconds = (milliseconds / 1_000) % 60
        let remainder = milliseconds % 1_000
        return String(format: "%02d:%02d:%02d.%03d", hours, minutes, wholeSeconds, remainder)
    }

    static func parseTimestamp(_ value: String) -> Double? {
        let parts = value.split(separator: ":")
        guard parts.count == 3,
              let hours = Double(parts[0]),
              let minutes = Double(parts[1]),
              let seconds = Double(parts[2]),
              hours >= 0,
              minutes >= 0, minutes < 60,
              seconds >= 0, seconds < 60 else { return nil }
        return hours * 3_600 + minutes * 60 + seconds
    }
}
