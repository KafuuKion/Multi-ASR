import SwiftUI
import UniformTypeIdentifiers

private let accent = Color(red: 53 / 255, green: 199 / 255, blue: 195 / 255)

struct ContentView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @StateObject private var viewModel = AppViewModel()
    @StateObject private var playback = PlaybackController()
    @State private var showingImporter = false
    @State private var showingExportDirectory = false
    @State private var showTimestamps = true
    @State private var isAutoFollowEnabled = true

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 176, ideal: 190, max: 220)
        } content: {
            workspace
                .navigationSplitViewColumnWidth(min: 580, ideal: 760)
        } detail: {
            inspector
                .navigationSplitViewColumnWidth(min: 270, ideal: 300, max: 340)
        }
        .tint(accent)
        .background {
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                Circle().fill(accent.opacity(0.16)).frame(width: 520).blur(radius: 90).offset(x: 420, y: -300)
                Circle().fill(Color.pink.opacity(0.09)).frame(width: 500).blur(radius: 100).offset(x: -480, y: 360)
            }
            .ignoresSafeArea()
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.audio, .movie],
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result, let url = urls.first {
                playback.load(url)
                viewModel.importFile(url)
                isAutoFollowEnabled = true
            } else if case let .failure(error) = result {
                viewModel.errorMessage = error.localizedDescription
            }
        }
        .fileImporter(
            isPresented: $showingExportDirectory,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result, let directory = urls.first {
                viewModel.exportTranscript(to: directory)
            } else if case let .failure(error) = result {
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
            Label("文件转录", systemImage: "doc.text.waveform").listItemTint(accent)
            Label("实时转录", systemImage: "waveform.badge.mic").foregroundStyle(.secondary)
            Label("历史记录", systemImage: "clock.arrow.circlepath").foregroundStyle(.secondary)
            Label("模型管理", systemImage: "shippingbox").foregroundStyle(.secondary)
            Spacer(minLength: 24)
            Label("设置", systemImage: "gearshape").foregroundStyle(.secondary)
        }
        .navigationTitle("Multi-ASR")
        .safeAreaInset(edge: .bottom) {
            Label("文件仅在本机处理", systemImage: "checkmark.shield")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding()
        }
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
                Button("导入文件", systemImage: "plus") { showingImporter = true }
                    .buttonStyle(.glassProminent)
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
        GeometryReader { _ in
            Canvas { context, size in
                let mid = size.height / 2
                var path = Path()
                for index in 0..<80 {
                    let x = size.width * CGFloat(index) / 79
                    let amplitude = CGFloat((index * 37) % 19 + 5)
                    path.move(to: CGPoint(x: x, y: mid - amplitude))
                    path.addLine(to: CGPoint(x: x, y: mid + amplitude))
                }
                context.stroke(path, with: .color(accent.opacity(0.75)), lineWidth: 2)
            }
        }
        .frame(height: 64)
        .background(.black.opacity(0.06), in: .rect(cornerRadius: 14))
        .overlay(alignment: .center) { Rectangle().fill(accent.opacity(0.08)).padding(.horizontal, 70) }
    }

    private func transcriptRow(segment: TranscriptSegment) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if showTimestamps {
                Button {
                    playback.play(from: segment.startSeconds)
                } label: {
                    VStack(alignment: .leading) {
                        Text(AppViewModel.formatTimestamp(segment.startSeconds)).foregroundStyle(accent).bold()
                        Text(AppViewModel.formatTimestamp(segment.endSeconds)).foregroundStyle(.secondary)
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
                .buttonStyle(.glassProminent)
                Button("前进 5 秒", systemImage: "goforward.5") { playback.skip(seconds: 5) }
                Slider(
                    value: Binding(
                        get: { playback.currentTimeSeconds },
                        set: { playback.seek(to: $0) }
                    ),
                    in: 0...max(playbackDuration, 0.001)
                )
                Text("\(AppViewModel.formatTimestamp(playback.currentTimeSeconds)) / \(AppViewModel.formatTimestamp(playbackDuration))")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Button("段尾", systemImage: "forward.end") {
                    playback.playSegmentTail(
                        viewModel.activeSegment,
                        fallbackStart: viewModel.parsedSelectionStart,
                        fallbackEnd: viewModel.parsedSelectionEnd
                    )
                }
                Picker("倍速", selection: $playback.playbackRate) {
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
                    ProgressView(value: viewModel.progress)
                    Text(viewModel.isWorking ? "结果会在后端返回段落时加入工作区" : "播放与转录分别控制")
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
                    Text("始终显示当前实际模型；对齐时使用独立进程。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                inspectorCard("时间戳", value: viewModel.alignmentState) {
                    Toggle("结果中显示", isOn: $showTimestamps)
                    Picker("显示精度", selection: .constant("1ms")) { Text("1 毫秒").tag("1ms") }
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
                    HStack {
                        ForEach(["TXT", "TSV", "JSON", "SRT", "VTT"], id: \.self) { format in
                            Text(format).font(.caption2.bold()).padding(5)
                                .background(accent.opacity(0.12), in: .rect(cornerRadius: 6))
                                .opacity(format == "TSV" && viewModel.words.isEmpty ? 0.4 : 1)
                        }
                    }
                    Picker("时间轴", selection: $viewModel.exportTimeline) {
                        Text("保留原文件时间").tag("source")
                        Text("选区从 00:00 开始").tag("selection")
                    }
                    if viewModel.words.isEmpty {
                        Text("未对齐时导出 TXT、JSON、SRT、VTT；TSV 不会伪造字词时间。")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Button("选择目录并导出", systemImage: "square.and.arrow.up") {
                        showingExportDirectory = true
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
            .background(reduceTransparency ? AnyShapeStyle(Color(nsColor: .controlBackgroundColor)) : AnyShapeStyle(.clear))
            .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }
}
