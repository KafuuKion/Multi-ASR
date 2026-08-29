import SwiftUI
import AppKit
import SwiftUI
import UniformTypeIdentifiers

private let accent = Color(red: 53 / 255, green: 199 / 255, blue: 195 / 255)

private enum SelectionTimeField: Hashable {
    case start
    case end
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
    @ObservedObject private var memoryPressure: MemoryPressureMonitor
    @ObservedObject private var applicationShortcuts: ApplicationShortcutManager
    @ObservedObject private var preferences: AppPreferences
    @StateObject private var playback = PlaybackController()
    @State private var showingFileImporter = false
    @State private var isDropTargeted = false
    @State private var showTimestamps = true
    @State private var displayPrecision = TimeDisplayPrecision.milliseconds
    @State private var isAutoFollowEnabled = true
    @State private var resultMode = TranscriptResultMode.paragraph
    @State private var waveformZoom = 1.0
    @State private var waveformCenterSeconds = 0.0
    @State private var waveformPixelWidth = 800.0
    @FocusState private var focusedTimeField: SelectionTimeField?

    init(runtime: AppRuntime = .shared) {
        _runtime = ObservedObject(wrappedValue: runtime)
        _viewModel = ObservedObject(wrappedValue: runtime.fileViewModel)
        _realtime = ObservedObject(wrappedValue: runtime.realtimeViewModel)
        _memoryPressure = ObservedObject(wrappedValue: runtime.memoryPressure)
        _applicationShortcuts = ObservedObject(wrappedValue: runtime.applicationShortcuts)
        _preferences = ObservedObject(wrappedValue: runtime.preferences)
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 176, ideal: 190, max: 220)
        } content: {
            selectedWorkspace
                .navigationSplitViewColumnWidth(min: 580, ideal: 760)
        } detail: {
            selectedInspector
                .navigationSplitViewColumnWidth(min: 270, ideal: 300, max: 340)
        }
        .tint(preferences.controlTint)
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        .toolbar {
            if runtime.selectedSection == .fileTranscription {
                ToolbarItem(placement: .primaryAction) {
                    Button("导入文件", systemImage: "plus") {
                        presentMediaImporter()
                    }
                }
            }
        }
        .background(MainWindowAccessor(runtime: runtime))
        .onAppear {
            runtime.installApplicationServices()
            configureApplicationShortcuts()
            DispatchQueue.main.async { focusedTimeField = nil }
        }
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.audio, .movie],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case let .success(urls):
                guard let url = urls.first else { return }
                _ = importMedia(url)
            case let .failure(error):
                viewModel.errorMessage = error.localizedDescription
            }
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
        .onChange(of: viewModel.words.isEmpty) { _, isEmpty in
            if isEmpty { resultMode = .paragraph }
        }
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

    private var sidebar: some View {
        List {
            sidebarButton("文件转录", systemImage: "doc.text", section: .fileTranscription)
            sidebarButton("实时转录", systemImage: "waveform.badge.mic", section: .realtime)
            sidebarButton("历史记录", systemImage: "clock.arrow.circlepath", section: .history)
            sidebarButton("模型管理", systemImage: "shippingbox", section: .models)
            Divider()
            sidebarButton("设置", systemImage: "gearshape", section: .settings)
        }
        .listStyle(.sidebar)
        .navigationTitle("Multi-ASR")
        .safeAreaInset(edge: .bottom) {
            Label("文件仅在本机处理", systemImage: "checkmark.shield")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding()
        }
    }

    private func sidebarButton(
        _ title: String,
        systemImage: String,
        section: WorkspaceSection
    ) -> some View {
        Button {
            runtime.selectedSection = section
        } label: {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(
            runtime.selectedSection == section ? accent.opacity(0.16) : Color.clear
        )
    }

    @ViewBuilder
    private var selectedWorkspace: some View {
        switch runtime.selectedSection {
        case .fileTranscription:
            workspace
        case .realtime:
            RealtimeWorkspaceView(realtime: realtime)
        case .history:
            HistoryWorkspaceView(
                fileViewModel: viewModel,
                realtime: realtime,
                openRealtime: { runtime.selectedSection = .realtime },
                openFile: { runtime.selectedSection = .fileTranscription }
            )
        case .models:
            ModelManagementView(viewModel: viewModel, memoryPressure: memoryPressure)
        case .settings:
            SettingsWorkspaceView(
                shortcuts: runtime.shortcuts,
                applicationShortcuts: applicationShortcuts,
                preferences: preferences
            )
        }
    }

    @ViewBuilder
    private var selectedInspector: some View {
        switch runtime.selectedSection {
        case .fileTranscription:
            inspector
        case .realtime:
            RealtimeInspectorView(
                realtime: realtime,
                fileViewModel: viewModel,
                memoryPressure: memoryPressure
            )
        case .history:
            supplementaryInspector(
                title: "历史记录",
                message: "实时会话结束后自动保存；文件文字修订仍可在文件工作台恢复。",
                systemImage: "clock.arrow.circlepath"
            )
        case .models:
            supplementaryInspector(
                title: "模型边界",
                message: "只下载目录中已启用且固定 revision 的模型。ASR、实时会话和 ForcedAligner 不同时驻留。",
                systemImage: "shippingbox"
            )
        case .settings:
            supplementaryInspector(
                title: "快捷键",
                message: "默认没有全局组合。保存时若系统报告冲突，原设置保持不变。",
                systemImage: "keyboard"
            )
        }
    }

    private func supplementaryInspector(title: String, message: String, systemImage: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
    }

    private var workspace: some View {
        VStack(spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("FILE TRANSCRIPTION").font(.caption2.bold()).tracking(1.4).foregroundStyle(accent)
                    Text(viewModel.importedURL?.lastPathComponent ?? "尚未导入文件").font(.title2.bold())
                    Text(viewModel.importedURL == nil ? "支持本地音频和含音轨视频" : "原文件保持不变")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("导入文件", systemImage: "plus") { presentMediaImporter() }
                    .buttonStyle(.borderedProminent)
                    .tint(preferences.controlTint)
                    .foregroundStyle(Color.black.opacity(0.82))
            }

            glassCard {
                VStack(spacing: 10) {
                    HStack {
                        Text("波形 · 播放与转录范围").font(.headline)
                        Spacer()
                        TextField(
                            "开始",
                            text: Binding(
                                get: { viewModel.selectionStart },
                                set: { viewModel.updateSelectionStartInput($0) }
                            )
                        )
                        .focused($focusedTimeField, equals: .start)
                        .onSubmit {
                            viewModel.commitSelectionInputs()
                            focusedTimeField = nil
                        }
                        .frame(width: 112)
                        Image(systemName: "arrow.right")
                        TextField(
                            "结束",
                            text: Binding(
                                get: { viewModel.selectionEnd },
                                set: { viewModel.updateSelectionEndInput($0) }
                            )
                        )
                        .focused($focusedTimeField, equals: .end)
                        .onSubmit {
                            viewModel.commitSelectionInputs()
                            focusedTimeField = nil
                        }
                        .frame(width: 112)
                    }
                    waveform
                    zoomControls
                    playerControls
                    HStack {
                        Text("可视范围：\(AppViewModel.formatTimestamp(waveformVisibleStart, precision: displayPrecision)) ～ \(AppViewModel.formatTimestamp(waveformVisibleEnd, precision: displayPrecision))")
                        Spacer()
                        Text("[ / ] 设置选区 · 0 放大到选区")
                    }
                    .font(.caption2).foregroundStyle(.secondary)
                }
            }

            glassCard {
                transcriptResults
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
            guard let url = urls.first(where: isSupportedMedia) else {
                viewModel.errorMessage = "仅支持本地音频文件或含音轨视频。"
                return false
            }
            return importMedia(url)
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
    }

    private var transcriptResults: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                HStack {
                    Text(resultMode == .word ? "真实字词时间 · 只读显示" : "可编辑转录 · 点击时间跳转播放")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if resultMode == .paragraph, !isAutoFollowEnabled {
                        Button("继续跟随", systemImage: "location.fill") {
                            isAutoFollowEnabled = true
                            if let id = viewModel.activeSegmentID {
                                withAnimation { proxy.scrollTo(id, anchor: .center) }
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(accent)
                    }
                    Picker("结果模式", selection: $resultMode) {
                        ForEach(TranscriptResultMode.allCases) { mode in
                            Text(mode.label)
                                .tag(mode)
                                .disabled(mode == .word && viewModel.words.isEmpty)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 190)
                    Toggle("显示时间戳", isOn: $showTimestamps)
                        .toggleStyle(.switch).controlSize(.small)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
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
        }
    }

    @ViewBuilder
    private func paragraphResults(proxy: ScrollViewProxy) -> some View {
        if viewModel.segments.isEmpty {
            ContentUnavailableView(
                viewModel.isWorking ? "正在生成转录" : "尚无转录结果",
                systemImage: viewModel.isWorking ? "waveform" : "text.page",
                description: Text(viewModel.importedURL == nil ? "先导入一个本地音频或视频文件。" : "确认范围和模型后开始转录。")
            )
            .frame(maxHeight: .infinity)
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
            .simultaneousGesture(
                DragGesture(minimumDistance: 3).onChanged { _ in
                    isAutoFollowEnabled = false
                }
            )
            .onChange(of: viewModel.activeSegmentID) { _, id in
                guard isAutoFollowEnabled, let id else { return }
                withAnimation(.easeOut(duration: 0.18)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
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
            }
        }
    }

    private func sentenceRow(_ sentence: SentenceProjection) -> some View {
        let isCurrent: Bool
        if let start = sentence.startSeconds, let end = sentence.endSeconds {
            isCurrent = isActive(start, end)
        } else {
            isCurrent = false
        }
        return HStack(alignment: .top, spacing: 10) {
            if showTimestamps,
               let start = sentence.startSeconds,
               let end = sentence.endSeconds {
                Button {
                    activateTranscriptPosition(start, mode: .sentence)
                } label: {
                    VStack(alignment: .leading) {
                        Text(AppViewModel.formatTimestamp(start, precision: displayPrecision))
                            .foregroundStyle(accent).bold()
                        Text(AppViewModel.formatTimestamp(end, precision: displayPrecision))
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption2.monospacedDigit())
                }
                .buttonStyle(.plain)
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
            .lineLimit(1...5)
            .onSubmit { viewModel.commitPendingRevision() }
        }
        .padding(10)
        .background(
            isCurrent ? accent.opacity(0.14) : Color.clear,
            in: .rect(cornerRadius: 12)
        )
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
                                if let start = sentence.startSeconds,
                                   let end = sentence.endSeconds {
                                    Button {
                                        activateTranscriptPosition(start, mode: .sentence)
                                    } label: {
                                        Text("\(AppViewModel.formatTimestamp(start, precision: displayPrecision)) → \(AppViewModel.formatTimestamp(end, precision: displayPrecision))")
                                            .font(.caption2.monospacedDigit().bold())
                                            .foregroundStyle(accent)
                                    }
                                    .buttonStyle(.plain)
                                }
                                LazyVGrid(
                                    columns: [GridItem(.adaptive(minimum: 88), alignment: .leading)],
                                    alignment: .leading,
                                    spacing: 6
                                ) {
                                    ForEach(sentence.words) { word in
                                        Button {
                                            activateTranscriptPosition(word.startSeconds, mode: .word)
                                        } label: {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(word.text).foregroundStyle(.primary)
                                                Text(AppViewModel.formatTimestamp(word.startSeconds, precision: displayPrecision))
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.horizontal, 7).padding(.vertical, 5)
                                            .background(
                                                isActive(word.startSeconds, word.endSeconds)
                                                    ? accent.opacity(0.24) : accent.opacity(0.08),
                                                in: .rect(cornerRadius: 8)
                                            )
                                        }
                                        .buttonStyle(.plain)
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
                    DragGesture(minimumDistance: 0).onChanged { value in
                        let fraction = Double(min(max(value.location.x / max(geometry.size.width, 1), 0), 1))
                        playback.seek(to: visibleStart + fraction * visibleDuration)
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
        .frame(height: 78)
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
                Button {
                    activateTranscriptPosition(segment.startSeconds, mode: .paragraph)
                } label: {
                    VStack(alignment: .leading) {
                        Text(AppViewModel.formatTimestamp(segment.startSeconds, precision: displayPrecision)).foregroundStyle(accent).bold()
                        Text(AppViewModel.formatTimestamp(segment.endSeconds, precision: displayPrecision)).foregroundStyle(.secondary)
                    }
                    .font(.caption2.monospacedDigit())
                }
                .buttonStyle(.plain)
                .help("从该段开始播放")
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
            .lineLimit(2...6)
            .onSubmit { viewModel.commitPendingRevision() }
            Text(segment.language)
                .font(.caption2.bold()).foregroundStyle(accent)
        }
        .padding(10)
        .background(segment.isActive ? accent.opacity(0.14) : .clear, in: .rect(cornerRadius: 12))
        .overlay(alignment: .leading) {
            if segment.isActive {
                RoundedRectangle(cornerRadius: 2).fill(accent).frame(width: 3).padding(.vertical, 5)
            }
        }
    }

    private var zoomControls: some View {
        HStack(spacing: 8) {
            adaptiveControlButton("缩小", systemImage: "minus.magnifyingglass") {
                changeWaveformZoom(dividingBy: 1.5)
            }
            .help("缩小波形（-）")
            Text("\(waveformZoom, specifier: "%.2f")×")
                .font(.caption.monospacedDigit())
                .frame(width: 48)
            adaptiveControlButton("放大", systemImage: "plus.magnifyingglass") {
                changeWaveformZoom(multiplyingBy: 1.5)
            }
            .help("放大波形（=）")
            adaptiveControlButton(
                "放大到选区",
                systemImage: "arrow.up.left.and.arrow.down.right"
            ) {
                zoomToSelection()
            }
            .disabled(viewModel.importedURL == nil)
            Slider(
                value: Binding(
                    get: { waveformCenterSeconds },
                    set: {
                        waveformCenterSeconds = clampedWaveformCenter($0)
                        requestVisibleWaveform()
                    }
                ),
                in: 0...max(playbackDuration, 0.001)
            )
            .disabled(waveformZoom <= 1 || viewModel.importedURL == nil)
            .help("移动当前波形查看窗口")
            Text("\(AppViewModel.formatTimestamp(playback.currentTimeSeconds, precision: displayPrecision)) / \(AppViewModel.formatTimestamp(playbackDuration, precision: displayPrecision))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .layoutPriority(2)
        }
        .disabled(viewModel.importedURL == nil)
    }

    private var playerControls: some View {
        HStack(spacing: 8) {
            adaptiveControlButton("段首", systemImage: "backward.end") {
                playback.playSegmentStart(viewModel.activeSegment, fallback: viewModel.parsedSelectionStart)
            }
            adaptiveControlButton("后退 5 秒", systemImage: "gobackward.5") {
                playback.skip(seconds: -5)
            }
            adaptiveControlButton(
                playback.isPlaying ? "暂停" : "播放",
                systemImage: playback.isPlaying ? "pause.fill" : "play.fill"
            ) {
                playback.togglePlayback()
            }
            .buttonStyle(.borderedProminent)
            .tint(preferences.controlTint)
            .foregroundStyle(Color.black.opacity(0.82))
            adaptiveControlButton("前进 5 秒", systemImage: "goforward.5") {
                playback.skip(seconds: 5)
            }
            adaptiveControlButton("段尾", systemImage: "forward.end") {
                playback.playSegmentTail(
                    viewModel.activeSegment,
                    fallbackStart: viewModel.parsedSelectionStart,
                    fallbackEnd: viewModel.parsedSelectionEnd
                )
            }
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
            .labelsHidden().frame(width: 84)
        }
        .disabled(viewModel.importedURL == nil)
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
                            viewModel.startTranscription()
                        }
                        .disabled(!viewModel.canTranscribe)
                    }
                }
                inspectorCard(
                    "识别模型",
                    value: viewModel.selectedModel?.isAvailable == true ? "本地可用" : "不可用"
                ) {
                    Picker("模型", selection: $viewModel.selectedModelID) {
                        if viewModel.models.isEmpty {
                            Text("正在读取模型目录").tag(viewModel.selectedModelID)
                        } else {
                            ForEach(viewModel.models.filter { $0.id.contains("asr") }) { model in
                                Text(model.isAvailable ? model.displayName : "\(model.displayName) · 未下载")
                                    .tag(model.id)
                            }
                        }
                    }
                    .disabled(viewModel.isWorking || viewModel.isAligning || viewModel.isExporting)
                    Label(
                        "内存压力：\(memoryPressure.label)",
                        systemImage: memoryPressure.isElevated ? "memorychip.fill" : "memorychip"
                    )
                    .font(.caption2)
                    .foregroundStyle(memoryPressure.isElevated ? Color.orange : Color.secondary)
                    Text("始终显示当前实际模型；对齐时使用独立进程。")
                        .font(.caption2).foregroundStyle(.secondary)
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
                    LabeledContent(
                        "上次格式",
                        value: TranscriptExportFormat(rawValue: viewModel.exportFormat)?.displayName
                            ?? TranscriptExportFormat.txtTimed.displayName
                    )
                    .font(.caption)
                    if viewModel.words.isEmpty {
                        Text("未对齐时「全部格式」导出 5 个文件；TSV 不会伪造字词时间。")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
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
                                viewModel.restoreRevision(revision)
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
                            .help("恢复此版本并保留现有历史")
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
        guard !samples.isEmpty, sourceDuration > 0 else { return samples }
        let lowerFraction = (waveformVisibleStart - sourceStart) / sourceDuration
        let upperFraction = (waveformVisibleEnd - sourceStart) / sourceDuration
        let lower = Int(lowerFraction * Double(samples.count - 1))
        let upper = Int(upperFraction * Double(samples.count - 1))
        let safeLower = min(max(lower, 0), samples.count - 1)
        let safeUpper = min(max(upper, safeLower), samples.count - 1)
        return Array(samples[safeLower...safeUpper])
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
        playback.currentTimeSeconds >= start && playback.currentTimeSeconds <= end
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

    private func keepPlaybackVisible(_ seconds: Double) {
        guard waveformZoom > 1 else { return }
        if seconds < waveformVisibleStart || seconds > waveformVisibleEnd {
            waveformCenterSeconds = clampedWaveformCenter(seconds)
            requestVisibleWaveform()
        }
    }

    private func changeWaveformZoom(multiplyingBy factor: Double) {
        setWaveformZoom(waveformZoom * factor)
    }

    private func changeWaveformZoom(dividingBy factor: Double) {
        setWaveformZoom(waveformZoom / factor)
    }

    private func setWaveformZoom(_ value: Double) {
        waveformZoom = min(max(value, 1), 64)
        let anchor = playback.currentTimeSeconds > 0
            ? playback.currentTimeSeconds
            : (viewModel.parsedSelectionStart + viewModel.parsedSelectionEnd) / 2
        waveformCenterSeconds = clampedWaveformCenter(anchor)
        requestVisibleWaveform()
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
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            ViewThatFits(in: .horizontal) {
                Label(title, systemImage: systemImage).fixedSize()
                Image(systemName: systemImage)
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

    private func presentExportSavePanel() {
        guard let sourceURL = viewModel.importedURL else { return }
        let storedFormat = TranscriptExportFormat(rawValue: viewModel.exportFormat) ?? .txtTimed
        let initialFormat = storedFormat == .tsv && viewModel.words.isEmpty ? .txtTimed : storedFormat
        let draft = TranscriptExportPanelDraft(
            format: initialFormat,
            timeline: viewModel.exportTimeline,
            hasWords: !viewModel.words.isEmpty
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
        panel.accessoryView = NSHostingView(
            rootView: TranscriptExportPanelAccessoryView(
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

    private func presentMediaImporter() {
        showingFileImporter = true
    }

    @discardableResult
    private func importMedia(_ url: URL) -> Bool {
        guard isSupportedMedia(url) else {
            viewModel.errorMessage = "仅支持本地音频文件或含音轨视频。"
            return false
        }
        playback.load(url)
        viewModel.importFile(url)
        isAutoFollowEnabled = true
        resultMode = .paragraph
        waveformZoom = 1
        waveformCenterSeconds = 0
        focusedTimeField = nil
        NSApp.keyWindow?.makeFirstResponder(nil)
        return true
    }

    private func isSupportedMedia(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        if let contentType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType {
            return contentType.conforms(to: .audio) || contentType.conforms(to: .movie)
        }
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .audio) || type.conforms(to: .movie)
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
