import Foundation

@MainActor
final class KaraokeViewModel: ObservableObject {
    typealias OutputEventSource = @MainActor ([String]) -> AsyncThrowingStream<BackendMessage, Error>
    typealias StoredProjectLoader = @MainActor (String) async throws -> KaraokeProject?
    typealias StoredRevisionsLoader = @MainActor (String) async throws -> [KaraokeRevisionSummary]
    @Published var project = KaraokeProject.empty {
        didSet { projectVersion &+= 1 }
    }
    @Published var selectedLineID: String?
    @Published var selectedUnitID: String?
    @Published private(set) var revisions: [KaraokeRevisionSummary] = []
    @Published private(set) var saveState = "尚无歌词"
    @Published private(set) var outputState = "尚未导出"
    @Published private(set) var isOutputting = false

    private unowned let fileViewModel: AppViewModel
    private let undoManager: UndoManager
    private let backend: BackendClient?
    private let outputEventSource: OutputEventSource?
    private let storedProjectLoader: StoredProjectLoader?
    private let storedRevisionsLoader: StoredRevisionsLoader?
    private var saveTask: Task<Bool, Never>?
    private var revisionTask: Task<Void, Never>?
    private var outputInvocation: BackendInvocation?
    private var hasPendingMediaAttachment = false
    private var exportedJSONSnapshot: KaraokeProject?
    private var exportedJSONURL: URL?
    private var outputCancellationRequested = false
    private var projectVersion = 0
    private var mediaGeneration = 0
    private var boundDocumentID: String?
    private var hasLoadedCurrentMedia = false
    private var pendingRestore: PendingRestore?

    private struct MediaContext: Sendable {
        let documentID: String
        let generation: Int
    }

    private struct PendingRestore {
        let id: UUID
        let context: MediaContext
        let task: Task<Bool, Never>
    }

    init(
        fileViewModel: AppViewModel,
        undoManager: UndoManager = UndoManager(),
        outputEventSource: OutputEventSource? = nil,
        storedProjectLoader: StoredProjectLoader? = nil,
        storedRevisionsLoader: StoredRevisionsLoader? = nil
    ) {
        self.fileViewModel = fileViewModel
        self.undoManager = undoManager
        self.outputEventSource = outputEventSource
        self.storedProjectLoader = storedProjectLoader
        self.storedRevisionsLoader = storedRevisionsLoader
        if outputEventSource == nil {
            backend = try? BackendClient()
        } else {
            backend = nil
        }
    }

    var selectedLine: KaraokeLine? {
        guard let selectedLineID else { return nil }
        return project.lines.first(where: { $0.id == selectedLineID })
    }

    var selectedUnit: KaraokeUnit? {
        guard let selectedUnitID else { return nil }
        return project.units.first(where: { $0.id == selectedUnitID })
    }

    func prepareForMediaImport(preserveUnattachedLyrics: Bool) {
        if preserveUnattachedLyrics {
            invalidateMediaContext()
            hasPendingMediaAttachment = true
            saveState = "等待附着媒体"
            return
        }
        resetForNewMedia()
    }

    func resetForNewMedia() {
        invalidateMediaContext()
        project = .empty
        selectedLineID = nil
        selectedUnitID = nil
        revisions = []
        saveState = "尚无歌词"
        outputState = "尚未导出"
        hasPendingMediaAttachment = false
        exportedJSONSnapshot = nil
        exportedJSONURL = nil
    }

    func load(project: KaraokeProject?) async {
        invalidateMediaContext()
        self.project = project ?? .empty
        exportedJSONSnapshot = nil
        exportedJSONURL = nil
        selectFirstLineAndUnit()
        saveState = self.project.lines.isEmpty ? "尚无歌词" : "工程已载入"
        hasPendingMediaAttachment = false
        guard let store = fileViewModel.store, let context = currentMediaContext() else { return }
        let snapshot = self.project
        _ = await enqueueWorkingCopySave(
            snapshot: snapshot,
            context: context,
            store: store,
            revisionReason: snapshot.lines.isEmpty ? nil : "载入歌词工程"
        ).value
    }

