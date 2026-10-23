import AppKit
import SwiftUI
import UniformTypeIdentifiers

private enum SelectionTimeField: Hashable {
    case start
    case end
}

private struct TranscriptTimestampButtonStyle: ButtonStyle {
    let accent: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(
                configuration.isPressed ? accent.opacity(0.18) : Color.clear,
                in: .rect(cornerRadius: 5)
            )
            .opacity(configuration.isPressed ? 0.72 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

private enum TranscriptResultMode: String, CaseIterable, Identifiable {
    case paragraph
    case sentence
    case word

    var id: String { rawValue }

    var label: String {
        switch self {
        case .paragraph: "段落"
        case .sentence: "句子"
        case .word: "字词"
        }
    }
}

struct ContentView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ObservedObject private var runtime: AppRuntime
    @ObservedObject private var viewModel: AppViewModel
    @ObservedObject private var realtime: RealtimeViewModel
    @ObservedObject private var karaoke: KaraokeViewModel
    @ObservedObject private var memoryPressure: MemoryPressureMonitor
    @ObservedObject private var applicationShortcuts: ApplicationShortcutManager
    @ObservedObject private var preferences: AppPreferences
    @StateObject private var playback: PlaybackController
    @State private var showingFileImporter = false
    @State private var currentProjectURL: URL?
    @State private var pendingImportURL: URL?
    @State private var pendingImportPreservesKaraoke = false
    @State private var showingImportReplacementConfirmation = false
    @State private var isDropTargeted = false
    @State private var navigationSplitVisibility = NavigationSplitViewVisibility.all
    @State private var showTimestamps = true
    @State private var displayPrecision = TimeDisplayPrecision.milliseconds
    @State private var isAutoFollowEnabled = true
    @State private var resultMode = TranscriptResultMode.paragraph
    @State private var isTimeEditing = false
    @State private var selectedItemID: String?
    @State private var editingWordID: String?
    @State private var lastAutoFollowTargetID: String?
    @State private var showingRetranscriptionConfirmation = false
    @State private var showingModelConfirmation = false
    @State private var pendingPreserveResults = true
    @State private var pendingConfirmedModelID: String?
    @State private var revisionToPreview: RevisionSummary?
    @State private var waveformZoom = 1.0
    @State private var waveformCenterSeconds = 0.0
    @State private var waveformPixelWidth = 800.0
    @State private var fileWorkspaceWidth = 1_200.0
    @State private var showingCompactInspector = false
    @State private var showingCompactNavigation = false
    @FocusState private var focusedTimeField: SelectionTimeField?
    @FocusState private var focusedTranscriptItemID: String?

    init(runtime: AppRuntime = .shared) {
        _playback = StateObject(wrappedValue: PlaybackController(modelTasks: runtime.modelTasks))
        _runtime = ObservedObject(wrappedValue: runtime)
        _viewModel = ObservedObject(wrappedValue: runtime.fileViewModel)
        _realtime = ObservedObject(wrappedValue: runtime.realtimeViewModel)
        _karaoke = ObservedObject(wrappedValue: runtime.karaokeViewModel)
        _memoryPressure = ObservedObject(wrappedValue: runtime.memoryPressure)
        _applicationShortcuts = ObservedObject(wrappedValue: runtime.applicationShortcuts)
        _preferences = ObservedObject(wrappedValue: runtime.preferences)
    }

    private var accent: Color { preferences.controlTint }

    var body: some View {
        GeometryReader { geometry in
            Group {
                if geometry.size.width < 760 {
                    compactMainNavigation
                } else {
                    regularMainNavigation
                        .onAppear {
                            if navigationSplitVisibility == .detailOnly {
                                navigationSplitVisibility = .all
                            }
                        }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .tint(preferences.controlTint)
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        .background(MainWindowAccessor(runtime: runtime))
        .onAppear {
            runtime.installApplicationServices()
            configureApplicationShortcuts()
            DispatchQueue.main.async { focusedTimeField = nil }
        }
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.data, .audio, .movie],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case let .success(urls):
                guard let url = urls.first else { return }
                requestImport(url)
            case let .failure(error):
                viewModel.errorMessage = error.localizedDescription
            }
        }
        .confirmationDialog(
            "导入新文件前是否保存当前工程？",
            isPresented: $showingImportReplacementConfirmation,
            titleVisibility: .visible
        ) {
            Button("保存并导入") {
                guard let url = pendingImportURL else { return }
                saveProject(forceSaveAs: false) { saved in
                    guard saved else { return }
                    pendingImportURL = nil
                    performImport(url, preserveKaraoke: pendingImportPreservesKaraoke)
                }
            }
            Button("不保存并导入", role: .destructive) {
                guard let url = pendingImportURL else { return }
                pendingImportURL = nil
                performImport(url, preserveKaraoke: pendingImportPreservesKaraoke)
            }
            Button("取消", role: .cancel) {
                pendingImportURL = nil
                pendingImportPreservesKaraoke = false
            }
        } message: {
            Text("保存会写入当前 .asrproj；不保存会直接用新文件替换当前工作区内容。")
        }
        .confirmationDialog(
            "当前正文或时间已修改，开始转录会替换现有结果。",
            isPresented: $showingRetranscriptionConfirmation,
            titleVisibility: .visible
        ) {
            Button("保存并开始转录") {
                saveProject(forceSaveAs: false) { saved in
                    guard saved else { return }
                    startWithModelCheck(preserveCurrentResults: true)
                }
            }
            Button("不保存并开始转录", role: .destructive) {
                startWithModelCheck(preserveCurrentResults: false)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("保存会先写入 .asrproj；不保存会放弃当前工作区结果。")
        }
        .confirmationDialog("确认本次使用此模型？", isPresented: $showingModelConfirmation, titleVisibility: .visible) {
            Button("确认并开始") {
                viewModel.startTranscription(preserveCurrentResults: pendingPreserveResults, confirmedModelID: pendingConfirmedModelID)
                pendingConfirmedModelID = nil
            }
            Button("取消", role: .cancel) { pendingConfirmedModelID = nil }
        } message: {
            Text(viewModel.modelSelection.reason ?? "此模型需要明确确认后才能开始。")
        }
        .sheet(item: $revisionToPreview) { revision in
            revisionPreviewSheet(revision)
        }
        .task(id: playbackSelection) {
            guard let request = playbackSelection else { playback.reset(); return }
            playback.load(request.url, audioStreamIndex: request.streamIndex, audioTrackOrdinal: request.ordinal, expectedAudioTrackCount: request.count)
        }
        .onChange(of: playback.currentTimeSeconds) { _, seconds in
            viewModel.updateActiveSegment(at: seconds)
            keepPlaybackVisible(seconds)
        }
        .onChange(of: focusedTimeField) { oldValue, newValue in
            if oldValue != nil, oldValue != newValue {
                viewModel.commitSelectionInputs()
            }
        }
        .onChange(of: focusedTranscriptItemID) { oldValue, newValue in
            if oldValue != nil, oldValue != newValue {
                viewModel.commitPendingRevision()
            }
            if let editingWordID, newValue != editingWordID {
                self.editingWordID = nil
            }
            if newValue != nil, oldValue != newValue {
                viewModel.beginTranscriptTextEditing()
            }
        }
        .onReceive(runtime.commandEvents) { command in
            handleApplicationCommand(command)
        }
        .disabled(runtime.isPreparingToTerminate)
        .alert(
            "无法完成操作",
            isPresented: Binding(
                get: { viewModel.errorMessage != nil },
                set: { if !$0 { viewModel.errorMessage = nil } }
            )
        ) {
            Button("好", role: .cancel) { viewModel.errorMessage = nil }
        } message: {
            Text(viewModel.errorMessage ?? "未知错误")
        }
    }

    private func revisionPreviewSheet(_ revision: RevisionSummary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("版本预览").font(.headline)
                Spacer()
                Button("关闭") { revisionToPreview = nil }
                    .keyboardShortcut(.cancelAction)
            }
            ScrollView {
                RevisionHistoryView(
                    viewModel: viewModel,
                    openFile: {
                        revisionToPreview = nil
                        runtime.selectedSection = .fileTranscription
                    },
                    accent: accent,
                    initialRevisionID: revision.id
                )
            }
        }
        .padding(18)
        .frame(minWidth: 360, idealWidth: 760, minHeight: 500, idealHeight: 760)
    }

    private var regularMainNavigation: some View {
        NavigationSplitView(columnVisibility: $navigationSplitVisibility) {
            sidebar
                .navigationSplitViewColumnWidth(min: 176, ideal: 190, max: 220)
        } detail: {
            selectedMainWorkspace
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var compactMainNavigation: some View {
        selectedMainWorkspace
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button {
                        showingCompactNavigation.toggle()
                    } label: {
                        Image(systemName: "sidebar.left")
                    }
                    .popover(isPresented: $showingCompactNavigation, arrowEdge: .top) {
                        sidebar
                            .frame(width: 220, height: 480)
                    }
                    .help("展开左侧导航栏")
                }
            }
    }

