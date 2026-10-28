import Foundation

struct TranscriptSegment: Identifiable, Sendable, Equatable {
    let id: String
    var startSeconds: Double
    var endSeconds: Double
    var text: String
    let language: String
    var timingState: TranscriptTimingState = .aligned
    var isActive = false
}

struct ASRModel: Identifiable, Sendable {
    let id: String
    let displayName: String
    let kind: String
    let downloadState: String
    let validationState: String
    let expectedDownloadBytes: Int
    let enabled: Bool
    let supportsStreaming: Bool
    let roles: [String]

    var isAvailable: Bool { downloadState == "available" }
    var canDownload: Bool { !isAvailable && (enabled || kind == "aligner") }
    var canDelete: Bool { downloadState == "available" || downloadState == "incomplete" }
}

enum TimeDisplayPrecision: Int, CaseIterable, Identifiable {
    case seconds = 1
    case hundredMilliseconds = 10
    case tenMilliseconds = 100
    case milliseconds = 1_000

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .seconds: "1 秒"
        case .hundredMilliseconds: "100 毫秒"
        case .tenMilliseconds: "10 毫秒"
        case .milliseconds: "1 毫秒"
        }
    }

    var fractionDigits: Int {
        switch self {
        case .seconds: 0
        case .hundredMilliseconds: 1
        case .tenMilliseconds: 2
        case .milliseconds: 3
        }
    }
}

@MainActor
final class AppViewModel: ObservableObject {
    @Published var importedURL: URL?
    @Published var mediaDurationSeconds = 0.0
    @Published private(set) var mediaAudioStreamCount = 0
    @Published private(set) var mediaVideoStreamCount = 0
    @Published private(set) var mediaProbeReady = false
    @Published private(set) var audioTracks: [MediaAudioTrack] = []
    @Published private(set) var selectedAudioStreamIndex: Int?
    @Published private(set) var isChangingAudioStream = false
    @Published private(set) var audioStreamStatus = "尚未选择音轨"
    @Published var selectionStart = "00:00:00.000"
    @Published var selectionEnd = "00:00:00.000"
    @Published var segments: [TranscriptSegment] = []
    @Published private(set) var activeSegmentID: String?
    @Published var models: [ASRModel] = []
    @Published var selectedModelID = "qwen3-asr-0.6b-fp16"
    @Published var modelMemoryPressure = ModelMemoryPressureLevel.unknown
    private(set) var transcriptionModelID: String?
    @Published var taskState = "等待文件"
    @Published var progress = 0.0
    @Published private(set) var waveformSamples: [Double] = []
    @Published private(set) var overviewWaveformSamples: [Double] = []
    @Published private(set) var waveformPeakAmplitude = 0.0
    @Published private(set) var overviewWaveformPeakAmplitude = 0.0
    @Published private(set) var waveformRangeStart = 0.0
    @Published private(set) var waveformRangeEnd = 0.0
    @Published private(set) var waveformState = "尚未读取"
    @Published var isWorking = false
    @Published var errorMessage: String?
    @Published private(set) var saveState = "未保存"
    @Published var hasUserEdits = false
    @Published private(set) var revisions: [RevisionSummary] = []
    @Published var words: [WordTiming] = []
    @Published var sentenceBoundaries: [String: ProjectTextBoundary] = [:]
    @Published private(set) var alignmentState = "未对齐"
    @Published private(set) var isAligning = false
    @Published private(set) var exportTimeline: String
    @Published private(set) var exportFormat: String
    @Published private(set) var exportState = "尚未导出"
    @Published private(set) var isExporting = false
    @Published private(set) var exportedFiles: [String] = []
    @Published private(set) var downloadingModelID: String?
    @Published private(set) var deletingModelID: String?
    @Published private(set) var modelDownloadState = "尚未下载"

    private let backend: BackendClient?
    let store: TranscriptStore?
    private let modelTasks: ModelTaskCoordinator
    private let preferences: AppPreferences
    private let waveformCache: WaveformCache
    let undoManager: UndoManager
    @Published var documentID: String?
    private var autosaveTask: Task<Void, Never>?
    private var revisionTask: Task<Void, Never>?
    private var transcriptionInvocation: BackendInvocation?
    private var transcriptionTask: Task<Void, Never>?
    private var waveformInvocation: BackendInvocation?
    private var waveformTask: Task<Void, Never>?
    private var waveformRequestGeneration = 0
    private var mediaImportRequestID = UUID()
    private var mediaImportTask: Task<Void, Never>?
    private var mediaImportInvocation: BackendInvocation?
    private var requestedAudioStreamIndex: Int?
    private var audioSelectionGeneration = 0
    private var projectImportRequestID = UUID()
    private var cancellationRequested = false
    private var pendingTextEditSnapshot: TranscriptEditSnapshot?
    private var immediateEditSnapshot: TranscriptEditSnapshot?

    private struct TranscriptEditSnapshot: Equatable {
        var segments: [TranscriptSegment]
        var words: [WordTiming]
        var sentenceBoundaries: [String: ProjectTextBoundary]
        var hasUserEdits: Bool
        var alignmentState: String
    }