    func attachPendingLyricsIfNeeded() async {
        guard hasPendingMediaAttachment,
              let store = fileViewModel.store,
              let context = currentMediaContext() else { return }
        _ = await enqueueWorkingCopySave(
            snapshot: project,
            context: context,
            store: store,
            revisionReason: "歌词附着媒体"
        ).value
    }

    func synchronizeWithCurrentMedia() async {
        guard fileViewModel.documentID != nil else { return }
        if hasPendingMediaAttachment {
            await attachPendingLyricsIfNeeded()
        } else {
            await loadStoredProjectIfAvailable()
        }
    }

    func loadStoredProjectIfAvailable() async {
        guard let store = fileViewModel.store,
              let context = currentMediaContext(),
              !hasLoadedCurrentMedia else { return }
        let version = projectVersion
        var completionVersion = version
        do {
            let stored: KaraokeProject?
            if let storedProjectLoader {
                stored = try await storedProjectLoader(context.documentID)
            } else {
                stored = try await store.loadKaraokeProject(documentID: context.documentID)
            }
            guard !Task.isCancelled, isCurrent(context), projectVersion == version,
                  !hasLoadedCurrentMedia else { return }
            project = stored ?? .empty
            hasLoadedCurrentMedia = true
            selectFirstLineAndUnit()
            let loadedVersion = projectVersion
            completionVersion = loadedVersion
            let storedRevisions: [KaraokeRevisionSummary]
            if let storedRevisionsLoader {
                storedRevisions = try await storedRevisionsLoader(context.documentID)
            } else {
                storedRevisions = try await store.loadKaraokeRevisions(documentID: context.documentID)
            }
            guard !Task.isCancelled, isCurrent(context), projectVersion == loadedVersion else { return }
            revisions = storedRevisions
            saveState = stored == nil ? "尚无歌词" : "已载入自动保存"
        } catch {
            guard !Task.isCancelled, isCurrent(context), projectVersion == completionVersion else { return }
            fileViewModel.errorMessage = error.localizedDescription
        }
    }

    func generateFromTranscript() {
        guard !fileViewModel.segments.isEmpty else {
            fileViewModel.errorMessage = "当前工程还没有可用于生成歌词的转录结果。"
            return
        }
        let previousSingerByLineID = Dictionary(
            uniqueKeysWithValues: project.lines.map { ($0.id, $0.singerID) }
        )
        let fallbackSingerID = project.singers.first?.id ?? KaraokeSinger.defaultSinger.id
        var generated = project
        if generated.singers.isEmpty { generated.singers = [.defaultSinger] }
        generated.lines = fileViewModel.segments.map { segment in
            KaraokeLine(
                id: segment.id,
                text: segment.text,
                language: segment.language,
                singerID: previousSingerByLineID[segment.id] ?? fallbackSingerID,
                boundary: ProjectTextBoundary(
                    startSeconds: segment.timingState == .unresolved ? nil : segment.startSeconds,
                    endSeconds: segment.timingState == .unresolved ? nil : segment.endSeconds,
                    state: segment.timingState
                )
            )
        }
        generated.units = []
        for line in generated.lines {
            guard let lineStart = line.boundary.startSeconds,
                  let lineEnd = line.boundary.endSeconds else { continue }
            generated.units.append(contentsOf: fileViewModel.words.filter {
                $0.startSeconds >= lineStart && $0.endSeconds <= lineEnd
            }.map { word in
                KaraokeUnit(
                    id: word.id,
                    lineID: line.id,
                    text: word.text,
                    ruby: "",
                    romanization: "",
                    level: .word,
                    boundary: ProjectTextBoundary(
                        startSeconds: word.startSeconds,
                        endSeconds: word.endSeconds,
                        state: word.timingState
                    )
                )
            })
        }
        project = generated
        selectedLineID = generated.lines.first?.id
        selectedUnitID = selectedLineID.flatMap { generated.units(for: $0).first?.id }
        persist(reason: "从当前转录生成歌词", immediateRevision: true)
    }