    private var sidebar: some View {
        List(selection: Binding(
            get: { runtime.selectedSection },
            set: {
                runtime.selectedSection = $0
                showingCompactNavigation = false
            }
        )) {
            Label("文件转录", systemImage: "doc.text").tag(WorkspaceSection.fileTranscription)
            Label("实时转录", systemImage: "waveform.badge.mic").tag(WorkspaceSection.realtime)
            Label("歌词打轴", systemImage: "music.note.list").tag(WorkspaceSection.karaoke)
            Label("历史记录", systemImage: "clock.arrow.circlepath").tag(WorkspaceSection.history)
            Label("模型管理", systemImage: "shippingbox").tag(WorkspaceSection.models)
            Divider()
            Label("设置", systemImage: "gearshape").tag(WorkspaceSection.settings)
        }
        .listStyle(.sidebar)
        .navigationTitle("Multi-ASR")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                HStack {
                    Label("文件仅在本机处理", systemImage: "checkmark.shield")
                    Spacer()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color.clear)
            }
        }
    }

    @ViewBuilder
    private var selectedMainWorkspace: some View {
        if runtime.selectedSection == .fileTranscription {
            workspace
        } else if runtime.selectedSection == .realtime {
            HSplitView {
                selectedWorkspace
                    .frame(
                        minWidth: 560,
                        maxWidth: .infinity,
                        maxHeight: .infinity,
                        alignment: .topLeading
                    )
                selectedInspector
                    .frame(
                        minWidth: 270,
                        idealWidth: 300,
                        maxWidth: 340,
                        maxHeight: .infinity,
                        alignment: .topLeading
                    )
            }
            .background(SplitViewAutosaveConfigurator(name: "MultiASR.Realtime.Inspector"))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            selectedWorkspace
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    @ViewBuilder
    private var selectedWorkspace: some View {
        switch runtime.selectedSection {
        case .fileTranscription:
            workspace
        case .realtime:
            RealtimeWorkspaceView(realtime: realtime, accent: accent)
        case .karaoke:
            KaraokeWorkspaceView(
                karaoke: karaoke,
                fileViewModel: viewModel,
                playback: playback,
                accent: accent,
                onRequestVideoImport: { requestImport($0, preserveKaraoke: true) },
                onOpenFileTranscription: {
                    runtime.selectedSection = .fileTranscription
                    showingCompactNavigation = false
                }
            )
            .task(id: viewModel.documentID) {
                await karaoke.synchronizeWithCurrentMedia()
            }
        case .history:
            HistoryWorkspaceView(
                fileViewModel: viewModel,
                realtime: realtime,
                preferences: preferences,
                openRealtime: { runtime.selectedSection = .realtime },
                openFile: { runtime.selectedSection = .fileTranscription },
                accent: accent
            )
        case .models:
            ModelManagementView(viewModel: viewModel, memoryPressure: memoryPressure, accent: accent)
        case .settings:
            SettingsWorkspaceView(
                shortcuts: runtime.shortcuts,
                applicationShortcuts: applicationShortcuts,
                preferences: preferences
            )
        }
    }

    private var selectedInspector: some View {
        RealtimeInspectorView(
            realtime: realtime,
            fileViewModel: viewModel,
            memoryPressure: memoryPressure,
            preferences: preferences
        )
    }

    private var workspace: some View {
        GeometryReader { geometry in
            let availableHeight = max(geometry.size.height - 12, 1)
            let minimumTimelineHeight: CGFloat = geometry.size.width < 760 ? 252 : 210
            let minimumResultsHeight: CGFloat = 220
            let preferredTimelineHeight = availableHeight * preferences.fileTimelineFraction
            let timelineHeight = min(
                max(preferredTimelineHeight, minimumTimelineHeight),
                max(minimumTimelineHeight, availableHeight - minimumResultsHeight)
            )
            VStack(spacing: 0) {
                timelineWorkspaceCard
                    .frame(height: timelineHeight)
                WorkspaceSplitHandle { delta in
                    preferences.fileTimelineFraction = Double(
                        min(
                            max(timelineHeight + delta, minimumTimelineHeight),
                            max(minimumTimelineHeight, availableHeight - minimumResultsHeight)
                        ) / availableHeight
                    )
                }
                resultsAndInspector(width: geometry.size.width)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .onAppear { fileWorkspaceWidth = geometry.size.width }
            .onChange(of: geometry.size.width) { _, width in
                fileWorkspaceWidth = width
            }
        }
        .padding(18)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 24)
                    .fill(accent.opacity(0.14))
                    .stroke(accent, style: StrokeStyle(lineWidth: 3, dash: [9, 7]))
                    .overlay {
                        Label("松开以导入音频或视频", systemImage: "square.and.arrow.down")
                            .font(.title3.bold())
                            .padding(16)
                            .background(.regularMaterial, in: .capsule)
                    }
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            requestImport(url)
            return true
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
    }

    @ViewBuilder
    private func resultsAndInspector(width: CGFloat) -> some View {
        if width >= 900, preferences.fileInspectorVisible {
            HSplitView {
                glassCard { transcriptResults }
                    .frame(minWidth: 360, maxWidth: .infinity)
                inspector
                    .frame(minWidth: 270, idealWidth: 300, maxWidth: 360)
            }
            .background(SplitViewAutosaveConfigurator(name: "MultiASR.File.ResultsInspector"))
        } else {
            glassCard { transcriptResults }
        }
    }

    private var timelineWorkspaceCard: some View {
        glassCard {
            VStack(spacing: 8) {
                timelineHeader
                VStack(spacing: 8) {
                    waveform
                    WaveformOverviewView(
                        samples: viewModel.overviewWaveformSamples,
                        duration: playbackDuration,
                        visibleStart: waveformVisibleStart,
                        visibleEnd: waveformVisibleEnd,
                        selectionStart: viewModel.parsedSelectionStart,
                        selectionEnd: viewModel.parsedSelectionEnd,

                        playhead: playback.currentTimeSeconds,
                        accent: accent,
                        onVisibleRangeChange: setVisibleWaveformRange
                    )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    TimelineInputMonitor(
                        onZoom: handleTimelineScrollZoom,
                        onPan: handleTimelinePan,
                        onMagnify: handleTimelineMagnify
                    )
                )
                playerControls
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var timelineHeader: some View {
        if fileWorkspaceWidth >= 520 {
            HStack(spacing: 8) {
                fileTitleAndImport
                Spacer(minLength: 8)
                selectionTimeFields
            }
        } else {
            VStack(spacing: 6) {
                fileTitleAndImport
                    .frame(maxWidth: .infinity, alignment: .leading)
                selectionTimeFields
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private var fileTitleAndImport: some View {
        HStack(spacing: 8) {
            Text(viewModel.importedURL?.lastPathComponent ?? "尚未导入文件")
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
            Button("导入", systemImage: "plus") { showingFileImporter = true }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
        }
    }

    private var inspectorToggleButton: some View {
        Button {
            if fileWorkspaceWidth < 900 {
                showingCompactInspector.toggle()
            } else {
                preferences.fileInspectorVisible.toggle()
            }
        } label: {
            Image(systemName: "sidebar.right")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
        .popover(isPresented: $showingCompactInspector, arrowEdge: .trailing) {
            inspector
                .frame(width: min(320, max(280, fileWorkspaceWidth - 24)), height: 520)
        }
        .help(
            fileWorkspaceWidth < 900
                ? "临时展开右侧边栏"
                : (preferences.fileInspectorVisible ? "收起右侧边栏" : "展开右侧边栏")
        )
    }

    private var selectionTimeFields: some View {
        HStack(spacing: 6) {
            TextField(
                "开始",
                text: Binding(
                    get: { viewModel.selectionStart },
                    set: { viewModel.updateSelectionStartInput($0) }
                )
            )
            .focused($focusedTimeField, equals: .start)
            .font(.system(size: 12, design: .monospaced))
            .onSubmit {
                viewModel.commitSelectionInputs()
                focusedTimeField = nil
            }
            .frame(width: fileWorkspaceWidth < 500 ? 88 : 112)
            Image(systemName: "arrow.right")
            TextField(
                "结束",
                text: Binding(
                    get: { viewModel.selectionEnd },
                    set: { viewModel.updateSelectionEndInput($0) }
                )
            )
            .focused($focusedTimeField, equals: .end)
            .font(.system(size: 12, design: .monospaced))
            .onSubmit {
                viewModel.commitSelectionInputs()
                focusedTimeField = nil
            }
            .frame(width: fileWorkspaceWidth < 500 ? 88 : 112)
        }
    }

    private var transcriptResults: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                GeometryReader { geometry in
                    transcriptResultsHeader(width: geometry.size.width, proxy: proxy)
                }
                .frame(height: 48)
                Divider()
                switch resultMode {
                case .paragraph:
                    paragraphResults(proxy: proxy)
                case .sentence:
                    sentenceResults
                case .word:
                    wordResults
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: playback.currentTimeSeconds) { _, _ in
                guard isAutoFollowEnabled else { return }
                scrollToCurrentResult(proxy: proxy)
            }
        }
    }

    private func transcriptResultsHeader(
        width: CGFloat,
        proxy: ScrollViewProxy
    ) -> some View {
        HStack(spacing: width < 420 ? 6 : 8) {
            if width >= 760 {
                Text(
                    resultMode == .word
                        ? "真实字词时间 · 只读显示"
                        : "可编辑转录 · 点击时间跳转播放"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            }
            if width >= 760 {
                Spacer(minLength: 8)
            }
            if !isAutoFollowEnabled {
                Button {
                    isAutoFollowEnabled = true
                    lastAutoFollowTargetID = nil
                    scrollToCurrentResult(proxy: proxy)
                } label: {
                    if width >= 560 {
                        Label("继续跟随", systemImage: "location.fill")
                    } else {
                        Image(systemName: "location.fill")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(preferences.controlTint)
                .help("继续跟随播放位置")
            }
            Button {
                isTimeEditing.toggle()
            } label: {
                if width >= 560 {
                    Label(
                        isTimeEditing ? "完成时间修改" : "时间修改",
                        systemImage: "clock.arrow.2.circlepath"
                    )
                } else {
                    Image(systemName: "clock.arrow.2.circlepath")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(preferences.controlTint)
            .help(isTimeEditing ? "完成时间修改" : "时间修改")
            HStack(spacing: 6) {
                if width >= 700 {
                    Text("结果模式")
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(width: 62, alignment: .trailing)
                }
                Picker("", selection: $resultMode) {
                    ForEach(TranscriptResultMode.allCases) { mode in
                        Text(mode.label)
                            .tag(mode)
                            .disabled(mode == .word && viewModel.words.isEmpty)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: width >= 560 ? 190 : (width >= 420 ? 148 : 96))
            }
            Group {
                if width >= 700 {
                    Toggle("显示时间戳", isOn: $showTimestamps)
                } else if width >= 520 {
                    Toggle("时间戳", isOn: $showTimestamps)
                } else {
                    Toggle("", isOn: $showTimestamps)
                        .labelsHidden()
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .fixedSize()
            inspectorToggleButton
        }
        .padding(.horizontal, width < 420 ? 10 : 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func paragraphResults(proxy: ScrollViewProxy) -> some View {
        if viewModel.segments.isEmpty {
            ContentUnavailableView(
                viewModel.isWorking ? "正在生成转录" : "尚无转录结果",
                systemImage: viewModel.isWorking ? "waveform" : "text.page",
                description: Text(viewModel.importedURL == nil ? "先导入一个本地音频或视频文件。" : "确认范围和模型后开始转录。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(viewModel.segments) { segment in
                        transcriptRow(segment: segment)
                            .id(segment.id)
                    }
                }
                .padding(8)
            }
            .background(ScrollWheelMonitor {
                    isAutoFollowEnabled = false
                    lastAutoFollowTargetID = nil
                })
            .simultaneousGesture(
                DragGesture(minimumDistance: 3).onChanged { _ in
                    isAutoFollowEnabled = false
                    lastAutoFollowTargetID = nil
                }
            )
        }
    }

    private var sentenceResults: some View {
        Group {
            if timedSentences.isEmpty {
                ContentUnavailableView(
                    "尚无句子",
                    systemImage: "text.line.first.and.arrowtriangle.forward",
                    description: Text("完成转录后，可按正文标点编辑句子。")
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(timedSentences) { sentence in
                            sentenceRow(sentence)
                        }
                    }
                    .padding(8)
                }
                .background(ScrollWheelMonitor {
                    isAutoFollowEnabled = false
                    lastAutoFollowTargetID = nil
                })
            }
        }
    }

    private func sentenceRow(_ sentence: SentenceProjection) -> some View {
        let storedBoundary = viewModel.sentenceBoundaries[sentence.id]
        let start = storedBoundary?.startSeconds ?? sentence.startSeconds
        let end = storedBoundary?.endSeconds ?? sentence.endSeconds
        let isCurrent = start.flatMap { lower in end.map { isActive(lower, $0) } } ?? false
        let language = viewModel.segments.first(where: { $0.id == sentence.segmentID })?.language ?? "自动"
        return HStack(alignment: .top, spacing: 10) {
            if showTimestamps {
                if isTimeEditing {
                    BoundaryTimestampEditor(
                        startSeconds: start,
                        endSeconds: end,
                        placeholder: "尚无句子时间"
                    ) { nextStart, nextEnd in
                        viewModel.updateSentenceTiming(
                            sentenceID: sentence.id,
                            paragraphID: sentence.segmentID,
                            text: sentence.text,
                            language: language,
                            startSeconds: nextStart,
                            endSeconds: nextEnd
                        )
                    }
                } else if let start, let end {
                    Button {
                        selectedItemID = sentence.id
                        activateTranscriptPosition(start, mode: .sentence)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(AppViewModel.formatTimestamp(start, precision: displayPrecision))
                                .foregroundStyle(accent).bold()
                            Text(AppViewModel.formatTimestamp(end, precision: displayPrecision))
                                .foregroundStyle(.secondary)
                        }
                        .frame(width: 118, alignment: .leading)
                        .font(.system(size: 10, design: .monospaced))
                    }
                    .buttonStyle(TranscriptTimestampButtonStyle(accent: accent))
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("尚无句子时间").foregroundStyle(.orange)
                        Text("等待重新对齐").foregroundStyle(.secondary)
                    }
                    .font(.caption2)
                    .frame(width: 118, alignment: .leading)
                }
            }
            TextField(
                "句子文字",
                text: Binding(
                    get: { sentence.text },
                    set: {
                        viewModel.updateSentenceText(
                            segmentID: sentence.segmentID,
                            textRange: sentence.textRange,
                            text: $0
                        )
                    }
                ),
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .focused($focusedTranscriptItemID, equals: sentence.id)
            .lineLimit(1...5)
            .onSubmit { viewModel.commitPendingRevision() }
        }
        .id(sentence.id)
        .padding(10)
        .background(
            isCurrent ? accent.opacity(0.14) : Color.clear,
            in: .rect(cornerRadius: 12)
        )
        .contextMenu {
            sentenceContextMenu(sentence: sentence, startSeconds: start)
        }
    }

    private var wordResults: some View {
        Group {
            if viewModel.words.isEmpty {
                ContentUnavailableView(
                    "尚无字词时间",
                    systemImage: "textformat.abc",
                    description: Text("完成字词时间生成后，字词会按句子分组显示。")
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(timedSentences) { sentence in
                            VStack(alignment: .leading, spacing: 8) {
                                if showTimestamps,
                                   let start = sentence.startSeconds,
                                   let end = sentence.endSeconds {
                                    Button {
                                        activateTranscriptPosition(start, mode: .sentence)
                                    } label: {
                                        Text("\(AppViewModel.formatTimestamp(start, precision: displayPrecision)) → \(AppViewModel.formatTimestamp(end, precision: displayPrecision))")
                                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                                            .foregroundStyle(accent)
                                    }
                                    .buttonStyle(.plain)
                                }
                                LazyVGrid(
                                    columns: [
                                        GridItem(
                                            .adaptive(minimum: isTimeEditing ? 168 : 104),
                                            alignment: .leading
                                        )
                                    ],
                                    alignment: .leading,
                                    spacing: 6
                                ) {
                                    ForEach(sentence.words) { word in
                                        ZStack {
                                            Button {
                                                selectedItemID = word.id
                                                activateTranscriptPosition(word.startSeconds, mode: .word)
                                            } label: {
                                                Color.clear.contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel("跳转到字词 \(word.text)")

                                            VStack(alignment: .leading, spacing: 4) {
                                                if editingWordID == word.id {
                                                    TextField(
                                                        "字词",
                                                        text: Binding(
                                                            get: { word.text },
                                                            set: {
                                                                viewModel.updateWordText(
                                                                    id: word.id,
                                                                    segmentID: sentence.segmentID,
                                                                    sentenceRange: sentence.textRange,
                                                                    sentenceWords: sentence.words,
                                                                    text: $0
                                                                )
                                                            }
                                                        )
                                                    )
                                                    .textFieldStyle(.plain)
                                                    .focused($focusedTranscriptItemID, equals: word.id)
                                                    .onSubmit {
                                                        viewModel.commitPendingRevision()
                                                        editingWordID = nil
                                                        focusedTranscriptItemID = nil
                                                    }
                                                } else {
                                                    Text(word.text.isEmpty ? "空字词" : word.text)
                                                        .foregroundStyle(word.text.isEmpty ? .tertiary : .primary)
                                                        .contentShape(Rectangle())
                                                        .onTapGesture {
                                                            viewModel.commitPendingRevision()
                                                            editingWordID = word.id
                                                            DispatchQueue.main.async {
                                                                focusedTranscriptItemID = word.id
                                                            }
                                                        }
                                                        .help("点击编辑字词正文")
                                                }

                                                if showTimestamps {
                                                    if isTimeEditing {
                                                        BoundaryTimestampEditor(
                                                            startSeconds: word.startSeconds,
                                                            endSeconds: word.endSeconds,
                                                            placeholder: "尚无字词时间"
                                                        ) { start, end in
                                                            viewModel.updateWordTiming(
                                                                id: word.id,
                                                                startSeconds: start,
                                                                endSeconds: end
                                                            )
                                                        }
                                                    } else {
                                                        Button {
                                                            selectedItemID = word.id
                                                            activateTranscriptPosition(word.startSeconds, mode: .word)
                                                        } label: {
                                                            Text(
                                                                word.timingState == .stale || word.timingState == .unresolved
                                                                    ? "需重新对齐"
                                                                    : AppViewModel.formatTimestamp(
                                                                        word.startSeconds,
                                                                        precision: displayPrecision
                                                                    )
                                                            )
                                                            .font(.system(size: 10, design: .monospaced))
                                                            .foregroundStyle(
                                                                word.timingState == .stale || word.timingState == .unresolved
                                                                    ? Color.orange : Color.secondary
                                                            )
                                                        }
                                                        .buttonStyle(TranscriptTimestampButtonStyle(accent: accent))
                                                        .accessibilityLabel("跳转到字词时间")
                                                    }
                                                }
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 5)
                                        }
                                        .id(word.id)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(
                                            isActive(word.startSeconds, word.endSeconds)
                                                ? accent.opacity(0.24) : accent.opacity(0.08),
                                            in: .rect(cornerRadius: 8)
                                        )
                                        .contextMenu {
                                            wordContextMenu(sentence: sentence, word: word)
                                        }
                                    }
                                }
                            }
                            .padding(10)
                            .background(
                                Color(nsColor: .textBackgroundColor).opacity(0.28),
                                in: .rect(cornerRadius: 12)
                            )
                        }
                    }
                    .padding(8)
                }
                .background(ScrollWheelMonitor {
                    isAutoFollowEnabled = false
                    lastAutoFollowTargetID = nil
                })
            }
        }
    }

    private var waveform: some View {
        GeometryReader { geometry in
            let visibleStart = waveformVisibleStart
            let visibleEnd = waveformVisibleEnd
            let visibleDuration = max(visibleEnd - visibleStart, 0.001)
            let selectionStartX = geometry.size.width * CGFloat((viewModel.parsedSelectionStart - visibleStart) / visibleDuration)
            let selectionEndX = geometry.size.width * CGFloat((viewModel.parsedSelectionEnd - visibleStart) / visibleDuration)
            let playheadX = geometry.size.width * CGFloat((playback.currentTimeSeconds - visibleStart) / visibleDuration)
            ZStack {
                Canvas { context, size in
                    let mid = size.height / 2
                    let samples = visibleWaveformSamples
                    if samples.isEmpty {
                        var center = Path()
                        center.move(to: CGPoint(x: 0, y: mid))
                        center.addLine(to: CGPoint(x: size.width, y: mid))
                        context.stroke(center, with: .color(.secondary.opacity(0.45)), lineWidth: 1)
                    } else {
                        var shape = Path()
                        for (index, sample) in samples.enumerated() {
                            let x = size.width * CGFloat(index) / CGFloat(max(samples.count - 1, 1))
                            let amplitude = max(1, CGFloat(sample) * (mid - 5))
                            let point = CGPoint(x: x, y: mid - amplitude)
                            index == 0 ? shape.move(to: point) : shape.addLine(to: point)
                        }
                        for (index, sample) in samples.enumerated().reversed() {
                            let x = size.width * CGFloat(index) / CGFloat(max(samples.count - 1, 1))
                            let amplitude = max(1, CGFloat(sample) * (mid - 5))
                            shape.addLine(to: CGPoint(x: x, y: mid + amplitude))
                        }
                        shape.closeSubpath()
                        context.fill(shape, with: .color(accent.opacity(0.46)))
                        context.stroke(shape, with: .color(accent.opacity(0.92)), lineWidth: 1)
                    }
                    for fraction in [0.10, 0.85] {
                        var safetyLine = Path()
                        let x = size.width * fraction
                        safetyLine.move(to: CGPoint(x: x, y: 0))
                        safetyLine.addLine(to: CGPoint(x: x, y: size.height))
                        context.stroke(
                            safetyLine,
                            with: .color(.white.opacity(0.22)),
                            style: StrokeStyle(lineWidth: 1, dash: [4, 4])
                        )
                    }
                    let clippedStart = min(max(selectionStartX, 0), size.width)
                    let clippedEnd = min(max(selectionEndX, 0), size.width)
                    context.fill(
                        Path(CGRect(x: 0, y: 0, width: clippedStart, height: size.height)),
                        with: .color(.black.opacity(0.24))
                    )
                    context.fill(
                        Path(CGRect(x: clippedEnd, y: 0, width: max(0, size.width - clippedEnd), height: size.height)),
                        with: .color(.black.opacity(0.24))
                    )
                    if playheadX >= 0, playheadX <= size.width {
                        var playhead = Path()
                        playhead.move(to: CGPoint(x: playheadX, y: 0))
                        playhead.addLine(to: CGPoint(x: playheadX, y: size.height))
                        context.stroke(playhead, with: .color(.white), lineWidth: 2)
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let fraction = Double(min(max(value.location.x / max(geometry.size.width, 1), 0), 1))
                            playback.seekInteractively(to: visibleStart + fraction * visibleDuration)
                        }
                        .onEnded { value in
                            let fraction = Double(min(max(value.location.x / max(geometry.size.width, 1), 0), 1))
                            playback.finishInteractiveSeek(at: visibleStart + fraction * visibleDuration)
                        }
                )
                if selectionStartX >= 0, selectionStartX <= geometry.size.width {
                    selectionHandle(at: selectionStartX, in: geometry.size, kind: .start)
                }
                if selectionEndX >= 0, selectionEndX <= geometry.size.width {
                    selectionHandle(at: selectionEndX, in: geometry.size, kind: .end)
                }
                if viewModel.waveformSamples.isEmpty {
                    Text(viewModel.waveformState)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .onAppear {
                waveformPixelWidth = max(geometry.size.width, 160)
            }
            .onChange(of: geometry.size.width) { _, width in
                waveformPixelWidth = max(width, 160)
                requestVisibleWaveform()
            }
        }
        .frame(minHeight: 78, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.45), in: .rect(cornerRadius: 12))
        .accessibilityLabel("播放与转录范围波形")
        .accessibilityHint("点击或拖动定位播放；拖动青色边界调整转录范围")
    }

    private func selectionHandle(
        at x: CGFloat,
        in size: CGSize,
        kind: SelectionTimeField
    ) -> some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(accent)
            .frame(width: 9, height: 30)
            .position(x: x, y: size.height / 2)
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { value in
                    let fraction = Double(min(max(value.location.x / max(size.width, 1), 0), 1))
                    let seconds = waveformVisibleStart + fraction * max(waveformVisibleEnd - waveformVisibleStart, 0.001)
                    if kind == .start {
                        viewModel.setSelectionStart(seconds: seconds)
                    } else {
                        viewModel.setSelectionEnd(seconds: seconds)
                    }
                }
            )
            .help(kind == .start ? "拖动转录开始位置" : "拖动转录结束位置")
    }

    private func transcriptRow(segment: TranscriptSegment) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if showTimestamps {
                if isTimeEditing {
                    BoundaryTimestampEditor(
                        startSeconds: segment.timingState == .unresolved ? nil : segment.startSeconds,
                        endSeconds: segment.timingState == .unresolved ? nil : segment.endSeconds,
                        placeholder: "尚无段落时间"
                    ) { start, end in
                        viewModel.updateParagraphTiming(id: segment.id, startSeconds: start, endSeconds: end)
                    }
                } else if segment.timingState == .unresolved {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("尚无段落时间").foregroundStyle(.orange)
                        Text("等待手动设置").foregroundStyle(.secondary)
                    }
                    .font(.caption2)
                    .frame(width: 118, alignment: .leading)
                } else {
                    Button {
                        selectedItemID = segment.id
                        activateTranscriptPosition(segment.startSeconds, mode: .paragraph)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(AppViewModel.formatTimestamp(segment.startSeconds, precision: displayPrecision)).foregroundStyle(accent).bold()
                            Text(AppViewModel.formatTimestamp(segment.endSeconds, precision: displayPrecision)).foregroundStyle(.secondary)
                        }
                        .frame(width: 118, alignment: .leading)
                        .font(.system(size: 10, design: .monospaced))
                    }
                    .buttonStyle(.plain)
                    .help("从该段开始播放")
                }
            }
            TextField(
                "转录文字",
                text: Binding(
                    get: { segment.text },
                    set: { viewModel.updateSegmentText(id: segment.id, text: $0) }
                ),
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .focused($focusedTranscriptItemID, equals: segment.id)
            .lineLimit(2...6)
            .onSubmit { viewModel.commitPendingRevision() }
            Text(segment.language)
                .font(.caption2.bold()).foregroundStyle(accent)
        }
        .padding(10)
        .background(
            segment.isActive ? accent.opacity(0.14) : .clear,
            in: .rect(cornerRadius: 12)
        )
        .overlay(alignment: .leading) {
            if segment.isActive {
                RoundedRectangle(cornerRadius: 2).fill(accent).frame(width: 3).padding(.vertical, 5)
            }
        }
        .contextMenu {
            rowContextMenu(segmentID: segment.id, startSeconds: segment.startSeconds)
        }
    }

    private var timelineControlRail: some View {
        VStack(spacing: 8) {
            timelineRailButton("缩小", systemImage: "minus.magnifyingglass") {
                changeWaveformZoom(dividingBy: 1.5)
            }
            timelineRailButton("放大", systemImage: "plus.magnifyingglass") {
                changeWaveformZoom(multiplyingBy: 1.5)
            }
            timelineRailButton(
                "放大到选区",
                systemImage: "arrow.up.left.and.arrow.down.right"
            ) {
                zoomToSelection()
            }
            Spacer(minLength: 0)
        }
        .frame(width: 44)
        .frame(maxHeight: .infinity, alignment: .top)
        .disabled(viewModel.importedURL == nil)
    }

    private func timelineRailButton(
        _ title: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(title, systemImage: systemImage, action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            .frame(width: 44, height: 44)
            .help(title)
    }

    private var playerControls: some View {
        let iconOnly = fileWorkspaceWidth < 820
        return HStack(spacing: fileWorkspaceWidth < 420 ? 3 : 8) {
            adaptiveControlButton("段首", systemImage: "backward.end", iconOnly: iconOnly) {
                navigateToSegmentBoundary(
                    viewModel.activeSegment?.startSeconds ?? viewModel.parsedSelectionStart
                )
            }
            adaptiveControlButton("后退 5 秒", systemImage: "gobackward.5", iconOnly: iconOnly) {
                playback.skip(seconds: -5)
            }
            adaptiveControlButton(
                playback.isPlaying ? "暂停" : "播放",
                systemImage: playback.isPlaying ? "pause.fill" : "play.fill",
                iconOnly: iconOnly
            ) {
                playback.togglePlayback()
            }
            .buttonStyle(.borderedProminent)
            .tint(preferences.controlTint)
            adaptiveControlButton("前进 5 秒", systemImage: "goforward.5", iconOnly: iconOnly) {
                playback.skip(seconds: 5)
            }
            adaptiveControlButton("段尾", systemImage: "forward.end", iconOnly: iconOnly) {
                let start = viewModel.activeSegment?.startSeconds ?? viewModel.parsedSelectionStart
                let end = viewModel.activeSegment?.endSeconds ?? viewModel.parsedSelectionEnd
                navigateToSegmentBoundary(max(start, end - 2))
            }
            if fileWorkspaceWidth >= 600 {
                Picker(
                    "倍速",
                    selection: Binding(
                        get: { playback.playbackRate },
                        set: { playback.setPlaybackRate($0) }
                    )
                ) {
                    ForEach(playbackRates, id: \.self) { rate in
                        Text("\(rate, specifier: "%.2f")×").tag(rate)
                    }
                }
                .labelsHidden()
                .frame(width: 84)
            }
            Spacer(minLength: 0)
            if fileWorkspaceWidth >= 520 {
                ControlGroup {
                    Button {
                        changeWaveformZoom(dividingBy: 1.5)
                    } label: {
                        Image(systemName: "minus.magnifyingglass")
                    }
                    Text("\(waveformZoom, specifier: "%.2f")×")
                        .font(.system(size: 11, design: .monospaced))
                        .frame(minWidth: 48)
                    Button {
                        changeWaveformZoom(multiplyingBy: 1.5)
                    } label: {
                        Image(systemName: "plus.magnifyingglass")
                    }
                    Button {
                        zoomToSelection()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    .help("放大到选区")
                }
            }
            VStack(alignment: .trailing, spacing: 1) {
                Text(AppViewModel.formatTimestamp(playback.currentTimeSeconds, precision: displayPrecision))
                Text(AppViewModel.formatTimestamp(playbackDuration, precision: displayPrecision))
                    .foregroundStyle(.tertiary)
            }
            .font(.system(size: fileWorkspaceWidth < 420 ? 8 : 9, design: .monospaced))
            .foregroundStyle(.secondary)
            .frame(
                width: fileWorkspaceWidth < 420 ? 64 : 88,
                height: 28,
                alignment: .trailing
            )
        }
        .disabled(!playback.canPlay)
    }

    private var inspector: some View {
        ScrollView {
            VStack(spacing: 10) {
                inspectorCard("转录任务", value: viewModel.taskState) {
                    if viewModel.isWorking && viewModel.progress == 0 {
                        ProgressView().tint(preferences.controlTint)
                    } else {
                        ProgressView(value: viewModel.progress).tint(preferences.controlTint)
                    }
                    Text(
                        viewModel.isWorking && viewModel.progress == 0
                            ? "正在启动后端或加载模型；首次运行可能需要稍候"
                            : "播放与转录分别控制"
                    )
                    .font(.caption).foregroundStyle(.secondary)
                    if viewModel.isWorking {
                        Button("取消转录", systemImage: "stop.circle") {
                            viewModel.cancelTranscription()
                        }
                    } else {
                        Button("开始转录", systemImage: "text.badge.plus") {
                            requestStartTranscription()
                        }
                        .disabled(!viewModel.canTranscribe)
                    }
                }
                inspectorCard(
                    "识别模型",
                    value: viewModel.selectedModel?.isAvailable == true ? "本地可用" : "不可用"
                ) {
                    ModelSelectionControls(mode: $preferences.fileModelSelectionMode, manualModelID: $viewModel.selectedModelID, models: viewModel.models, usage: .file, pressure: memoryPressure.level, disabled: viewModel.isWorking || viewModel.isAligning || viewModel.isExporting)
                    Label(
                        "内存压力：\(memoryPressure.label)",
                        systemImage: memoryPressure.isElevated ? "memorychip.fill" : "memorychip"
                    )
                    .font(.caption2)
                    .foregroundStyle(memoryPressure.isElevated ? Color.orange : Color.secondary)
                }
                inspectorCard("播放与音轨", value: playback.playbackStatus) {
                    if viewModel.audioTracks.count > 1 {
                        Picker("音轨", selection: Binding(get: { viewModel.selectedAudioStreamIndex }, set: { _ = viewModel.selectAudioStream($0) })) {
                            Text("请选择音轨").tag(Int?.none)
                            ForEach(viewModel.audioTracks) { track in
                                Text(track.label).tag(Optional(track.index))
                            }
                        }
                        .disabled(!viewModel.canChangeAudioStream)
                    } else if let track = viewModel.selectedAudioTrack {
                        Text(track.label).font(.caption)
                    }
                    Text(viewModel.audioStreamStatus).font(.caption).foregroundStyle(.secondary)
                    if viewModel.audioTrackSelectionRequired { Text("此媒体包含多条音轨，选择后才能播放和转录。").font(.caption).foregroundStyle(.orange) }
                    if let notice = playback.fallbackNotice { Text(notice).font(.caption).foregroundStyle(.orange) }
                    if let message = playback.errorMessage {
                        Text(message).font(.caption).foregroundStyle(.orange)
                        if let request = playbackSelection {
                            Button("重试播放") { playback.load(request.url, audioStreamIndex: request.streamIndex, audioTrackOrdinal: request.ordinal, expectedAudioTrackCount: request.count) }
                        }
                    }
                }
                inspectorCard("时间戳", value: viewModel.alignmentState) {
                    Toggle("结果中显示", isOn: $showTimestamps)
                    Picker("显示精度", selection: $displayPrecision) {
                        ForEach(TimeDisplayPrecision.allCases) { precision in
                            Text(precision.label).tag(precision)
                        }
                    }
                    if viewModel.isAligning {
                        HStack {
                            ProgressView().controlSize(.small).tint(preferences.controlTint)
                            Text("正在生成真实字词时间")
                        }
                        .font(.caption2).foregroundStyle(.secondary)
                    } else {
                        Button("生成字词时间", systemImage: "textformat.abc") {
                            viewModel.startAlignment()
                        }
                        .disabled(!viewModel.canAlign)
                    }
                    Text("显示位数不代表真实对齐准确度；正文变化后需重新对齐。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                inspectorCard("导出", value: viewModel.exportState) {
                    Button("选择名称与格式并导出", systemImage: "square.and.arrow.up") {
                        presentExportSavePanel()
                    }
                    .disabled(viewModel.segments.isEmpty || viewModel.isExporting)
                }
                inspectorCard("版本历史", value: viewModel.saveState) {
                    if viewModel.revisions.isEmpty {
                        Text("编辑停止 2 秒后会形成第一个版本。")
                            .font(.caption2).foregroundStyle(.secondary)
                    } else {
                        ForEach(viewModel.revisions.prefix(5)) { revision in
                            Button {
                                revisionToPreview = revision
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(revision.reason).font(.caption.bold())
                                        Text(revision.createdAt.formatted(date: .omitted, time: .standard))
                                            .font(.caption2).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("\(revision.segmentCount) 段")
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .help("预览此版本，再决定是否恢复")
                        }
                    }
                }
            }
            .padding(14)
        }
    }

    private var timedSentences: [SentenceProjection] {
        SentenceProjectionBuilder.build(
            segments: viewModel.segments,
            words: viewModel.words.sorted(by: { $0.startSeconds < $1.startSeconds })
        )
    }

    private var waveformVisibleStart: Double {
        let duration = max(playbackDuration, 0)
        guard duration > 0, waveformZoom > 1 else { return 0 }
        let half = duration / waveformZoom / 2
        return min(max(waveformCenterSeconds - half, 0), max(0, duration - half * 2))
    }

    private var waveformVisibleEnd: Double {
        let duration = max(playbackDuration, 0)
        guard duration > 0 else { return 0 }
        return min(duration, waveformVisibleStart + duration / waveformZoom)
    }

    private var visibleWaveformSamples: [Double] {
        let samples = viewModel.waveformSamples
        let sourceStart = viewModel.waveformRangeStart
        let sourceEnd = viewModel.waveformRangeEnd
        let sourceDuration = sourceEnd - sourceStart
        guard !samples.isEmpty,
              sourceDuration > 0,
              sourceStart <= waveformVisibleStart + 0.000_5,
              sourceEnd >= waveformVisibleEnd - 0.000_5 else { return [] }
        let lowerFraction = (waveformVisibleStart - sourceStart) / sourceDuration
        let upperFraction = (waveformVisibleEnd - sourceStart) / sourceDuration
        let lower = Int(lowerFraction * Double(samples.count - 1))
        let upper = Int(upperFraction * Double(samples.count - 1))
        let safeLower = min(max(lower, 0), samples.count - 1)
        let safeUpper = min(max(upper, safeLower), samples.count - 1)
        let peakScale = viewModel.overviewWaveformPeakAmplitude > 0
            ? viewModel.waveformPeakAmplitude / viewModel.overviewWaveformPeakAmplitude
            : 1
        return samples[safeLower...safeUpper].map { min(1, max(0, $0 * peakScale)) }
    }

    private func activateTranscriptPosition(_ start: Double, mode: TranscriptResultMode) {
        let offset = switch mode {
        case .paragraph: preferences.paragraphClickOffsetSeconds
        case .sentence: preferences.sentenceClickOffsetSeconds
        case .word: preferences.wordClickOffsetSeconds
        }
        let target = min(max(start + offset, 0), max(playbackDuration, 0))
        if preferences.clickStartsPlayback {
            playback.play(from: target)
        } else {
            seekAndReveal(target)
        }
    }

    private func isActive(_ start: Double, _ end: Double) -> Bool {
        playback.currentTimeSeconds >= start && playback.currentTimeSeconds < end
    }

    private func configureApplicationShortcuts() {
        applicationShortcuts.isEnabled = { [weak runtime] in
            runtime?.selectedSection == .fileTranscription
        }
        applicationShortcuts.onAction = { action in
            performApplicationShortcut(action)
        }
    }

    private func performApplicationShortcut(_ action: ApplicationShortcutAction) {
        switch action {
        case .togglePlayback: playback.togglePlayback()
        case .backward20: playback.skip(seconds: -20)
        case .backward10: playback.skip(seconds: -10)
        case .backward5: playback.skip(seconds: -5)
        case .backward2: playback.skip(seconds: -2)
        case .forward20: playback.skip(seconds: 20)
        case .forward10: playback.skip(seconds: 10)
        case .forward5: playback.skip(seconds: 5)
        case .forward2: playback.skip(seconds: 2)
        case .previousParagraph: jump(to: viewModel.segments.map(\.startSeconds), forward: false)
        case .nextParagraph: jump(to: viewModel.segments.map(\.startSeconds), forward: true)
        case .previousSentence: jump(to: timedSentences.compactMap(\.startSeconds), forward: false)
        case .nextSentence: jump(to: timedSentences.compactMap(\.startSeconds), forward: true)
        case .speedDownSmall: playback.setPlaybackRate(playback.playbackRate - 0.05)
        case .speedUpSmall: playback.setPlaybackRate(playback.playbackRate + 0.05)
        case .speedDownLarge: playback.setPlaybackRate(playback.playbackRate - 0.25)
        case .speedUpLarge: playback.setPlaybackRate(playback.playbackRate + 0.25)
        case .resetSpeed: playback.setPlaybackRate(1)
        case .setSelectionStart: viewModel.setSelectionStart(seconds: playback.currentTimeSeconds)
        case .setSelectionEnd: viewModel.setSelectionEnd(seconds: playback.currentTimeSeconds)
        case .zoomOut: changeWaveformZoom(dividingBy: 1.5)
        case .zoomIn: changeWaveformZoom(multiplyingBy: 1.5)
        case .zoomOutLarge: changeWaveformZoom(dividingBy: 4)
        case .zoomInLarge: changeWaveformZoom(multiplyingBy: 4)
        case .zoomToSelection: zoomToSelection()
        case .jumpToFileStart: seekAndReveal(0)
        case .jump10: seekAndReveal(playbackDuration * 0.1)
        case .jump20: seekAndReveal(playbackDuration * 0.2)
        case .jump30: seekAndReveal(playbackDuration * 0.3)
        case .jump40: seekAndReveal(playbackDuration * 0.4)
        case .jump50: seekAndReveal(playbackDuration * 0.5)
        case .jump60: seekAndReveal(playbackDuration * 0.6)
        case .jump70: seekAndReveal(playbackDuration * 0.7)
        case .jump80: seekAndReveal(playbackDuration * 0.8)
        case .jump90: seekAndReveal(playbackDuration * 0.9)
        }
    }

    private func jump(to positions: [Double], forward: Bool) {
        let sorted = positions.sorted()
        let current = playback.currentTimeSeconds
        let target = forward
            ? sorted.first(where: { $0 > current + 0.05 })
            : sorted.last(where: { $0 < current - 0.05 })
        if let target { seekAndReveal(target) }
    }

    private func seekAndReveal(_ seconds: Double) {
        playback.seek(to: seconds)
        waveformCenterSeconds = clampedWaveformCenter(seconds)
        requestVisibleWaveform()
    }

    private func navigateToSegmentBoundary(_ seconds: Double) {
        if preferences.clickStartsPlayback {
            playback.play(from: seconds)
        } else {
            seekAndReveal(seconds)
        }
    }

    private func handleTimelineScrollZoom(_ delta: Double, _ precise: Bool) {
        guard abs(delta) > 0.001 else { return }
        if precise {
            setWaveformZoomAroundVisibleCenter(waveformZoom * exp(-delta * 0.012))
        } else if delta > 0 {
            changeWaveformZoom(dividingBy: 1.5)
        } else {
            changeWaveformZoom(multiplyingBy: 1.5)
        }
    }

    private func handleTimelineMagnify(_ magnification: Double) {
        guard abs(magnification) > 0.000_1 else { return }
        setWaveformZoomAroundVisibleCenter(
            waveformZoom * max(0.2, 1 + magnification)
        )
    }

    private func handleTimelinePan(_ delta: Double, _ precise: Bool) {
        guard waveformZoom > 1, abs(delta) > 0.001 else { return }
        let visibleDuration = max(waveformVisibleEnd - waveformVisibleStart, 0.001)
        let secondsPerPoint = visibleDuration / max(waveformPixelWidth, 1)
        let requestedDelta = -delta * secondsPerPoint * (precise ? 1 : 4)
        let maximumStart = max(0, playbackDuration - visibleDuration)
        let nextStart = min(max(waveformVisibleStart + requestedDelta, 0), maximumStart)
        let appliedDelta = nextStart - waveformVisibleStart
        guard abs(appliedDelta) > 0.000_001 else { return }
        waveformCenterSeconds = clampedWaveformCenter(nextStart + visibleDuration / 2)
        playback.seekInteractively(to: playback.currentTimeSeconds + appliedDelta)
        requestVisibleWaveform()
    }

    private func setWaveformZoomAroundVisibleCenter(_ value: Double) {
        let visibleCenter = (waveformVisibleStart + waveformVisibleEnd) / 2
        waveformZoom = min(max(value, 1), 64)
        waveformCenterSeconds = clampedWaveformCenter(visibleCenter)
        requestVisibleWaveform()
    }

    private func keepPlaybackVisible(_ seconds: Double) {
        guard waveformZoom > 1 else { return }
        let visibleDuration = max(waveformVisibleEnd - waveformVisibleStart, 0.001)
        let safeStart = waveformVisibleStart + visibleDuration * 0.10
        let safeEnd = waveformVisibleStart + visibleDuration * 0.85
        guard seconds < safeStart || seconds > safeEnd else { return }
        let nextStart = min(
            max(seconds - visibleDuration * 0.10, 0),
            max(0, playbackDuration - visibleDuration)
        )
        waveformCenterSeconds = clampedWaveformCenter(nextStart + visibleDuration / 2)
        requestVisibleWaveform()
    }

    private func setVisibleWaveformRange(start: Double, end: Double) {
        let duration = max(playbackDuration, 0.001)
        let clampedStart = min(max(start, 0), duration)
        let clampedEnd = min(max(end, clampedStart + 0.001), duration)
        let windowDuration = max(clampedEnd - clampedStart, 0.001)
        waveformZoom = min(max(duration / windowDuration, 1), 64)
        waveformCenterSeconds = clampedWaveformCenter((clampedStart + clampedEnd) / 2)
        requestVisibleWaveform()
    }

    private func changeWaveformZoom(multiplyingBy factor: Double) {
        setWaveformZoom(waveformZoom * factor)
    }

    private func changeWaveformZoom(dividingBy factor: Double) {
        setWaveformZoom(waveformZoom / factor)
    }

    private func setWaveformZoom(_ value: Double) {
        setWaveformZoomAroundVisibleCenter(value)
    }

    private func zoomToSelection() {
        let duration = max(playbackDuration, 0.001)
        let selectionDuration = max(viewModel.parsedSelectionEnd - viewModel.parsedSelectionStart, 0.001)
        waveformZoom = min(max(duration / selectionDuration, 1), 64)
        waveformCenterSeconds = clampedWaveformCenter(
            (viewModel.parsedSelectionStart + viewModel.parsedSelectionEnd) / 2
        )
        requestVisibleWaveform()
    }

    private func adaptiveControlButton(
        _ title: String,
        systemImage: String,
        iconOnly: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            if iconOnly {
                Image(systemName: systemImage)
            } else {
                Label(title, systemImage: systemImage)
                    .fixedSize()
            }
        }
        .help(title)
        .accessibilityLabel(title)
    }

    private func requestVisibleWaveform() {
        guard viewModel.importedURL != nil, playbackDuration > 0 else { return }
        let sampleCount = waveformZoom <= 1
            ? AppViewModel.waveformSampleCount(forDuration: playbackDuration)
            : min(32_768, max(160, Int(waveformPixelWidth * 2)))
        viewModel.requestWaveformWindow(
            startSeconds: waveformVisibleStart,
            endSeconds: waveformVisibleEnd,
            sampleCount: sampleCount
        )
    }

    private func clampedWaveformCenter(_ value: Double) -> Double {
        let duration = max(playbackDuration, 0)
        guard duration > 0 else { return 0 }
        let half = duration / max(waveformZoom, 1) / 2
        return min(max(value, half), max(half, duration - half))
    }

    @ViewBuilder
    private func rowContextMenu(
        segmentID: String,
        startSeconds: Double?
    ) -> some View {
        Group {
            Button("播放", systemImage: "play.fill") {
                selectedItemID = segmentID
                if let startSeconds { playback.play(from: startSeconds) }
            }
            Button("修改正文", systemImage: "pencil") {
                resultMode = .paragraph
                selectedItemID = segmentID
                focusedTranscriptItemID = segmentID
            }
            Divider()
            Button("删除", systemImage: "trash", role: .destructive) {
                viewModel.deleteSegment(id: segmentID)
                if selectedItemID == segmentID { selectedItemID = nil }
            }
            Button("向前合并", systemImage: "arrow.up.to.line") {
                selectedItemID = viewModel.mergeSegment(id: segmentID, direction: .previous)
            }
            Button("向后合并", systemImage: "arrow.down.to.line") {
                selectedItemID = viewModel.mergeSegment(id: segmentID, direction: .next)
            }
            Button("向后插入条目", systemImage: "plus.rectangle.on.rectangle") {
                selectedItemID = viewModel.insertSegmentAfter(id: segmentID)
            }
            .keyboardShortcut("i", modifiers: .command)
        }
        .tint(accent)
    }

    @ViewBuilder
    private func sentenceContextMenu(
        sentence: SentenceProjection,
        startSeconds: Double?
    ) -> some View {
        Group {
            Button("播放", systemImage: "play.fill") {
                selectedItemID = sentence.id
                if let startSeconds { playback.play(from: startSeconds) }
            }
            Button("修改正文", systemImage: "pencil") {
                resultMode = .sentence
                selectedItemID = sentence.id
                focusedTranscriptItemID = sentence.id
            }
            Divider()
            Button("删除句子", systemImage: "trash", role: .destructive) {
                viewModel.deleteSentence(sentence)
                if selectedItemID == sentence.id { selectedItemID = nil }
            }
            Button("向前合并句子", systemImage: "arrow.up.to.line") {
                selectedItemID = viewModel.mergeSentence(
                    id: sentence.id,
                    direction: .previous,
                    projections: timedSentences
                )
            }
            Button("向后合并句子", systemImage: "arrow.down.to.line") {
                selectedItemID = viewModel.mergeSentence(
                    id: sentence.id,
                    direction: .next,
                    projections: timedSentences
                )
            }
            Button("向后插入句子", systemImage: "plus.rectangle.on.rectangle") {
                selectedItemID = viewModel.insertSentenceAfter(sentence)
            }
            .keyboardShortcut("i", modifiers: .command)
        }
        .tint(accent)
    }

    @ViewBuilder
    private func wordContextMenu(
        sentence: SentenceProjection,
        word: WordTiming
    ) -> some View {
        Group {
            Button("播放", systemImage: "play.fill") {
                selectedItemID = word.id
                playback.play(from: word.startSeconds)
            }
            Button("修改字词", systemImage: "pencil") {
                resultMode = .word
                selectedItemID = word.id
                focusedTranscriptItemID = word.id
            }
            Divider()
            Button("删除字词", systemImage: "trash", role: .destructive) {
                viewModel.deleteWord(
                    id: word.id,
                    segmentID: sentence.segmentID,
                    sentenceRange: sentence.textRange,
                    sentenceWords: sentence.words
                )
                if selectedItemID == word.id { selectedItemID = nil }
            }
            Button("向前合并字词", systemImage: "arrow.up.to.line") {
                selectedItemID = viewModel.mergeWord(
                    id: word.id,
                    direction: .previous,
                    segmentID: sentence.segmentID,
                    sentenceRange: sentence.textRange,
                    sentenceWords: sentence.words
                )
            }
            Button("向后合并字词", systemImage: "arrow.down.to.line") {
                selectedItemID = viewModel.mergeWord(
                    id: word.id,
                    direction: .next,
                    segmentID: sentence.segmentID,
                    sentenceRange: sentence.textRange,
                    sentenceWords: sentence.words
                )
            }
            Button("向后插入字词", systemImage: "plus.rectangle.on.rectangle") {
                selectedItemID = viewModel.insertWordAfter(
                    id: word.id,
                    segmentID: sentence.segmentID,
                    sentenceRange: sentence.textRange,
                    sentenceWords: sentence.words
                )
            }
            .keyboardShortcut("i", modifiers: .command)
        }
        .tint(accent)
    }

    private struct PlaybackSelection: Hashable {
        let url: URL
        let streamIndex: Int?
        let ordinal: Int?
        let count: Int
    }

    private var playbackSelection: PlaybackSelection? {
        guard viewModel.mediaProbeReady, let url = viewModel.importedURL,
              !viewModel.audioTrackSelectionRequired else { return nil }
        return PlaybackSelection(url: url, streamIndex: viewModel.selectedAudioStreamIndex, ordinal: viewModel.selectedAudioTrack?.ordinal, count: viewModel.mediaAudioStreamCount)
    }

    private func startWithModelCheck(preserveCurrentResults: Bool) {
        if viewModel.modelSelection.requiresConfirmation {
            pendingPreserveResults = preserveCurrentResults
            pendingConfirmedModelID = viewModel.modelSelection.modelID
            showingModelConfirmation = true
        } else {
            viewModel.startTranscription(preserveCurrentResults: preserveCurrentResults)
        }
    }

    private func requestStartTranscription() {
        if viewModel.hasUserEdits, !viewModel.segments.isEmpty {
            showingRetranscriptionConfirmation = true
        } else {
            startWithModelCheck(preserveCurrentResults: true)
        }
    }

    private func handleApplicationCommand(_ command: ApplicationCommandEvent) {
        guard runtime.selectedSection == .fileTranscription
                || runtime.selectedSection == .karaoke else { return }
        switch command {
        case .saveProject:
            saveProject(forceSaveAs: false)
        case .saveProjectAs:
            saveProject(forceSaveAs: true)
        case .export:
            if runtime.selectedSection == .fileTranscription { presentExportSavePanel() }
        case .selectPreviousItem:
            selectAdjacentItem(forward: false)
        case .selectNextItem:
            selectAdjacentItem(forward: true)
        case .insertItemAfter:
            switch resultMode {
            case .paragraph:
                let segmentID = selectedSegmentID
                    ?? viewModel.activeSegmentID
                    ?? viewModel.segments.last?.id
                if let segmentID {
                    selectedItemID = viewModel.insertSegmentAfter(id: segmentID)
                }
            case .sentence:
                let sentence = selectedItemID.flatMap { id in
                    timedSentences.first(where: { $0.id == id })
                } ?? timedSentences.last
                if let sentence {
                    selectedItemID = viewModel.insertSentenceAfter(sentence)
                }
            case .word:
                let pair = timedSentences.lazy.compactMap { sentence in
                    sentence.words.first(where: { $0.id == selectedItemID }).map { (sentence, $0) }
                }.first
                if let (sentence, word) = pair {
                    selectedItemID = viewModel.insertWordAfter(
                        id: word.id,
                        segmentID: sentence.segmentID,
                        sentenceRange: sentence.textRange,
                        sentenceWords: sentence.words
                    )
                }
            }
        case .undo, .redo, .selectWorkspace, .openSettings:
            break
        }
    }

    private var selectedSegmentID: String? {
        if viewModel.segments.contains(where: { $0.id == selectedItemID }) { return selectedItemID }
        if let sentence = timedSentences.first(where: { $0.id == selectedItemID }) {
            return sentence.segmentID
        }
        if let sentence = timedSentences.first(where: { projection in
            projection.words.contains(where: { $0.id == selectedItemID })
        }) {
            return sentence.segmentID
        }
        return nil
    }

    private func selectAdjacentItem(forward: Bool) {
        let items: [(id: String, start: Double?)] = switch resultMode {
        case .paragraph:
            viewModel.segments.map {
                ($0.id, $0.timingState == .unresolved ? nil : $0.startSeconds)
            }
        case .sentence:
            timedSentences.map {
                ($0.id, viewModel.sentenceBoundaries[$0.id]?.startSeconds ?? $0.startSeconds)
            }
        case .word:
            timedSentences.flatMap { sentence in
                sentence.words.map { ($0.id, Optional($0.startSeconds)) }
            }
        }
        guard !items.isEmpty else { return }
        let currentIndex = selectedItemID.flatMap { selected in items.firstIndex(where: { $0.id == selected }) }
        let nextIndex: Int
        if let currentIndex {
            nextIndex = min(max(currentIndex + (forward ? 1 : -1), 0), items.count - 1)
        } else {
            nextIndex = forward ? 0 : items.count - 1
        }
        let item = items[nextIndex]
        selectedItemID = item.id
        if preferences.selectionMovesPlaybackPosition, let start = item.start {
            activateTranscriptPosition(start, mode: resultMode)
        }
    }

    private func scrollToCurrentResult(proxy: ScrollViewProxy) {
        let targetID: String? = switch resultMode {
        case .paragraph:
            viewModel.activeSegmentID
        case .sentence:
            timedSentences.last(where: {
                guard let start = viewModel.sentenceBoundaries[$0.id]?.startSeconds ?? $0.startSeconds else { return false }
                return start <= playback.currentTimeSeconds
            })?.id
        case .word:
            timedSentences.flatMap(\.words).last(where: {
                $0.startSeconds <= playback.currentTimeSeconds
            })?.id
        }
        guard let targetID, targetID != lastAutoFollowTargetID else { return }
        lastAutoFollowTargetID = targetID
        withAnimation(.easeOut(duration: 0.16)) {
            proxy.scrollTo(targetID, anchor: .center)
        }
    }

    private func saveProject(
        forceSaveAs: Bool,
        completion: ((Bool) -> Void)? = nil
    ) {
        guard viewModel.importedURL != nil else {
            viewModel.errorMessage = "请先导入媒体或工程文件。"
            completion?(false)
            return
        }
        if !forceSaveAs, let currentProjectURL {
            writeProject(to: currentProjectURL, completion: completion)
            return
        }
        let panel = NSSavePanel()
        panel.title = forceSaveAs ? "工程另存为" : "保存工程"
        panel.prompt = "保存"
        panel.allowedContentTypes = [UTType(filenameExtension: ProjectDocument.fileExtension) ?? .data]
        panel.allowsOtherFileTypes = false
        panel.isExtensionHidden = false
        let base = viewModel.importedURL?.deletingPathExtension().lastPathComponent ?? "Multi-ASR"
        panel.nameFieldStringValue = "\(base).\(ProjectDocument.fileExtension)"
        guard let window = NSApp.keyWindow else {
            viewModel.errorMessage = "找不到可用于显示保存窗口的主窗口。"
            completion?(false)
            return
        }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else {
                completion?(false)
                return
            }
            currentProjectURL = url
            writeProject(to: url, completion: completion)
        }
    }

    private func writeProject(to url: URL, completion: ((Bool) -> Void)? = nil) {
        Task {
            do {
                let project = try await viewModel.projectDocumentSnapshot(
                    karaoke: karaoke.project.lines.isEmpty ? nil : karaoke.project
                )
                try project.encodedData().write(to: url, options: .atomic)
                completion?(true)
            } catch {
                viewModel.errorMessage = "工程保存失败：\(error.localizedDescription)"
                completion?(false)
            }
        }
    }

    private func requestImport(_ url: URL, preserveKaraoke: Bool = false) {
        guard url.isFileURL else {
            viewModel.errorMessage = "只能导入本地文件。"
            return
        }
        if viewModel.importedURL != nil {
            pendingImportURL = url
            pendingImportPreservesKaraoke = preserveKaraoke
            showingImportReplacementConfirmation = true
        } else {
            performImport(url, preserveKaraoke: preserveKaraoke)
        }
    }

    private func performImport(_ url: URL, preserveKaraoke: Bool = false) {
        if isProjectFile(url) {
            importProject(from: url)
        } else if isSupportedMedia(url) {
            importMedia(url, preserveKaraoke: preserveKaraoke)
        } else {
            importTranscript(from: url)
        }
    }

    private func isProjectFile(_ url: URL) -> Bool {
        if url.pathExtension.lowercased() == ProjectDocument.fileExtension { return true }
        guard url.pathExtension.lowercased() == "json",
              let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return object["format"] as? String == ProjectDocument.formatIdentifier
    }

    private func importProject(from url: URL) {
        do {
            let project = try ProjectDocument.decode(from: Data(contentsOf: url))
            let expectedMediaURL = URL(fileURLWithPath: project.media.path)
            if FileManager.default.fileExists(atPath: expectedMediaURL.path) {
                loadProject(project, projectURL: url, mediaURL: expectedMediaURL)
                return
            }
            let panel = NSOpenPanel()
            panel.title = "重新关联原媒体"
            panel.message = "工程中的原媒体已移动，请选择「\(project.media.displayName)」或对应文件。"
            panel.prompt = "重新关联"
            panel.allowedContentTypes = [.audio, .movie]
            panel.allowsMultipleSelection = false
            guard let window = NSApp.keyWindow else {
                viewModel.errorMessage = "工程媒体不存在，且找不到可显示重新关联窗口的主窗口。"
                return
            }
            panel.beginSheetModal(for: window) { response in
                guard response == .OK, let mediaURL = panel.url else { return }
                loadProject(project.relinkingMedia(to: mediaURL), projectURL: url, mediaURL: mediaURL)
            }
        } catch {
            viewModel.errorMessage = "工程文件无法读取：\(error.localizedDescription)"
        }
    }

    private func importTranscript(from url: URL) {
        guard viewModel.importedURL != nil else {
            viewModel.errorMessage = "请先打开媒体或工程，再导入转录文本。"
            return
        }
        do {
            let payload = try TranscriptImportParser.parse(url: url)
            Task {
                do {
                    let structure = try await viewModel.applyTranscriptImport(payload)
                    viewModel.sentenceBoundaries = Dictionary(
                        uniqueKeysWithValues: structure.sentences.map { ($0.id, $0.boundary) }
                    )
                    resultMode = .paragraph
                    selectedItemID = structure.paragraphs.first?.id
                    isAutoFollowEnabled = true
                } catch {
                    viewModel.errorMessage = "转录文件导入失败：\(error.localizedDescription)"
                }
            }
        } catch {
            viewModel.errorMessage = error.localizedDescription
        }
    }

    private func loadProject(_ project: ProjectDocument, projectURL: URL, mediaURL: URL) {
        Task {
            do {
                try await viewModel.importProjectDocument(project, mediaURL: mediaURL)
                await karaoke.load(project: project.karaoke)
                currentProjectURL = projectURL
                viewModel.sentenceBoundaries = Dictionary(
                    uniqueKeysWithValues: project.sentences.map { ($0.id, $0.boundary) }
                )
                resultMode = .paragraph
                isAutoFollowEnabled = true
                waveformZoom = 1
                waveformCenterSeconds = 0
                let duration = max(project.media.durationSeconds ?? 0, 0)
                if duration > 0 {
                    viewModel.requestWaveformWindow(
                        startSeconds: 0,
                        endSeconds: duration,
                        sampleCount: AppViewModel.waveformSampleCount(forDuration: duration)
                    )
                }
            } catch {
                viewModel.errorMessage = "工程导入失败：\(error.localizedDescription)"
            }
        }
    }

    private func presentExportSavePanel() {
        guard let sourceURL = viewModel.importedURL else { return }
        let storedFormat = TranscriptExportFormat(rawValue: viewModel.exportFormat) ?? .txtTimed
        let initialFormat = storedFormat == .tsv && !hasExportableWords ? .txtTimed : storedFormat
        let draft = TranscriptExportPanelDraft(
            format: initialFormat,
            timeline: viewModel.exportTimeline,
            hasWords: hasExportableWords
        )
        let sourceBaseName = sourceURL.deletingPathExtension().lastPathComponent
        let panel = NSSavePanel()
        panel.title = "导出转录结果"
        panel.prompt = "导出"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = initialFormat.suggestedName(sourceBaseName: sourceBaseName)
        configureExportPanel(panel, format: initialFormat)
        if let directoryPath = preferences.exportDirectoryPath {
            let directory = URL(fileURLWithPath: directoryPath, isDirectory: true)
            if FileManager.default.fileExists(atPath: directory.path) {
                panel.directoryURL = directory
            }
        }
        panel.accessoryView = TranscriptExportAccessoryNSView(
            draft: draft,
            onFormatChange: { [weak panel] previous, next in
                guard let panel else { return }
                panel.nameFieldStringValue = next.replacingSuffix(
                    in: panel.nameFieldStringValue,
                    from: previous
                )
                configureExportPanel(panel, format: next)
            }
        )
        guard let window = NSApp.keyWindow else {
            viewModel.errorMessage = "找不到可用于显示保存窗口的主窗口。"
            return
        }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let destinationURL = panel.url else { return }
            submitExportSelection(destinationURL: destinationURL, draft: draft, window: window)
        }
    }

    private func configureExportPanel(_ panel: NSSavePanel, format: TranscriptExportFormat) {
        panel.allowedContentTypes = [format.contentType]
        panel.allowsOtherFileTypes = !format.isDirectoryOutput
        panel.nameFieldLabel = format.isDirectoryOutput ? "文件夹名称：" : "文件名称："
    }

    private func submitExportSelection(
        destinationURL: URL,
        draft: TranscriptExportPanelDraft,
        window: NSWindow
    ) {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(
            atPath: destinationURL.path,
            isDirectory: &isDirectory
        )
        if draft.format.isDirectoryOutput, exists, isDirectory.boolValue {
            let alert = NSAlert()
            alert.messageText = "合并到现有文件夹？"
            alert.informativeText = "将保留文件夹中的其他内容，并覆盖本次导出的同名文件。"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "合并并覆盖同名文件")
            alert.addButton(withTitle: "取消")
            alert.beginSheetModal(for: window) { response in
                guard response == .alertFirstButtonReturn else { return }
                performExport(destinationURL: destinationURL, draft: draft, overwrite: true)
            }
            return
        }
        performExport(destinationURL: destinationURL, draft: draft, overwrite: exists)
    }

    private func performExport(
        destinationURL: URL,
        draft: TranscriptExportPanelDraft,
        overwrite: Bool
    ) {
        viewModel.exportTranscript(
            TranscriptExportRequest(
                destinationURL: destinationURL,
                format: draft.format,
                timeline: draft.timeline,
                overwriteExisting: overwrite
            )
        )
    }

    private func importMedia(_ url: URL, preserveKaraoke: Bool = false) {
        guard isSupportedMedia(url) else {
            viewModel.errorMessage = "仅支持本地音频文件或含音轨视频。"
            return
        }
        Task {
            guard await viewModel.validateMediaForImport(url) else { return }
            let preserveUnattachedLyrics = preserveKaraoke
                || (viewModel.importedURL == nil && !karaoke.project.lines.isEmpty)
            karaoke.prepareForMediaImport(preserveUnattachedLyrics: preserveUnattachedLyrics)
            viewModel.importFile(url)
            currentProjectURL = nil
            selectedItemID = nil
            viewModel.sentenceBoundaries = [:]
            isAutoFollowEnabled = true
            resultMode = .paragraph
            waveformZoom = 1
            waveformCenterSeconds = 0
            focusedTimeField = nil
            pendingImportPreservesKaraoke = false
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
    }

    private func isSupportedMedia(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        if let contentType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType {
            return contentType.conforms(to: .audio) || contentType.conforms(to: .movie)
        }
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .audio) || type.conforms(to: .movie)
    }

    private var hasExportableWords: Bool {
        viewModel.words.contains { $0.timingState == .aligned || $0.timingState == .manual }
    }

    private var playbackDuration: Double {
        playback.durationSeconds > 0 ? playback.durationSeconds : viewModel.mediaDurationSeconds
    }

    private var playbackRates: [Double] {
        (10...60).map { Double($0) / 20 }
    }

    private func inspectorCard<Content: View>(_ title: String, value: String, @ViewBuilder content: () -> Content) -> some View {
        glassCard {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(title).font(.caption.bold())
                    Spacer()
                    Text(value).font(.caption2).foregroundStyle(.secondary)
                }
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func glassCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(12)
            .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 16))
            .overlay {
                RoundedRectangle(cornerRadius: 16)
                    .stroke(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 1)
            }
    }
}
