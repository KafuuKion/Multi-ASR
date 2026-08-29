import SwiftUI
import UniformTypeIdentifiers

private let accent = Color(red: 53 / 255, green: 199 / 255, blue: 195 / 255)

private enum SelectionHandle {
    case start
    case end
}

private enum FileImporterPurpose {
    case media
    case exportDirectory
}

struct ContentView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ObservedObject private var runtime: AppRuntime
    @ObservedObject private var viewModel: AppViewModel
    @ObservedObject private var realtime: RealtimeViewModel
    @ObservedObject private var memoryPressure: MemoryPressureMonitor
    @StateObject private var playback = PlaybackController()
    @State private var showingFileImporter = false
    @State private var fileImporterPurpose = FileImporterPurpose.media
    @State private var isDropTargeted = false
    @State private var showTimestamps = true
    @State private var displayPrecision = TimeDisplayPrecision.milliseconds
    @State private var draggingSelectionHandle: SelectionHandle?
    @State private var isAutoFollowEnabled = true

    init(runtime: AppRuntime = .shared) {
        _runtime = ObservedObject(wrappedValue: runtime)
        _viewModel = ObservedObject(wrappedValue: runtime.fileViewModel)
        _realtime = ObservedObject(wrappedValue: runtime.realtimeViewModel)
        _memoryPressure = ObservedObject(wrappedValue: runtime.memoryPressure)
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
        .tint(accent)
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
        .onAppear { runtime.installApplicationServices() }
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: fileImporterPurpose == .media ? [.audio, .movie] : [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case let .success(urls):
                guard let url = urls.first else { return }
                if fileImporterPurpose == .media {
                    _ = importMedia(url)
                } else {
                    viewModel.exportTranscript(to: url)
                }
            case let .failure(error):
                viewModel.errorMessage = error.localizedDescription
            }
        }
        .onChange(of: playback.currentTimeSeconds) { _, seconds in
            viewModel.updateActiveSegment(at: seconds)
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
            SettingsWorkspaceView(shortcuts: runtime.shortcuts)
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
                    .tint(accent)
                    .foregroundStyle(Color.black.opacity(0.82))
            }

            glassCard {
                VStack(spacing: 10) {
                    HStack {
                        Text("转录范围").font(.headline)
                        Spacer()
                        TextField("开始", text: $viewModel.selectionStart).frame(width: 112)
                        Image(systemName: "arrow.right")
                        TextField("结束", text: $viewModel.selectionEnd).frame(width: 112)
                    }
                    waveform
                    HStack {
                        Text("默认处理完整文件")
                        Spacer()
                        Text(viewModel.mediaDurationSeconds > 0 ? "已读取文件时长" : "导入后读取时长")
                    }
                    .font(.caption2).foregroundStyle(.secondary)
                }
            }

            glassCard {
                transcriptResults
            }

            playerBar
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
                    Text("可编辑转录 · 点击时间跳转播放").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if !isAutoFollowEnabled {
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
                    Toggle("显示时间戳", isOn: $showTimestamps).toggleStyle(.switch).controlSize(.small)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                Divider()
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
        }
    }

    private var waveform: some View {
        GeometryReader { geometry in
            let duration = max(viewModel.mediaDurationSeconds, 0.001)
            let startFraction = min(max(viewModel.parsedSelectionStart / duration, 0), 1)
            let endFraction = min(max(viewModel.parsedSelectionEnd / duration, 0), 1)
            let startX = geometry.size.width * startFraction
            let endX = geometry.size.width * endFraction
            ZStack {
                Canvas { context, size in
                    let mid = size.height / 2
                    let samples = viewModel.waveformSamples
                    if samples.isEmpty {
                        var center = Path()
                        center.move(to: CGPoint(x: 0, y: mid))
                        center.addLine(to: CGPoint(x: size.width, y: mid))
                        context.stroke(center, with: .color(.secondary.opacity(0.45)), lineWidth: 1)
                    } else {
                        var bars = Path()
                        for (index, sample) in samples.enumerated() {
                            let x = size.width * CGFloat(index) / CGFloat(max(samples.count - 1, 1))
                            let amplitude = max(1, CGFloat(sample) * (mid - 4))
                            bars.move(to: CGPoint(x: x, y: mid - amplitude))
                            bars.addLine(to: CGPoint(x: x, y: mid + amplitude))
                        }
                        context.stroke(bars, with: .color(accent.opacity(0.85)), lineWidth: 1.5)
                    }
                    context.fill(
                        Path(CGRect(x: 0, y: 0, width: startX, height: size.height)),
                        with: .color(.black.opacity(0.24))
                    )
                    context.fill(
                        Path(CGRect(x: endX, y: 0, width: max(0, size.width - endX), height: size.height)),
                        with: .color(.black.opacity(0.24))
                    )
                    for x in [startX, endX] {
                        var handle = Path()
                        handle.move(to: CGPoint(x: x, y: 0))
                        handle.addLine(to: CGPoint(x: x, y: size.height))
                        context.stroke(handle, with: .color(accent), lineWidth: 3)
                    }
                }
                if viewModel.waveformSamples.isEmpty {
                    Text(viewModel.waveformState)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let x = min(max(value.location.x, 0), geometry.size.width)
                        if draggingSelectionHandle == nil {
                            draggingSelectionHandle = abs(x - startX) <= abs(x - endX) ? .start : .end
                        }
                        let seconds = Double(x / max(geometry.size.width, 1)) * duration
                        if draggingSelectionHandle == .start {
                            viewModel.setSelectionStart(seconds: seconds)
                        } else {
                            viewModel.setSelectionEnd(seconds: seconds)
                        }
                    }
                    .onEnded { _ in draggingSelectionHandle = nil }
            )
        }
        .frame(height: 64)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.45), in: .rect(cornerRadius: 12))
        .accessibilityLabel("转录范围波形")
        .accessibilityHint("拖动左右边界调整转录开始和结束时间")
    }

    private func transcriptRow(segment: TranscriptSegment) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if showTimestamps {
                Button {
                    playback.play(from: segment.startSeconds)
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

    private var playerBar: some View {
        glassCard {
            HStack(spacing: 8) {
                Button("段首", systemImage: "backward.end") {
                    playback.playSegmentStart(viewModel.activeSegment, fallback: viewModel.parsedSelectionStart)
                }
                Button("后退 5 秒", systemImage: "gobackward.5") { playback.skip(seconds: -5) }
                Button(
                    playback.isPlaying ? "暂停" : "播放",
                    systemImage: playback.isPlaying ? "pause.fill" : "play.fill"
                ) {
                    playback.togglePlayback()
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
                .foregroundStyle(Color.black.opacity(0.82))
                Button("前进 5 秒", systemImage: "goforward.5") { playback.skip(seconds: 5) }
                Slider(
                    value: Binding(
                        get: { playback.currentTimeSeconds },
                        set: { playback.seek(to: $0) }
                    ),
                    in: 0...max(playbackDuration, 0.001)
                )
                Text("\(AppViewModel.formatTimestamp(playback.currentTimeSeconds, precision: displayPrecision)) / \(AppViewModel.formatTimestamp(playbackDuration, precision: displayPrecision))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .layoutPriority(2)
                Button("段尾", systemImage: "forward.end") {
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
    }

    private var inspector: some View {
        ScrollView {
            VStack(spacing: 10) {
                inspectorCard("转录任务", value: viewModel.taskState) {
                    if viewModel.isWorking && viewModel.progress == 0 {
                        ProgressView()
                    } else {
                        ProgressView(value: viewModel.progress)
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
                            ProgressView().controlSize(.small)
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
                    Picker("格式", selection: $viewModel.exportFormat) {
                        Text("全部可用格式").tag("all")
                        Text("TXT").tag("txt")
                        Text("TXT + 时间").tag("txt_timed")
                        Text("TSV · 字词时间").tag("tsv")
                            .disabled(viewModel.words.isEmpty)
                        Text("JSON").tag("json")
                        Text("SRT").tag("srt")
                        Text("VTT").tag("vtt")
                    }
                    .pickerStyle(.menu)
                    Picker("时间轴", selection: $viewModel.exportTimeline) {
                        Text("保留原文件时间").tag("source")
                        Text("选区从 00:00 开始").tag("selection")
                    }
                    if viewModel.words.isEmpty {
                        Text("未对齐时导出 TXT、JSON、SRT、VTT；TSV 不会伪造字词时间。")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Button("选择目录并导出", systemImage: "square.and.arrow.up") {
                        fileImporterPurpose = .exportDirectory
                        showingFileImporter = true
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

    private func presentMediaImporter() {
        fileImporterPurpose = .media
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