    func importLyrics(from url: URL) {
        do {
            project = try KaraokeImportParser.parse(url: url)
            hasPendingMediaAttachment = fileViewModel.importedURL == nil
            selectedLineID = project.lines.first?.id
            selectedUnitID = selectedLineID.flatMap { project.units(for: $0).first?.id }
            persist(reason: "导入歌词文件", immediateRevision: true)
        } catch {
            fileViewModel.errorMessage = error.localizedDescription
        }
    }

    func selectLine(_ id: String) {
        selectedLineID = id
        selectedUnitID = project.units(for: id).first?.id
    }

    func line(at seconds: Double) -> KaraokeLine? {
        project.lines.last { line in
            guard let start = line.boundary.startSeconds else { return false }
            return start <= seconds
        }.flatMap { line in
            guard let end = line.boundary.endSeconds else { return line }
            return seconds <= end ? line : nil
        }
    }

    func wipeProgress(for line: KaraokeLine, at seconds: Double) -> Double {
        let timedUnits = project.units(for: line.id).filter {
            $0.boundary.state == .aligned || $0.boundary.state == .manual
        }
        if !timedUnits.isEmpty {
            var completed = 0.0
            let total = Double(timedUnits.count)
            for unit in timedUnits {
                guard let start = unit.boundary.startSeconds,
                      let end = unit.boundary.endSeconds else { continue }
                if seconds >= end {
                    completed += 1
                } else if seconds > start {
                    completed += min(max((seconds - start) / max(end - start, 0.001), 0), 1)
                    break
                } else {
                    break
                }
            }
            return min(max(completed / total, 0), 1)
        }
        guard let start = line.boundary.startSeconds,
              let end = line.boundary.endSeconds else { return 0 }
        return min(max((seconds - start) / max(end - start, 0.001), 0), 1)
    }

    func addLine(after lineID: String?) {
        let index = lineID.flatMap { id in project.lines.firstIndex(where: { $0.id == id }) }
            ?? project.lines.indices.last
        let insertionIndex = index.map { $0 + 1 } ?? 0
        let previousEnd = index.flatMap { project.lines[$0].boundary.endSeconds }
        let newLine = KaraokeLine(
            id: UUID().uuidString,
            text: "",
            language: selectedLine?.language ?? "und",
            singerID: selectedLine?.singerID ?? project.singers.first?.id ?? "lead",
            boundary: ProjectTextBoundary(
                startSeconds: previousEnd,
                endSeconds: previousEnd,
                state: .unresolved
            )
        )
        project.lines.insert(newLine, at: insertionIndex)
        selectedLineID = newLine.id
        selectedUnitID = nil
        persist(reason: "新增歌词行")
    }

    func deleteLine(_ id: String) {
        project.lines.removeAll { $0.id == id }
        project.units.removeAll { $0.lineID == id }
        selectedLineID = project.lines.first?.id
        selectedUnitID = selectedLineID.flatMap { project.units(for: $0).first?.id }
        persist(reason: "删除歌词行")
    }

    func mergeLineWithNext(_ id: String) {
        guard let index = project.lines.firstIndex(where: { $0.id == id }),
              index + 1 < project.lines.count else { return }
        let next = project.lines.remove(at: index + 1)
        project.lines[index].text += next.text
        project.lines[index].boundary.endSeconds = next.boundary.endSeconds
        project.lines[index].boundary.state = .manual
        for unitIndex in project.units.indices where project.units[unitIndex].lineID == next.id {
            project.units[unitIndex].lineID = id
        }
        persist(reason: "合并歌词行")
    }