    init(
        modelTasks: ModelTaskCoordinator = ModelTaskCoordinator(),
        preferences: AppPreferences = AppPreferences(),
        undoManager: UndoManager = UndoManager()
    ) {
        self.modelTasks = modelTasks
        self.preferences = preferences
        self.undoManager = undoManager
        waveformCache = WaveformCache(preferences: preferences)
        exportFormat = preferences.exportFormat
        exportTimeline = preferences.exportTimeline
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

    init(
        backend: BackendClient,
        store: TranscriptStore,
        modelTasks: ModelTaskCoordinator = ModelTaskCoordinator(),
        preferences: AppPreferences = AppPreferences(),
        undoManager: UndoManager = UndoManager(),
        waveformCacheDirectory: URL? = nil
    ) {
        self.backend = backend
        self.store = store
        self.modelTasks = modelTasks
        self.preferences = preferences
        self.undoManager = undoManager
        waveformCache = WaveformCache(preferences: preferences, cacheDirectory: waveformCacheDirectory)
        exportFormat = preferences.exportFormat
        exportTimeline = preferences.exportTimeline
        Task { await refreshModels() }
    }

    func validateMediaForImport(_ url: URL) async -> Bool {
        guard let backend else {
            errorMessage = "本地后端不可用，无法检查媒体。"
            return false
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            for try await message in backend.events(arguments: ["file.probe", url.path]) {
                if message.event == "file.probe.result",
                   let file = message["file"]?.objectValue {
                    let audioCount = file["audioStreamCount"]?.intValue ?? 0
                    let videoCount = file["videoStreamCount"]?.intValue ?? 0
                    guard audioCount > 0 || videoCount > 0 else {
                        errorMessage = "所选文件不包含可读取的音频或视频流。"
                        return false
                    }
                    return true
                }
                if message.event.hasSuffix(".error") {
                    errorMessage = message.errorMessage ?? "无法读取所选媒体。"
                    return false
                }
            }
            errorMessage = "媒体检查未返回结果。"
            return false
        } catch {
            errorMessage = "媒体检查失败：\(error.localizedDescription)"
            return false
        }
    }

    func beginProjectImportRequest() -> UUID {
        projectImportRequestID = UUID()
        return projectImportRequestID
    }

    func isCurrentProjectImportRequest(_ requestID: UUID) -> Bool {
        !Task.isCancelled && projectImportRequestID == requestID
    }

    var mediaImportToken: UUID { mediaImportRequestID }

    func validateProjectMedia(_ url: URL, audioStreamIndex: Int?) async throws {
        guard let backend else { throw BackendClientError.configurationMissing }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let invocation = backend.start(arguments: ["file.probe", url.path])
        try await withTaskCancellationHandler {
            do {
                var receivedProbe = false
                for try await message in invocation.events {
                    try Task.checkCancellation()
                    if message.event == "file.probe.result", let file = message["file"]?.objectValue {
                        guard file["durationSeconds"]?.doubleValue != nil else {
                            throw PlaybackPreparationError.failed("工程媒体未返回有效时长。")
                        }
                        guard (file["audioStreamCount"]?.intValue ?? 0) > 0
                            || (file["videoStreamCount"]?.intValue ?? 0) > 0 else {
                            throw PlaybackPreparationError.failed("工程媒体不包含可读取的音频或视频。")
                        }
                        if let audioStreamIndex,
                           !MediaAudioTrack.decode(message).contains(where: { $0.index == audioStreamIndex }) {
                            throw PlaybackAssetError.invalidAudioSelection
                        }
                        receivedProbe = true
                    } else if message.event.hasSuffix(".error") {
                        throw PlaybackPreparationError.failed(message.errorMessage ?? "工程媒体无法读取。")
                    }
                }
                await invocation.waitUntilExit()
                try Task.checkCancellation()
                guard receivedProbe else { throw PlaybackPreparationError.failed("工程媒体检查未返回结果。") }
            } catch {
                invocation.cancel()
                await invocation.waitUntilExit()
                throw error
            }
        } onCancel: {
            invocation.cancel()
        }
    }

    @discardableResult
    func importFile(_ url: URL, audioStreamIndex: Int? = nil, projectImportRequestID: UUID? = nil) -> Task<Void, Never> {
        if projectImportRequestID == nil { self.projectImportRequestID = UUID() }
        mediaImportTask?.cancel()
        mediaImportInvocation?.cancel()
        let requestID = UUID()
        mediaImportRequestID = requestID
        requestedAudioStreamIndex = audioStreamIndex
        audioSelectionGeneration += 1
        isChangingAudioStream = false
        resetTranscriptUndoHistory()
        autosaveTask?.cancel()
        revisionTask?.cancel()
        waveformTask?.cancel()
        waveformInvocation?.cancel()
        waveformRequestGeneration += 1
        importedURL = url
        transcriptionModelID = nil
        documentID = nil
        mediaDurationSeconds = 0
        mediaAudioStreamCount = 0
        mediaVideoStreamCount = 0
        mediaProbeReady = false
        audioTracks = []
        selectedAudioStreamIndex = nil
        audioStreamStatus = "正在读取音轨"
        selectionStart = Self.formatTimestamp(0)
        selectionEnd = "读取时长中"
        segments = []
        revisions = []
        words = []
        sentenceBoundaries = [:]
        alignmentState = "未对齐"
        exportState = "尚未导出"
        exportedFiles = []
        activeSegmentID = nil
        progress = 0
        waveformSamples = []
        overviewWaveformSamples = []
        waveformPeakAmplitude = 0
        overviewWaveformPeakAmplitude = 0
        waveformRangeStart = 0
        waveformRangeEnd = 0
        waveformState = "正在读取波形"
        saveState = "读取记录"
        hasUserEdits = false
        taskState = "读取文件"
        errorMessage = nil

        let task = Task {
            await probeAndOpen(url, requestID: requestID)
            if mediaImportRequestID == requestID {
                mediaImportTask = nil
                mediaImportInvocation = nil
            }
        }
        mediaImportTask = task
        return task
    }

    func refreshModels() async {
        guard let backend else { return }
        do {
            for try await message in backend.events(arguments: ["model.list"]) {
                if message.event == "model.list.result" {
                    models = message["models"]?.arrayValue?.compactMap(Self.decodeModel) ?? []
                    if !models.contains(where: { $0.id == selectedModelID && $0.isAvailable }) {
                        selectedModelID = models.first(where: { $0.kind == "asr" && $0.isAvailable })?.id ?? models.first(where: { $0.kind == "asr" })?.id ?? ""
                    }
                } else if message.event.hasSuffix(".error") {
                    errorMessage = message.errorMessage ?? "读取模型目录失败。"
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func downloadModel(_ modelID: String) {
        guard let backend,
              let model = models.first(where: { $0.id == modelID }),
              model.canDownload,
              downloadingModelID == nil,
              modelTasks.acquire(.modelDownload) else { return }
        downloadingModelID = modelID
        modelDownloadState = "正在下载 · \(model.displayName)"
        errorMessage = nil
        Task {
            defer {
                downloadingModelID = nil
                modelTasks.release(.modelDownload)
            }
            do {
                for try await message in backend.events(arguments: ["model.download", modelID]) {
                    if message.event == "model.download.result" {
                        modelDownloadState = "下载完成 · \(model.displayName)"
                        await refreshModels()
                    } else if message.event == "model.download.error" {
                        modelDownloadState = "下载失败"
                        errorMessage = message.errorMessage ?? "模型下载失败。"
                    }
                }
            } catch {
                modelDownloadState = "下载失败"
                errorMessage = error.localizedDescription
            }
        }
    }

    func deleteModel(_ modelID: String) {
        guard let backend,
              let model = models.first(where: { $0.id == modelID }),
              model.canDelete,
              downloadingModelID == nil,
              deletingModelID == nil,
              modelTasks.acquire(.modelDelete) else { return }
        deletingModelID = modelID
        modelDownloadState = "正在删除 · \(model.displayName)"
        errorMessage = nil
        Task {
            defer {
                deletingModelID = nil
                modelTasks.release(.modelDelete)
            }
            do {
                var receivedResult = false
                for try await message in backend.events(arguments: ["model.delete", modelID]) {
                    if message.event == "model.delete.result" {
                        receivedResult = true
                        let freedBytes = message["freedBytes"]?.intValue ?? 0
                        let freed = ByteCountFormatter.string(
                            fromByteCount: Int64(freedBytes),
                            countStyle: .file
                        )
                        modelDownloadState = "删除完成 · 已释放 \(freed)"
                        await refreshModels()
                    } else if message.event == "model.delete.error" {
                        modelDownloadState = "删除失败"
                        errorMessage = message.errorMessage ?? "模型删除失败。"
                    }
                }
                if !receivedResult, errorMessage == nil {
                    modelDownloadState = "删除失败"
                    errorMessage = "模型删除未返回完成结果。"
                }
            } catch {
                modelDownloadState = "删除失败"
                errorMessage = error.localizedDescription
            }
        }
    }

    func updateSelectionStartInput(_ value: String) {
        selectionStart = Self.normalizeTimestampInput(value)
    }

    func updateSelectionEndInput(_ value: String) {
        selectionEnd = Self.normalizeTimestampInput(value)
    }

    func commitSelectionInputs() {
        let duration = max(mediaDurationSeconds, 0)
        let maximumStart = max(0, duration - 0.001)
        let start = min(max(Self.parseTimestamp(selectionStart) ?? 0, 0), maximumStart)
        let proposedEnd = Self.parseTimestamp(selectionEnd) ?? duration
        let maximumEnd = duration > 0 ? duration : max(start + 0.001, proposedEnd)
        let end = min(max(proposedEnd, start + 0.001), maximumEnd)
        selectionStart = Self.formatTimestamp(start)
        selectionEnd = Self.formatTimestamp(end)
    }

    func setSelectionStart(seconds: Double) {
        let upperBound = max(0, parsedSelectionEnd - 0.001)
        selectionStart = Self.formatTimestamp(min(max(seconds, 0), upperBound))
    }

    func setSelectionEnd(seconds: Double) {
        let lowerBound = parsedSelectionStart + 0.001
        let upperBound = mediaDurationSeconds > 0 ? mediaDurationSeconds : max(lowerBound, seconds)
        selectionEnd = Self.formatTimestamp(min(max(seconds, lowerBound), upperBound))
    }

    func startTranscription(preserveCurrentResults: Bool = true, confirmedModelID: String? = nil) {
        guard let backend, let importedURL else { return }
        guard mediaProbeReady, !isChangingAudioStream, let taskAudioStreamIndex = selectedAudioStreamIndex else {
            errorMessage = mediaAudioStreamCount == 0 ? "此媒体不包含可转录的音轨。" : "请先选择要转录的音轨。"
            return
        }
        let selection = modelSelection
        guard let taskModelID = selection.modelID,
              selection.canStart || (selection.requiresConfirmation && confirmedModelID == taskModelID) else {
            errorMessage = selection.reason ?? "当前模型不可用。"
            return
        }
        guard let start = Self.parseTimestamp(selectionStart),
              let end = Self.parseTimestamp(selectionEnd),
              start >= 0, end > start,
              mediaDurationSeconds == 0 || end <= mediaDurationSeconds else {
            errorMessage = "请输入文件时长范围内的有效开始和结束时间。"
            return
        }

        guard modelTasks.acquire(.fileTranscription) else {
            errorMessage = "另一个模型任务正在运行，请先结束后再开始文件转录。"
            return
        }
        autosaveTask?.cancel()
        revisionTask?.cancel()
        cancellationRequested = false
        let shouldAutoGenerateWordTimings = preferences.autoGenerateWordTimings
        transcriptionModelID = taskModelID
        isWorking = true
        progress = 0
        taskState = "正在准备后端"
        errorMessage = nil

        transcriptionTask = Task {
            defer {
                if cancellationRequested && taskState == "正在取消" {
                    taskState = "已取消"
                }
                transcriptionInvocation = nil
                transcriptionTask = nil
                isWorking = false
                modelTasks.release(.fileTranscription)
                if shouldAutoGenerateWordTimings,
                   taskState == "转录完成",
                   !segments.isEmpty {
                    if canAlign {
                        startAlignment()
                    } else if !models.contains(where: {
                        $0.id == "qwen3-forced-aligner-0.6b-fp16" && $0.isAvailable
                    }) {
                        alignmentState = "需下载字词时间模型"
                    }
                }
            }
            if preserveCurrentResults, !segments.isEmpty {
                await createRevision(reason: "重新转录前")
            }
            resetTranscriptUndoHistory()
            hasUserEdits = false
            segments = []
            words = []
            sentenceBoundaries = [:]
            alignmentState = "未对齐"
            activeSegmentID = nil
            await saveWorkingCopy()
            await saveWords([])
            guard !cancellationRequested else {
                taskState = "已取消"
                return
            }

            let accessed = importedURL.startAccessingSecurityScopedResource()
            defer {
                if accessed { importedURL.stopAccessingSecurityScopedResource() }
            }
            var startedInvocation: BackendInvocation?
            do {
                let arguments = [
                    "transcription.start", importedURL.path,
                    "--model-id", taskModelID,
                    "--audio-stream-index", String(taskAudioStreamIndex),
                    "--start-seconds", String(start),
                    "--end-seconds", String(end),
                    "--chunk-seconds", "30",
                ]
                if let reason = ModelSelectionPolicy.launchBlockReason(modelID: taskModelID, models: models, pressure: modelMemoryPressure) {
                    taskState = "转录未启动"
                    errorMessage = reason
                    return
                }
                let invocation = backend.start(arguments: arguments)
                startedInvocation = invocation
                transcriptionInvocation = invocation
                if cancellationRequested { invocation.cancel() }
                let startupWatchdog = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(60))
                    guard !Task.isCancelled, let self,
                          isWorking, taskState == "正在准备后端" else { return }
                    cancellationRequested = true
                    invocation.cancel()
                    taskState = "启动超时"
                    errorMessage = "后端在 60 秒内没有返回启动状态，任务已停止。"
                    transcriptionTask?.cancel()
                }
                defer { startupWatchdog.cancel() }
                for try await message in invocation.events {
                    startupWatchdog.cancel()
                    await consumeTranscription(message)
                }
            } catch {
                if cancellationRequested {
                    taskState = "已取消"
                } else {
                    taskState = "转录失败"
                    errorMessage = error.localizedDescription
                }
            }
            await startedInvocation?.waitUntilExit()
        }
    }

    func cancelTranscription() {
        guard isWorking else { return }
        cancellationRequested = true
        taskState = "正在取消"
        transcriptionInvocation?.cancel()
        transcriptionTask?.cancel()
    }

    func startAlignment() {
        guard canAlign, let backend, let importedURL,
              let taskAudioStreamIndex = selectedAudioStreamIndex else { return }
        guard modelTasks.acquire(.alignment) else {
            errorMessage = "另一个模型任务正在运行，请先结束后再生成字词时间。"
            return
        }
        guard let language = segments.first?.language,
              !language.isEmpty, language != "自动" else {
            errorMessage = "当前转录没有可用于字词对齐的语言信息。"
            modelTasks.release(.alignment)
            return
        }
        isAligning = true
        alignmentState = "正在对齐"
        words = []
        errorMessage = nil

        Task {
            defer {
                isAligning = false
                modelTasks.release(.alignment)
            }
            let accessed = importedURL.startAccessingSecurityScopedResource()
            defer { if accessed { importedURL.stopAccessingSecurityScopedResource() } }
            do {
                var alignmentCompleted = false
                let arguments = [
                    "alignment.start", importedURL.path,
                    "--audio-stream-index", String(taskAudioStreamIndex),
                    "--text", fullTranscriptText,
                    "--language", language,
                    "--start-seconds", String(parsedSelectionStart),
                    "--end-seconds", String(parsedSelectionEnd),
                ]
                for try await message in backend.events(arguments: arguments) {
                    switch message.event {
                    case "alignment.word":
                        let start = message["startSeconds"]?.doubleValue ?? 0
                        words.append(
                            WordTiming(
                                id: UUID().uuidString,
                                startSeconds: start,
                                endSeconds: message["endSeconds"]?.doubleValue ?? start,
                                text: message["text"]?.stringValue ?? ""
                            )
                        )
                    case "alignment.complete":
                        alignmentCompleted = true
                        alignmentState = "已对齐 · \(words.count) 字词"
                    case "alignment.error":
                        alignmentState = "对齐失败"
                        errorMessage = message.errorMessage ?? "字词对齐失败。"
                    default:
                        break
                    }
                }
                if alignmentCompleted {
                    await saveWords()
                } else {
                    words = []
                }
            } catch {
                alignmentState = "对齐失败"
                errorMessage = error.localizedDescription
            }
        }
    }

    func exportTranscript(_ request: TranscriptExportRequest) {
        guard let backend, let importedURL, !segments.isEmpty, !isExporting,
              !isWorking, !isAligning, !isChangingAudioStream else { return }
        let exportableWords = words.filter { $0.timingState == .aligned || $0.timingState == .manual }
        guard request.format != .tsv || !exportableWords.isEmpty else {
            errorMessage = "TSV 需要先生成真实字词时间。"
            return
        }
        isExporting = true
        exportState = "正在导出"
        exportedFiles = []
        errorMessage = nil

        Task {
            defer { isExporting = false }
            await saveWorkingCopy()
            let authorizedDirectory = request.destinationURL.deletingLastPathComponent()
            let accessed = authorizedDirectory.startAccessingSecurityScopedResource()
            defer { if accessed { authorizedDirectory.stopAccessingSecurityScopedResource() } }
            do {
                let baseName = importedURL.deletingPathExtension().lastPathComponent
                let inputDirectory = FileManager.default.temporaryDirectory
                    .appending(path: "multi-asr-export-inputs", directoryHint: .isDirectory)
                    .appending(path: UUID().uuidString, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(
                    at: inputDirectory,
                    withIntermediateDirectories: true
                )
                defer { try? FileManager.default.removeItem(at: inputDirectory) }
                let inputURL = inputDirectory.appending(path: "\(baseName).json")
                let document = TranscriptExportDocument(
                    sourcePath: importedURL.path,
                    modelID: transcriptionModelID,
                    audioStreamIndex: selectedAudioStreamIndex,
                    selectionStartSeconds: parsedSelectionStart,
                    selectionEndSeconds: parsedSelectionEnd,
                    segments: segments,
                    words: exportableWords
                )
                try document.encodedData().write(to: inputURL, options: .atomic)

                var arguments = [
                    "export.write", inputURL.path,
                    "--format", request.format.rawValue,
                    "--output", request.destinationURL.path,
                    "--timeline", request.timeline,
                ]
                if request.overwriteExisting { arguments.append("--overwrite") }

                var receivedResult = false
                for try await message in backend.events(arguments: arguments) {
                    if message.event == "export.result" {
                        let paths = message["files"]?.arrayValue?.compactMap {
                            $0.objectValue?["path"]?.stringValue
                        } ?? []
                        let destination = request.destinationURL.standardizedFileURL.path
                        let pathsAreValid: Bool
                        if request.format.isDirectoryOutput {
                            pathsAreValid = !paths.isEmpty && paths.allSatisfy {
                                URL(fileURLWithPath: $0).deletingLastPathComponent()
                                    .standardizedFileURL.path == destination
                            }
                        } else {
                            pathsAreValid = paths.count == 1
                                && URL(fileURLWithPath: paths[0]).standardizedFileURL.path == destination
                        }
                        guard pathsAreValid else {
                            exportState = "导出失败"
                            errorMessage = "后端返回了目标位置之外的导出文件。"
                            return
                        }
                        receivedResult = true
                        exportedFiles = paths
                    } else if message.event == "export.error" {
                        exportState = "导出失败"
                        errorMessage = message.errorMessage ?? "导出失败。"
                        return
                    }
                }
                guard receivedResult else {
                    exportState = "导出失败"
                    errorMessage = "导出未返回完成结果。"
                    return
                }

                exportFormat = request.format.rawValue
                exportTimeline = request.timeline
                preferences.recordSuccessfulExport(
                    format: request.format.rawValue,
                    timeline: request.timeline,
                    parentDirectory: authorizedDirectory
                )
                if request.format == .all, exportableWords.isEmpty {
                    exportState = "已导出 \(exportedFiles.count) 个格式 · TSV 需先对齐"
                } else {
                    exportState = request.format == .all
                        ? "已导出 \(exportedFiles.count) 个格式"
                        : "已导出 1 个文件"
                }
            } catch {
                exportState = "导出失败"
                errorMessage = error.localizedDescription
            }
        }
    }

    func beginTranscriptTextEditing() {
        guard pendingTextEditSnapshot == nil else { return }
        pendingTextEditSnapshot = transcriptEditSnapshot()
    }

    func beginImmediateTranscriptEdit() {
        commitPendingRevision()
        immediateEditSnapshot = transcriptEditSnapshot()
    }

    func finishImmediateTranscriptEdit(actionName: String) {
        guard let before = immediateEditSnapshot else { return }
        immediateEditSnapshot = nil
        registerTranscriptUndoIfChanged(from: before, actionName: actionName)
    }

    func resetTranscriptUndoHistory() {
        pendingTextEditSnapshot = nil
        immediateEditSnapshot = nil
        undoManager.removeAllActions()
    }

    private func transcriptEditSnapshot() -> TranscriptEditSnapshot {
        TranscriptEditSnapshot(
            segments: segments,
            words: words,
            sentenceBoundaries: sentenceBoundaries,
            hasUserEdits: hasUserEdits,
            alignmentState: alignmentState
        )
    }

    private func registerTranscriptUndoIfChanged(
        from before: TranscriptEditSnapshot,
        actionName: String
    ) {
        guard before != transcriptEditSnapshot() else { return }
        registerTranscriptUndo(restoring: before, actionName: actionName)
    }

    private func registerTranscriptUndo(
        restoring snapshot: TranscriptEditSnapshot,
        actionName: String
    ) {
        undoManager.registerUndo(withTarget: self) { target in
            target.restoreTranscriptEditSnapshot(snapshot, actionName: actionName)
        }
        undoManager.setActionName(actionName)
    }

    private func restoreTranscriptEditSnapshot(
        _ snapshot: TranscriptEditSnapshot,
        actionName: String
    ) {
        let inverse = transcriptEditSnapshot()
        pendingTextEditSnapshot = nil
        immediateEditSnapshot = nil
        segments = snapshot.segments
        words = snapshot.words
        sentenceBoundaries = snapshot.sentenceBoundaries
        hasUserEdits = snapshot.hasUserEdits
        alignmentState = snapshot.alignmentState
        registerTranscriptUndo(restoring: inverse, actionName: actionName)
        scheduleAutosave()
        Task {
            await saveWords()
            guard let store, let documentID else { return }
            do {
                let structure = try await projectStructureSnapshot()
                try await store.replaceStructure(documentID: documentID, structure: structure)
                _ = try await store.createStructureRevision(
                    documentID: documentID,
                    reason: "撤销/重做：\(actionName)"
                )
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func updateSegmentText(id: String, text: String) {
        guard let index = segments.firstIndex(where: { $0.id == id }),
              segments[index].text != text else { return }
        beginTranscriptTextEditing()
        hasUserEdits = true
        let affectedRange = segments[index].startSeconds...segments[index].endSeconds
        segments[index].text = text
        var invalidatedWords = false
        for wordIndex in words.indices where
            affectedRange.overlaps(words[wordIndex].startSeconds...words[wordIndex].endSeconds) {
            words[wordIndex].timingState = .stale
            invalidatedWords = true
        }
        if invalidatedWords {
            alignmentState = "部分段落需重新对齐"
        }
        Task {
            if invalidatedWords { await saveWords() }
            await markSentenceTimingsStale(paragraphID: id)
        }
        scheduleAutosave()
        scheduleRevision()
    }

    func updateSentenceText(
        segmentID: String,
        textRange: NSRange,
        text: String
    ) {
        guard let segment = segments.first(where: { $0.id == segmentID }) else { return }
        let source = segment.text as NSString
        guard textRange.location >= 0, NSMaxRange(textRange) <= source.length else { return }
        let updated = source.replacingCharacters(in: textRange, with: text)
        updateSegmentText(id: segmentID, text: updated)
    }

    func commitPendingRevision() {
        guard let before = pendingTextEditSnapshot else { return }
        pendingTextEditSnapshot = nil
        registerTranscriptUndoIfChanged(from: before, actionName: "修改正文")
        autosaveTask?.cancel()
        revisionTask?.cancel()
        Task {
            await saveWorkingCopy()
            await createRevision(reason: "文字编辑")
        }
    }

    /// Reading a history preview must not flush autosave or mutate the current working copy.
    func previewRevision(_ revision: RevisionSummary) async throws -> RevisionComparisonPreview? {
        guard let store, let documentID else { return nil }
        let importRequestID = mediaImportRequestID
        let snapshot = try await store.loadRevisionSnapshot(documentID: documentID, revisionID: revision.id)
        let savedCurrent = try await store.loadStructure(documentID: documentID)
        guard self.documentID == documentID, mediaImportRequestID == importRequestID, !Task.isCancelled else { return nil }
        let current = savedCurrent.overlayWorkingCopy(segments: segments, words: words, sentenceBoundaries: sentenceBoundaries)
        return RevisionComparisonPreview(
            documentID: documentID,
            revision: snapshot.summary,
            comparison: RevisionComparison(historical: snapshot.structure, current: current, compareFullStructure: snapshot.structureVersion > 0),
            structureVersion: snapshot.structureVersion,
            canRestore: !snapshot.structure.paragraphs.isEmpty
        )
    }

    func saveRevisionNote(_ revision: RevisionSummary, note: String) async throws -> RevisionSummary? {
        guard let store, let documentID else { return nil }
        let importRequestID = mediaImportRequestID
        let updated = try await store.updateRevisionNote(documentID: documentID, revisionID: revision.id, note: note)
        guard self.documentID == documentID, mediaImportRequestID == importRequestID, !Task.isCancelled else { return nil }
        if let index = revisions.firstIndex(where: { $0.id == updated.id }) { revisions[index] = updated }
        return updated
    }

    @discardableResult
    func restoreRevision(_ revision: RevisionSummary) -> Task<Void, Never>? {
        guard let store, let documentID else { return nil }
        autosaveTask?.cancel()
        revisionTask?.cancel()
        saveState = "正在恢复"
        return Task {
            do {
                let restored = try await store.restoreStructureRevision(
                    documentID: documentID,
                    revisionID: revision.id
                )
                guard self.documentID == documentID else { return }
                transcriptionModelID = nil
                segments = restored.structure.paragraphs.map { paragraph in
                    TranscriptSegment(
                        id: paragraph.id,
                        startSeconds: paragraph.boundary.startSeconds ?? 0,
                        endSeconds: paragraph.boundary.endSeconds ?? 0,
                        text: paragraph.text,
                        language: paragraph.language,
                        timingState: paragraph.boundary.state
                    )
                }
                sentenceBoundaries = Dictionary(
                    uniqueKeysWithValues: restored.structure.sentences.map { ($0.id, $0.boundary) }
                )
                words = restored.structure.words.compactMap { word in
                    guard let start = word.boundary.startSeconds,
                          let end = word.boundary.endSeconds else { return nil }
                    return WordTiming(
                        id: word.id,
                        startSeconds: start,
                        endSeconds: end,
                        text: word.text,
                        timingState: word.boundary.state
                    )
                }
                if words.isEmpty {
                    alignmentState = "需重新对齐"
                } else if restored.structure.words.contains(where: {
                    $0.boundary.state == .stale || $0.boundary.state == .unresolved
                }) {
                    alignmentState = "部分段落需重新对齐"
                } else {
                    alignmentState = "已恢复 · \(words.count) 字词"
                }
                resetTranscriptUndoHistory()
                activeSegmentID = nil
                revisions.insert(restored.createdRevision, at: 0)
                saveState = "已保存"
            } catch {
                guard self.documentID == documentID else { return }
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

    func clearTranscriptionModelReference() {
        transcriptionModelID = nil
    }

    var modelSelection: ModelSelectionPolicy.SelectionResult {
        ModelSelectionPolicy.resolve(mode: preferences.fileModelSelectionMode, models: models, usage: .file, pressure: modelMemoryPressure, manualModelID: selectedModelID)
    }

    var selectedModel: ASRModel? {
        models.first(where: { $0.id == modelSelection.modelID })
    }

    var activeSegment: TranscriptSegment? {
        guard let activeSegmentID else { return nil }
        return segments.first(where: { $0.id == activeSegmentID })
    }

    var canTranscribe: Bool {
        importedURL != nil && mediaProbeReady && selectedAudioTrack != nil && !isChangingAudioStream
            && (modelSelection.canStart || modelSelection.requiresConfirmation) && !isWorking
            && !isAligning && !isExporting && documentID != nil && modelTasks.isIdle
            && waveformState != "正在读取波形"
    }

    var canAlign: Bool {
        let alignerAvailable = models.contains {
            $0.id == "qwen3-forced-aligner-0.6b-fp16" && $0.isAvailable
        }
        return importedURL != nil && mediaProbeReady && selectedAudioTrack != nil && !isChangingAudioStream
            && !segments.isEmpty && alignerAvailable
            && !isWorking && !isAligning && !isExporting && modelTasks.isIdle
    }

    var selectedAudioTrack: MediaAudioTrack? {
        audioTracks.first { $0.index == selectedAudioStreamIndex }
    }

    var audioTrackSelectionRequired: Bool {
        mediaAudioStreamCount > 0 && selectedAudioTrack == nil
    }

    var canChangeAudioStream: Bool {
        mediaProbeReady && !isWorking && !isAligning && !isExporting && !isChangingAudioStream
    }

    @discardableResult
    func selectAudioStream(_ index: Int?) -> Bool {
        guard canChangeAudioStream else { return false }
        guard index == nil || audioTracks.contains(where: { $0.index == index }) else {
            errorMessage = "所选音轨不存在，请重新选择。"
            return false
        }
        guard selectedAudioStreamIndex != index else { return true }
        guard let url = importedURL, let backend else { return false }
        let documentSnapshot = documentID
        let importID = mediaImportRequestID
        audioSelectionGeneration += 1
        let generation = audioSelectionGeneration
        isChangingAudioStream = true
        autosaveTask?.cancel()
        revisionTask?.cancel()
        waveformTask?.cancel()
        waveformInvocation?.cancel()
        mediaImportInvocation?.cancel()
        waveformRequestGeneration += 1
        Task {
            defer {
                if generation == audioSelectionGeneration { isChangingAudioStream = false }
            }
            do {
                if !segments.isEmpty, let store, let documentSnapshot {
                    let before = try await projectStructureSnapshot()
                    guard generation == audioSelectionGeneration, documentID == documentSnapshot,
                          isCurrentMediaImport(url, requestID: importID) else { return }
                    _ = try await store.createRevision(
                        documentID: documentSnapshot,
                        segments: segments,
                        reason: "更换音轨前"
                    )
                    guard generation == audioSelectionGeneration, documentID == documentSnapshot,
                          isCurrentMediaImport(url, requestID: importID) else { return }
                    var invalidated = before
                    invalidated.words = []
                    for offset in invalidated.sentences.indices {
                        invalidated.sentences[offset].boundary = .unresolved
                    }
                    for offset in invalidated.paragraphs.indices {
                        invalidated.paragraphs[offset].boundary.state = .stale
                    }
                    try await store.replaceStructure(documentID: documentSnapshot, structure: invalidated)
                    guard generation == audioSelectionGeneration, documentID == documentSnapshot,
                          isCurrentMediaImport(url, requestID: importID) else { return }
                    revisions = try await store.loadRevisions(documentID: documentSnapshot)
                    guard generation == audioSelectionGeneration, documentID == documentSnapshot,
                          isCurrentMediaImport(url, requestID: importID) else { return }
                    sentenceBoundaries = Dictionary(uniqueKeysWithValues: invalidated.sentences.map { ($0.id, $0.boundary) })
                } else {
                    sentenceBoundaries = [:]
                }
                selectedAudioStreamIndex = index
                requestedAudioStreamIndex = index
                errorMessage = nil
                clearTranscriptionModelReference()
                words = []
                for offset in segments.indices { segments[offset].timingState = .stale }
                if !segments.isEmpty {
                    hasUserEdits = true
                    alignmentState = "音轨已更换，当前正文需重新对齐"
                    audioStreamStatus = "音轨已更换，保留当前正文，原字词时间已清除。"
                } else {
                    audioStreamStatus = selectedAudioTrack?.label ?? "请选择音轨"
                }
                waveformSamples = []
                overviewWaveformSamples = []
                waveformPeakAmplitude = 0
                overviewWaveformPeakAmplitude = 0
                waveformRangeStart = 0
                waveformRangeEnd = 0
                waveformState = index == nil ? "请选择音轨" : "正在读取波形"
                taskState = index == nil ? "请选择音轨" : "正在读取波形"
                resetTranscriptUndoHistory()
                await saveWorkingCopy()
                guard generation == audioSelectionGeneration,
                      isCurrentMediaImport(url, requestID: importID) else { return }
                if index != nil {
                    await loadWaveform(url, backend: backend, requestID: importID)
                    guard generation == audioSelectionGeneration,
                          isCurrentMediaImport(url, requestID: importID) else { return }
                    taskState = "准备就绪"
                }
            } catch {
                guard generation == audioSelectionGeneration,
                      isCurrentMediaImport(url, requestID: importID) else { return }
                errorMessage = "更换音轨失败：\(error.localizedDescription)"
            }
        }
        return true
    }

    var fullTranscriptText: String {
        segments.map(\.text).joined(separator: "\n")
    }

    var parsedSelectionStart: Double {
        Self.parseTimestamp(selectionStart) ?? 0
    }

    var parsedSelectionEnd: Double {
        Self.parseTimestamp(selectionEnd) ?? mediaDurationSeconds
    }

    nonisolated static func activeSegmentID(in segments: [TranscriptSegment], at seconds: Double) -> String? {
        if let containing = segments.first(where: {
            $0.startSeconds <= seconds && seconds < $0.endSeconds
        }) {
            return containing.id
        }
        return segments.last(where: { $0.startSeconds <= seconds })?.id
    }

    private func isCurrentMediaImport(_ url: URL, requestID: UUID) -> Bool {
        !Task.isCancelled && mediaImportRequestID == requestID && importedURL == url
    }

    private func probeAndOpen(_ url: URL, requestID: UUID) async {
        guard let backend, isCurrentMediaImport(url, requestID: requestID) else { return }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            var probeSucceeded = false
            let invocation = backend.start(arguments: ["file.probe", url.path])
            mediaImportInvocation = invocation
            for try await message in invocation.events {
                guard isCurrentMediaImport(url, requestID: requestID) else { return }
                if message.event == "file.probe.result",
                   let file = message["file"]?.objectValue,
                   let duration = file["durationSeconds"]?.doubleValue {
                    mediaDurationSeconds = duration
                    mediaAudioStreamCount = file["audioStreamCount"]?.intValue ?? 0
                    mediaVideoStreamCount = file["videoStreamCount"]?.intValue ?? 0
                    audioTracks = MediaAudioTrack.decode(message)
                    if let requestedAudioStreamIndex,
                       audioTracks.contains(where: { $0.index == requestedAudioStreamIndex }) {
                        selectedAudioStreamIndex = requestedAudioStreamIndex
                    } else if requestedAudioStreamIndex == nil, mediaAudioStreamCount == 1, audioTracks.count == 1 {
                        selectedAudioStreamIndex = audioTracks[0].index
                    } else {
                        selectedAudioStreamIndex = nil
                    }
                    if requestedAudioStreamIndex != nil, selectedAudioStreamIndex == nil {
                        audioStreamStatus = "工程中保存的音轨不存在，请重新选择音轨。"
                        errorMessage = audioStreamStatus
                    } else if mediaAudioStreamCount == 0 {
                        audioStreamStatus = "此媒体不包含音轨，可查看视频画面。"
                    } else {
                        audioStreamStatus = selectedAudioTrack?.label ?? "此媒体包含多条音轨，请先选择。"
                    }
                    selectionEnd = Self.formatTimestamp(duration)
                    if let store {
                        let stored = try await store.openDocument(url: url, durationSeconds: duration)
                        guard isCurrentMediaImport(url, requestID: requestID) else { return }
                        let structure = try await store.loadStructure(documentID: stored.id)
                        guard isCurrentMediaImport(url, requestID: requestID) else { return }
                        documentID = stored.id
                        segments = stored.segments
                        words = stored.words
                        sentenceBoundaries = Dictionary(
                            uniqueKeysWithValues: structure.sentences.map { ($0.id, $0.boundary) }
                        )
                        alignmentState = words.isEmpty ? "未对齐" : "已对齐 · \(words.count) 字词"
                        resetTranscriptUndoHistory()
                        revisions = stored.revisions
                        saveState = "已保存"
                    } else {
                        saveState = "保存不可用"
                    }
                    mediaProbeReady = true
                    taskState = "正在读取波形"
                    probeSucceeded = true
                } else if message.event.hasSuffix(".error") {
                    mediaProbeReady = false
                    probeSucceeded = false
                    taskState = "文件不可用"
                    saveState = "未保存"
                    errorMessage = message.errorMessage ?? "无法读取媒体文件。"
                }
            }
            guard isCurrentMediaImport(url, requestID: requestID) else { return }
            if probeSucceeded {
                await loadWaveform(url, backend: backend, requestID: requestID)
                guard isCurrentMediaImport(url, requestID: requestID) else { return }
                if taskState == "正在读取波形" {
                    taskState = "准备就绪"
                }
            }
        } catch {
            guard isCurrentMediaImport(url, requestID: requestID) else { return }
            mediaProbeReady = false
            taskState = "文件不可用"
            saveState = "未保存"
            errorMessage = error.localizedDescription
        }
    }

    private func loadWaveform(_ url: URL, backend: BackendClient, requestID: UUID) async {
        guard isCurrentMediaImport(url, requestID: requestID) else { return }
        guard let audioStreamIndex = selectedAudioStreamIndex else {
            waveformState = mediaAudioStreamCount == 0 ? "此媒体没有音轨" : "请选择音轨"
            taskState = waveformState
            return
        }
        let waveformGeneration = waveformRequestGeneration
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let sampleCount = Self.waveformSampleCount(forDuration: mediaDurationSeconds)
        if let cached = waveformCache.entry(
            for: url, start: 0, end: mediaDurationSeconds,
            sampleCount: sampleCount, audioStreamIndex: audioStreamIndex
        ) {
            applyWaveformCacheEntry(cached)
            overviewWaveformSamples = cached.samples
            overviewWaveformPeakAmplitude = cached.peakAmplitude
            return
        }
        let invocation = backend.start(
            arguments: ["waveform.extract", url.path, "--samples", String(sampleCount),
                        "--audio-stream-index", String(audioStreamIndex)]
        )
        if isChangingAudioStream {
            waveformInvocation = invocation
        } else {
            mediaImportInvocation = invocation
        }
        let overviewTimeout = min(120.0, max(30.0, mediaDurationSeconds / 360.0))
        let timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(overviewTimeout))
            guard !Task.isCancelled, let self, isCurrentMediaImport(url, requestID: requestID),
                  waveformGeneration == waveformRequestGeneration,
                  waveformState == "正在读取波形" else { return }
            waveformSamples = []
            waveformState = "波形读取超时"
            invocation.cancel()
        }
        defer { timeout.cancel() }

        do {
            for try await message in invocation.events {
                guard isCurrentMediaImport(url, requestID: requestID),
                      waveformGeneration == waveformRequestGeneration,
                      selectedAudioStreamIndex == audioStreamIndex else {
                    invocation.cancel()
                    break
                }
                if message.event == "waveform.result" {
                    let samples = message["samples"]?.arrayValue?.compactMap(\.doubleValue) ?? []
                    let peak = message["peakAmplitude"]?.doubleValue ?? 0
                    waveformSamples = samples
                    overviewWaveformSamples = samples
                    waveformPeakAmplitude = peak
                    overviewWaveformPeakAmplitude = peak
                    waveformRangeStart = message["startSeconds"]?.doubleValue ?? 0
                    waveformRangeEnd = message["endSeconds"]?.doubleValue ?? mediaDurationSeconds
                    waveformState = waveformSamples.isEmpty ? "波形不可用" : "已读取波形"
                    waveformCache.store(
                        sourceURL: url,
                        start: waveformRangeStart,
                        end: waveformRangeEnd,
                        sampleCount: waveformSamples.count,
                        peakAmplitude: peak,
                        samples: samples,
                        audioStreamIndex: audioStreamIndex
                    )
                } else if message.event == "waveform.error" {
                    waveformSamples = []
                    waveformState = "波形不可用"
                    errorMessage = message.errorMessage ?? "无法读取波形。"
                }
            }
            await invocation.waitUntilExit()
            guard isCurrentMediaImport(url, requestID: requestID),
                  waveformGeneration == waveformRequestGeneration else { return }
            if waveformState == "正在读取波形" {
                waveformSamples = []
                waveformState = "波形不可用"
            }
        } catch {
            invocation.cancel()
            await invocation.waitUntilExit()
            guard isCurrentMediaImport(url, requestID: requestID),
                  waveformGeneration == waveformRequestGeneration else { return }
            if waveformState == "正在读取波形" {
                waveformSamples = []
                waveformState = "波形不可用"
                errorMessage = error.localizedDescription
            }
        }
    }

    func requestWaveformWindow(
        startSeconds: Double,
        endSeconds: Double,
        sampleCount: Int
    ) {
        guard let backend, let url = importedURL,
              mediaProbeReady, let audioStreamIndex = selectedAudioStreamIndex,
              startSeconds.isFinite, endSeconds.isFinite,
              endSeconds > startSeconds,
              waveformState != "正在读取波形" else { return }
        let safeSampleCount = min(32_768, max(160, sampleCount))
        let desiredDuration = endSeconds - startSeconds
        let loadedDuration = waveformRangeEnd - waveformRangeStart
        let loadedDensity = loadedDuration > 0 ? Double(waveformSamples.count) / loadedDuration : 0
        let desiredDensity = Double(safeSampleCount) / desiredDuration
        if waveformRangeStart <= startSeconds + 0.000_5,
           waveformRangeEnd >= endSeconds - 0.000_5,
           loadedDensity >= desiredDensity * 0.98 {
            return
        }
        if let cached = waveformCache.entry(
            for: url,
            start: startSeconds,
            end: endSeconds,
            sampleCount: safeSampleCount,
            audioStreamIndex: audioStreamIndex
        ) {
            applyWaveformCacheEntry(cached)
            return
        }

        waveformTask?.cancel()
        waveformInvocation?.cancel()
        waveformRequestGeneration += 1
        let generation = waveformRequestGeneration
        let padding = desiredDuration
        let requestStart = max(0, startSeconds - padding)
        let requestEnd = min(mediaDurationSeconds, endSeconds + padding)
        let requestScale = (requestEnd - requestStart) / desiredDuration
        let requestedDensity = Double(safeSampleCount) * requestScale
        let boundedSamples = requestedDensity.isFinite
            ? min(32_768.0, max(Double(safeSampleCount), requestedDensity)) : 32_768.0
        let requestedSamples = Int(boundedSamples.rounded(.up))

        waveformTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(35))
            guard !Task.isCancelled, let self,
                  generation == waveformRequestGeneration,
                  importedURL == url, selectedAudioStreamIndex == audioStreamIndex else { return }
            if let cached = waveformCache.entry(
                for: url,
                start: startSeconds,
                end: endSeconds,
                sampleCount: safeSampleCount,
                audioStreamIndex: audioStreamIndex
            ) {
                applyWaveformCacheEntry(cached)
                return
            }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let invocation = backend.start(
                arguments: [
                    "waveform.extract", url.path,
                    "--audio-stream-index", String(audioStreamIndex),
                    "--samples", String(requestedSamples),
                    "--start-seconds", String(requestStart),
                    "--end-seconds", String(requestEnd),
                ]
            )
            waveformInvocation = invocation
            let timeout = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled, let self,
                      generation == waveformRequestGeneration else { return }
                invocation.cancel()
            }
            defer {
                timeout.cancel()
                if generation == waveformRequestGeneration {
                    waveformInvocation = nil
                    waveformTask = nil
                }
            }
            do {
                for try await message in invocation.events {
                    guard generation == waveformRequestGeneration,
                          selectedAudioStreamIndex == audioStreamIndex else { return }
                    if message.event == "waveform.result" {
                        let samples = message["samples"]?.arrayValue?.compactMap(\.doubleValue) ?? waveformSamples
                        let peak = message["peakAmplitude"]?.doubleValue ?? waveformPeakAmplitude
                        let actualStart = message["startSeconds"]?.doubleValue ?? requestStart
                        let actualEnd = message["endSeconds"]?.doubleValue ?? requestEnd
                        let actualCount = message["sampleCount"]?.intValue ?? samples.count
                        waveformSamples = samples
                        waveformPeakAmplitude = peak
                        waveformRangeStart = actualStart
                        waveformRangeEnd = actualEnd
                        waveformState = "已读取波形"
                        waveformCache.store(
                            sourceURL: url,
                            start: actualStart,
                            end: actualEnd,
                            sampleCount: actualCount,
                            peakAmplitude: peak,
                            samples: samples,
                            audioStreamIndex: audioStreamIndex
                        )
                    } else if message.event == "waveform.error" {
                        errorMessage = message.errorMessage ?? "无法细化当前波形。"
                    }
                }
            } catch {
                guard generation == waveformRequestGeneration, !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func applyWaveformCacheEntry(_ entry: WaveformCacheEntry) {
        waveformSamples = entry.samples
        waveformPeakAmplitude = entry.peakAmplitude
        waveformRangeStart = entry.startSeconds
        waveformRangeEnd = entry.endSeconds
        waveformState = "已读取波形 · 缓存"
    }

    private func consumeTranscription(_ message: BackendMessage) async {
        switch message.event {
        case "transcription.started":
            taskState = "正在加载模型并识别"
        case "transcription.progress":
            if let value = message["progress"]?.doubleValue {
                progress = value > 1 ? value / 100 : value
            } else if let processed = message["processedAudioSeconds"]?.doubleValue,
                      let duration = message["audioDurationSeconds"]?.doubleValue,
                      duration > 0 {
                progress = processed / duration
            }
        case "transcription.segment":
            let rawStart = message["startSeconds"]?.doubleValue ?? 0
            let rawEnd = message["endSeconds"]?.doubleValue ?? rawStart
            let start = max(rawStart, segments.last?.startSeconds ?? 0)
            if let previousIndex = segments.indices.last,
               segments[previousIndex].endSeconds > start {
                segments[previousIndex].endSeconds = max(
                    segments[previousIndex].startSeconds,
                    start
                )
            }
            let end = max(start, rawEnd)
            segments.append(
                TranscriptSegment(
                    id: UUID().uuidString,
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
            await saveWorkingCopy()
            await createRevision(reason: "模型转录")
        case "transcription.canceled":
            taskState = "已取消"
            autosaveTask?.cancel()
            await saveWorkingCopy()
            await createRevision(reason: "取消转录")
        case "transcription.error":
            taskState = "转录失败"
            errorMessage = message.errorMessage ?? "转录失败。"
        default:
            break
        }
    }

    func scheduleAutosave() {
        autosaveTask?.cancel()
        saveState = "等待保存"
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await self?.saveWorkingCopy()
        }
    }

    func scheduleRevision() {
        revisionTask?.cancel()
        revisionTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            await saveWorkingCopy()
            await createRevision(reason: "文字编辑")
        }
    }

    func saveWorkingCopy() async {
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

    func flushForTermination() async -> Bool {
        guard !isWorking, !isAligning, !isExporting else {
            errorMessage = "文件任务尚未结束，已取消退出。请先取消当前任务或等待完成。"
            return false
        }
        guard let documentID else {
            guard segments.isEmpty else {
                errorMessage = "当前正文尚未保存到媒体记录，已取消退出。请先保存或导出工程。"
                return false
            }
            return true
        }
        guard let store else {
            saveState = "保存失败"
            errorMessage = "无法打开历史数据库，已取消退出。当前编辑仍保留，请恢复数据库访问后重试。"
            return false
        }
        autosaveTask?.cancel()
        revisionTask?.cancel()
        saveState = "正在保存"
        do {
            let structure = try await projectStructureSnapshot()
            try await store.replaceStructure(documentID: documentID, structure: structure)
            if hasUserEdits, !segments.isEmpty {
                let revision = try await store.createRevision(documentID: documentID, segments: segments, reason: "退出前保存")
                revisions.insert(revision, at: 0)
            }
            saveState = "已保存"
            return true
        } catch {
            saveState = "保存失败"
            errorMessage = "退出前保存失败，已取消退出，当前编辑仍保留：\(error.localizedDescription)"
            return false
        }
    }

    func saveWords(_ snapshot: [WordTiming]? = nil) async {
        guard let store, let documentID else { return }
        do {
            try await store.replaceWords(documentID: documentID, words: snapshot ?? words)
        } catch {
            saveState = "保存失败"
            errorMessage = error.localizedDescription
        }
    }

    func createRevision(reason: String) async {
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
            kind: object["kind"]?.stringValue ?? "unknown",
            downloadState: object["downloadState"]?.stringValue ?? "unknown",
            validationState: object["validationState"]?.stringValue ?? "unverified",
            expectedDownloadBytes: object["expectedDownloadBytes"]?.intValue ?? 0,
            enabled: object["enabled"]?.boolValue ?? false,
            supportsStreaming: object["supportsStreaming"]?.boolValue ?? false,
            roles: object["roles"]?.arrayValue?.compactMap(\.stringValue) ?? []
        )
    }

    func completeTranscriptImport(revisions: [RevisionSummary]) {
        alignmentState = words.isEmpty ? "需重新对齐" : "已导入 · \(words.count) 字词"
        self.revisions = revisions
        saveState = "已保存"
        resetTranscriptUndoHistory()
    }

    nonisolated static func formatTimestamp(
        _ seconds: Double,
        precision: TimeDisplayPrecision = .milliseconds
    ) -> String {
        let scale = precision.rawValue
        guard seconds.isFinite,
              let units = Int(exactly: (max(seconds, 0) * Double(scale)).rounded()) else { return "时间无效" }
        let hours = units / (3_600 * scale)
        let minutes = (units / (60 * scale)) % 60
        let wholeSeconds = (units / scale) % 60
        guard precision.fractionDigits > 0 else {
            return String(format: "%02lld:%02lld:%02lld", Int64(hours), Int64(minutes), Int64(wholeSeconds))
        }
        let remainder = units % scale
        return String(
            format: "%02lld:%02lld:%02lld.%0*d",
            Int64(hours), Int64(minutes), Int64(wholeSeconds), precision.fractionDigits, remainder
        )
    }

    nonisolated static func waveformSampleCount(forDuration duration: Double) -> Int {
        guard duration.isFinite else { return 2_048 }
        let bounded = min(32_768.0, max(2_048.0, max(duration, 0) * 1_000))
        return Int(bounded.rounded(.up))
    }

    nonisolated static func normalizeTimestampInput(_ value: String) -> String {
        var normalized = ""
        var colonCount = 0
        var hasDecimalPoint = false
        var fractionalDigits = 0

        for scalar in value.unicodeScalars {
            let character: Character?
            switch scalar.value {
            case 0xFF10...0xFF19:
                character = Character(String(UnicodeScalar(scalar.value - 0xFEE0)!))
            case 0xFF1A:
                character = ":"
            case 0x3002, 0xFF0E:
                character = "."
            default:
                character = Character(String(scalar))
            }
            guard let character else { continue }
            if character.isNumber {
                if hasDecimalPoint {
                    guard fractionalDigits < 3 else { continue }
                    fractionalDigits += 1
                }
                normalized.append(character)
            } else if character == ":", colonCount < 2, !hasDecimalPoint {
                normalized.append(character)
                colonCount += 1
            } else if character == ".", colonCount == 2, !hasDecimalPoint {
                normalized.append(character)
                hasDecimalPoint = true
            }
        }
        return normalized
    }

    static func parseTimestamp(_ value: String) -> Double? {
        let parts = value.split(separator: ":")
        guard parts.count == 3,
              let hours = Double(parts[0]),
              let minutes = Double(parts[1]),
              let seconds = Double(parts[2]),
              hours.isFinite, minutes.isFinite, seconds.isFinite,
              hours >= 0,
              minutes >= 0, minutes < 60,
              seconds >= 0, seconds < 60 else { return nil }
        let total = hours * 3_600 + minutes * 60 + seconds
        guard total.isFinite, Int(exactly: (total * 1_000).rounded()) != nil else { return nil }
        return total
    }
}