    func splitLineAtMiddle(_ id: String) {
        guard let index = project.lines.firstIndex(where: { $0.id == id }) else { return }
        let characters = Array(project.lines[index].text)
        guard characters.count > 1 else { return }
        let split = characters.count / 2
        let firstText = String(characters[..<split]).trimmingCharacters(in: .whitespaces)
        let secondText = String(characters[split...]).trimmingCharacters(in: .whitespaces)
        guard !firstText.isEmpty, !secondText.isEmpty else { return }
        let originalEnd = project.lines[index].boundary.endSeconds
        let midpoint: Double?
        if let start = project.lines[index].boundary.startSeconds, let end = originalEnd {
            midpoint = start + (end - start) / 2
        } else {
            midpoint = nil
        }
        project.lines[index].text = firstText
        project.lines[index].boundary.endSeconds = midpoint
        project.lines[index].boundary.state = .unresolved
        project.units.removeAll { $0.lineID == id }
        let next = KaraokeLine(
            id: UUID().uuidString,
            text: secondText,
            language: project.lines[index].language,
            singerID: project.lines[index].singerID,
            boundary: ProjectTextBoundary(
                startSeconds: midpoint,
                endSeconds: originalEnd,
                state: .unresolved
            )
        )
        project.lines.insert(next, at: index + 1)
        selectedLineID = next.id
        selectedUnitID = nil
        persist(reason: "拆分歌词行")
    }

    func updateLineText(id: String, text: String) {
        guard let index = project.lines.firstIndex(where: { $0.id == id }) else { return }
        project.lines[index].text = text
        persist(reason: "修改歌词正文")
    }

    func updateLineBoundary(id: String, start: Double, end: Double) {
        guard start >= 0, end >= start,
              let index = project.lines.firstIndex(where: { $0.id == id }) else { return }
        project.lines[index].boundary = ProjectTextBoundary(
            startSeconds: start,
            endSeconds: end,
            state: .manual
        )
        persist(reason: "修改歌词行时间")
    }

    func setSinger(lineID: String, singerID: String) {
        guard let index = project.lines.firstIndex(where: { $0.id == lineID }) else { return }
        project.lines[index].singerID = singerID
        persist(reason: "修改歌手角色")
    }

    func regenerateUnits(lineID: String, level: KaraokeUnitLevel) {
        guard let line = project.lines.first(where: { $0.id == lineID }) else { return }
        project.units.removeAll { $0.lineID == lineID }
        let pieces: [String]
        if level == .word, line.text.contains(where: \.isWhitespace) {
            pieces = line.text.split(whereSeparator: \.isWhitespace).map(String.init)
        } else {
            pieces = line.text.map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
        let start = line.boundary.startSeconds
        let end = line.boundary.endSeconds
        let duration: Double?
        if let start, let end {
            duration = end - start
        } else {
            duration = nil
        }
        project.units.append(contentsOf: pieces.enumerated().map { offset, text in
            let unitStart = start.flatMap { base in duration.map { base + $0 * Double(offset) / Double(max(pieces.count, 1)) } }
            let unitEnd = start.flatMap { base in duration.map { base + $0 * Double(offset + 1) / Double(max(pieces.count, 1)) } }
            return KaraokeUnit(
                id: UUID().uuidString,
                lineID: lineID,
                text: text,
                ruby: "",
                romanization: "",
                level: level,
                boundary: ProjectTextBoundary(
                    startSeconds: unitStart,
                    endSeconds: unitEnd,
                    state: .unresolved
                )
            )
        })
        selectedUnitID = project.units(for: lineID).first?.id
        persist(reason: "重新生成演唱单元")
    }

    func updateUnit(
        id: String,
        text: String? = nil,
        ruby: String? = nil,
        romanization: String? = nil
    ) {
        guard let index = project.units.firstIndex(where: { $0.id == id }) else { return }
        if let text { project.units[index].text = text }
        if let ruby { project.units[index].ruby = ruby }
        if let romanization { project.units[index].romanization = romanization }
        persist(reason: "修改演唱单元")
    }

    func updateUnitBoundary(id: String, start: Double, end: Double) {
        guard start >= 0, end >= start,
              let index = project.units.firstIndex(where: { $0.id == id }) else { return }
        let line = project.lines.first(where: { $0.id == project.units[index].lineID })
        guard start >= (line?.boundary.startSeconds ?? 0),
              end <= (line?.boundary.endSeconds ?? .greatestFiniteMagnitude) else {
            fileViewModel.errorMessage = "演唱单元时间必须位于所属歌词行内。"
            return
        }
        project.units[index].boundary = ProjectTextBoundary(
            startSeconds: start,
            endSeconds: end,
            state: .manual
        )
        persist(reason: "修改演唱单元时间")
    }

    func addSinger() {
        let singer = KaraokeSinger(
            id: UUID().uuidString,
            name: "新歌手",
            accentColorHex: "#F178AB"
        )
        project.singers.append(singer)
        persist(reason: "新增歌手角色")
    }

    func removeSinger(_ id: String) {
        guard id != KaraokeSinger.defaultSinger.id else { return }
        project.singers.removeAll { $0.id == id }
        for index in project.lines.indices where project.lines[index].singerID == id {
            project.lines[index].singerID = KaraokeSinger.defaultSinger.id
        }
        persist(reason: "删除歌手角色")
    }

    func updateSinger(
        id: String,
        name: String? = nil,
        base: String? = nil,
        wipe: String? = nil
    ) {
        guard let singer = project.singers.first(where: { $0.id == id }) else { return }
        var replacement = singer
        if let name { replacement.name = name }
        if let base { replacement.baseColorHex = base }
        if let wipe { replacement.wipeColorHex = wipe }
        replaceSinger(id: id, with: replacement, reason: "修改歌手样式")
    }

    func updateSingerAccent(id: String, accentHex: String) {
        guard let singer = project.singers.first(where: { $0.id == id }) else { return }
        var replacement = singer
        replacement.accentColorHex = KaraokePaletteGenerator.normalizedHex(accentHex)
        if replacement.automaticallyDerivesPalette {
            replacement.recalculatePalette()
        }
        replaceSinger(id: id, with: replacement, reason: "修改歌手主色")
    }

    func setSingerAutomaticDerivation(id: String, enabled: Bool) {
        guard let singer = project.singers.first(where: { $0.id == id }) else { return }
        var replacement = singer
        replacement.automaticallyDerivesPalette = enabled
        if enabled { replacement.recalculatePalette() }
        replaceSinger(id: id, with: replacement, reason: "修改自动配色")
    }

    func recalculateSingerPalette(id: String) {
        guard let singer = project.singers.first(where: { $0.id == id }) else { return }
        var replacement = singer
        replacement.recalculatePalette()
        replaceSinger(id: id, with: replacement, reason: "重算歌手配色")
    }

    func updateSingerVisualState(
        id: String,
        state: KaraokeVocalState,
        _ transform: (inout KaraokeVisualState) -> Void
    ) {
        guard let singer = project.singers.first(where: { $0.id == id }) else { return }
        var replacement = singer
        switch state {
        case .unsung: transform(&replacement.unsungStyle)
        case .sung: transform(&replacement.sungStyle)
        }
        replaceSinger(id: id, with: replacement, reason: "修改歌手配色细则")
    }

    private func replaceSinger(
        id: String,
        with replacement: KaraokeSinger,
        reason: String
    ) {
        guard let index = project.singers.firstIndex(where: { $0.id == id }) else { return }
        let previous = project.singers[index]
        guard previous != replacement else { return }
        undoManager.registerUndo(withTarget: self) { target in
            target.replaceSinger(id: id, with: previous, reason: reason)
        }
        undoManager.setActionName(reason)
        project.singers[index] = replacement
        persist(reason: reason)
    }

    func updateStyle(_ transform: (inout KaraokeStyle) -> Void) {
        transform(&project.style)
        persist(reason: "修改字幕样式")
    }

    func updatePreview(_ transform: (inout KaraokePreviewSettings) -> Void) {
        transform(&project.preview)
        persist(reason: "修改预览设置")
    }

    func restore(_ revision: KaraokeRevisionSummary) {
        guard let store = fileViewModel.store, let context = currentMediaContext() else { return }
        let previousSave = saveTask
        previousSave?.cancel()
        revisionTask?.cancel()
        let version = projectVersion
        hasLoadedCurrentMedia = true
        saveState = "正在恢复歌词版本"
        let task = Task {
            _ = await previousSave?.value
            guard !Task.isCancelled, isCurrent(context), projectVersion == version else { return false }
            var completionVersion = version
            do {
                let restored = try await store.restoreKaraokeRevision(
                    documentID: context.documentID,
                    revisionID: revision.id
                )
                guard !Task.isCancelled, isCurrent(context), projectVersion == version else { return false }
                project = restored.project
                selectFirstLineAndUnit()
                let restoredVersion = projectVersion
                completionVersion = restoredVersion
                let storedRevisions = try await store.loadKaraokeRevisions(documentID: context.documentID)
                guard !Task.isCancelled, isCurrent(context), projectVersion == restoredVersion else { return false }
                revisions = storedRevisions
                saveState = "已恢复歌词版本"
                return true
            } catch {
                guard !Task.isCancelled, isCurrent(context), projectVersion == completionVersion else { return false }
                saveState = "保存失败"
                fileViewModel.errorMessage = error.localizedDescription
                return false
            }
        }
        saveTask = task
        pendingRestore = PendingRestore(id: UUID(), context: context, task: task)
    }

    func export(to url: URL, format: String, overwrite: Bool) {
        guard !isOutputting else { return }
        let snapshot = project
        runBackendOutput(
            arguments: ["karaoke.export", temporaryInputPath(for: snapshot), "--format", format, "--output", url.path]
                + (overwrite ? ["--overwrite"] : []),
            successEvent: "karaoke.export.result",
            workingLabel: "正在导出歌词",
            successLabel: "歌词已导出",
            outputURL: url,
            completeJSONSnapshot: format == "json" ? snapshot : nil
        )
    }

    func cancelOutput() {
        guard isOutputting else { return }
        outputCancellationRequested = true
        outputState = "正在取消"
        outputInvocation?.cancel()
    }

    func renderVideo(to url: URL, overwrite: Bool) {
        guard !isOutputting else { return }
        guard let mediaURL = fileViewModel.importedURL else {
            fileViewModel.errorMessage = "请先导入带画面的视频。"
            return
        }
        runBackendOutput(
            arguments: [
                "karaoke.render", temporaryInputPath(for: project),
                "--media", mediaURL.path,
                "--output", url.path,
            ] + (overwrite ? ["--overwrite"] : []),
            successEvent: "karaoke.render.result",
            workingLabel: "正在生成视频",
            successLabel: "视频已生成",
            outputURL: url,
            securityScopedURL: mediaURL
        )
    }

    private func temporaryInputPath(for snapshot: KaraokeProject) -> String {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "multi-asr-karaoke-\(UUID().uuidString).json")
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(snapshot).write(to: url, options: .atomic)
            return url.path
        } catch {
            fileViewModel.errorMessage = "无法准备歌词导出：\(error.localizedDescription)"
            return ""
        }
    }

    private func runBackendOutput(
        arguments: [String],
        successEvent: String,
        workingLabel: String,
        successLabel: String,
        outputURL: URL,
        securityScopedURL: URL? = nil,
        completeJSONSnapshot: KaraokeProject? = nil
    ) {
        guard backend != nil || outputEventSource != nil, arguments.count > 1, !arguments[1].isEmpty else {
            if backend == nil, outputEventSource == nil { fileViewModel.errorMessage = "本地后端不可用。" }
            return
        }
        isOutputting = true
        outputCancellationRequested = false
        outputState = workingLabel
        Task {
            let inputURL = URL(fileURLWithPath: arguments[1])
            defer {
                try? FileManager.default.removeItem(at: inputURL)
                outputInvocation = nil
                isOutputting = false
            }
            guard !outputCancellationRequested else {
                outputState = "已取消"
                return
            }
            let normalizedOutputURL = outputURL.standardizedFileURL.resolvingSymlinksInPath()
            if exportedJSONURL == normalizedOutputURL {
                // Replacement can publish before its result reaches the UI, even when canceled.
                exportedJSONSnapshot = nil
                exportedJSONURL = nil
            }
            let accessed = securityScopedURL?.startAccessingSecurityScopedResource() ?? false
            defer { if accessed { securityScopedURL?.stopAccessingSecurityScopedResource() } }
            do {
                var completed = false
                var wasCanceled = false
                var receivedFailure = false
                let invocation = outputEventSource == nil ? backend?.start(arguments: arguments) : nil
                outputInvocation = invocation
                guard let events = outputEventSource?(arguments) ?? invocation?.events else { return }
                for try await message in events {
                    if message.event == successEvent {
                        completed = true
                        if !outputCancellationRequested { outputState = successLabel }
                    } else if message.event == "karaoke.canceled" {
                        completed = true
                        wasCanceled = true
                        outputState = "已取消"
                    } else if message.event.hasSuffix(".error") {
                        receivedFailure = true
                        fileViewModel.errorMessage = message.errorMessage ?? "歌词输出失败。"
                    }
                }
                await invocation?.waitUntilExit()
                if outputCancellationRequested {
                    wasCanceled = true
                    outputState = "已取消"
                }
                if completed, !wasCanceled, !receivedFailure, let completeJSONSnapshot {
                    // The backend exported this input, not any edits made while it was running.
                    exportedJSONSnapshot = completeJSONSnapshot
                    exportedJSONURL = normalizedOutputURL
                    if fileViewModel.documentID == nil, project == completeJSONSnapshot {
                        saveState = "歌词JSON已保存"
                    }
                }
                if !completed, !wasCanceled, fileViewModel.errorMessage == nil {
                    fileViewModel.errorMessage = "歌词输出未返回完成结果。"
                }
            } catch {
                fileViewModel.errorMessage = error.localizedDescription
            }
        }
    }

    private func invalidateMediaContext() {
        mediaGeneration &+= 1
        boundDocumentID = nil
        hasLoadedCurrentMedia = false
        pendingRestore = nil
        saveTask?.cancel()
        revisionTask?.cancel()
    }

    private func currentMediaContext() -> MediaContext? {
        guard let documentID = fileViewModel.documentID else { return nil }
        if boundDocumentID != documentID {
            invalidateMediaContext()
            boundDocumentID = documentID
        }
        return MediaContext(documentID: documentID, generation: mediaGeneration)
    }

    private func isCurrent(_ context: MediaContext) -> Bool {
        mediaGeneration == context.generation
            && boundDocumentID == context.documentID
            && fileViewModel.documentID == context.documentID
    }

    private func selectFirstLineAndUnit() {
        selectedLineID = project.lines.first?.id
        selectedUnitID = selectedLineID.flatMap { project.units(for: $0).first?.id }
    }

    /// Canceled writes may already be inside SQLite. Wait for them before the
    /// next write so an older snapshot cannot complete after its replacement.
    @discardableResult
    private func enqueueWorkingCopySave(
        snapshot: KaraokeProject,
        context: MediaContext,
        store: TranscriptStore,
        revisionReason: String? = nil,
        delay: Duration? = nil,
        failurePrefix: String = ""
    ) -> Task<Bool, Never> {
        pendingRestore = nil
        let previousSave = saveTask
        previousSave?.cancel()
        let version = projectVersion
        hasLoadedCurrentMedia = true
        let task = Task {
            _ = await previousSave?.value
            if let delay {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, isCurrent(context), projectVersion == version else { return false }
            do {
                try await store.saveKaraokeProject(documentID: context.documentID, project: snapshot)
                guard !Task.isCancelled, isCurrent(context), projectVersion == version else { return false }
                if let revisionReason {
                    _ = try await store.createKaraokeRevision(
                        documentID: context.documentID,
                        project: snapshot,
                        reason: revisionReason
                    )
                    guard !Task.isCancelled, isCurrent(context), projectVersion == version else { return false }
                    let storedRevisions = try await store.loadKaraokeRevisions(documentID: context.documentID)
                    guard !Task.isCancelled, isCurrent(context), projectVersion == version else { return false }
                    revisions = storedRevisions
                }
                hasPendingMediaAttachment = false
                saveState = "已保存"
                return true
            } catch {
                guard !Task.isCancelled, isCurrent(context), projectVersion == version else { return false }
                saveState = "保存失败"
                fileViewModel.errorMessage = failurePrefix + error.localizedDescription
                return false
            }
        }
        saveTask = task
        return task
    }

    private func persist(reason: String, immediateRevision: Bool = false) {
        revisionTask?.cancel()
        let snapshot = project
        saveState = "保存中"
        guard let store = fileViewModel.store, let context = currentMediaContext() else {
            saveState = "等待媒体记录"
            return
        }
        let version = projectVersion
        enqueueWorkingCopySave(
            snapshot: snapshot,
            context: context,
            store: store,
            delay: immediateRevision ? nil : .milliseconds(300)
        )
        revisionTask = Task {
            if !immediateRevision {
                try? await Task.sleep(for: .seconds(2))
            }
            guard !Task.isCancelled, isCurrent(context), projectVersion == version else { return }
            do {
                _ = try await store.createKaraokeRevision(
                    documentID: context.documentID,
                    project: snapshot,
                    reason: reason
                )
                guard !Task.isCancelled, isCurrent(context), projectVersion == version else { return }
                let storedRevisions = try await store.loadKaraokeRevisions(documentID: context.documentID)
                guard !Task.isCancelled, isCurrent(context), projectVersion == version else { return }
                revisions = storedRevisions
            } catch {
                guard !Task.isCancelled, isCurrent(context), projectVersion == version else { return }
                fileViewModel.errorMessage = error.localizedDescription
            }
        }
    }

    func flushForTermination() async -> Bool {
        // A queued restore has not necessarily changed project yet. Finish that
        // request before taking a snapshot or accepting an empty project as saved.
        while let restore = pendingRestore {
            let restored = await restore.task.value
            guard isCurrent(restore.context) else {
                fileViewModel.errorMessage = "恢复期间媒体发生变化，已取消退出，请重试。"
                return false
            }
            guard pendingRestore?.id == restore.id else {
                if pendingRestore != nil { continue }
                fileViewModel.errorMessage = "恢复期间歌词发生变化，已取消退出，请重试。"
                return false
            }
            guard restored else {
                let message = "歌词版本恢复未完成，已取消退出。当前歌词仍保留，请重试恢复。"
                if fileViewModel.errorMessage?.hasPrefix(message) != true {
                    let detail = fileViewModel.errorMessage.map { "\n\($0)" } ?? ""
                    fileViewModel.errorMessage = message + detail
                }
                return false
            }
            pendingRestore = nil
        }
        guard !isOutputting else {
            fileViewModel.errorMessage = "歌词输出仍在运行，已取消退出。请先取消当前任务或等待完成。"
            return false
        }
        guard project != .empty || saveState == "保存中" || saveState == "保存失败" else { return true }
        if fileViewModel.documentID == nil, exportedJSONSnapshot == project { return true }
        guard let store = fileViewModel.store, let context = currentMediaContext() else {
            fileViewModel.errorMessage = "当前歌词尚未保存到媒体记录，已取消退出。请先导出歌词JSON，或关联媒体并保存后再退出。"
            return false
        }
        let pendingRevision = revisionTask
        pendingRevision?.cancel()
        await pendingRevision?.value
        guard isCurrent(context) else { return false }
        let version = projectVersion
        let saved = await enqueueWorkingCopySave(
            snapshot: project,
            context: context,
            store: store,
            failurePrefix: "退出前歌词保存失败，已取消退出，当前歌词仍保留："
        ).value
        if !saved, isCurrent(context), projectVersion != version {
            fileViewModel.errorMessage = "保存期间歌词发生变化，已取消退出，请重试。"
        }
        return saved
    }

}
