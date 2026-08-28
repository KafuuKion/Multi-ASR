import SwiftUI
import UniformTypeIdentifiers

private let accent = Color(red: 53 / 255, green: 199 / 255, blue: 195 / 255)

struct TranscriptSegment: Identifiable {
    let id = UUID()
    let start: String
    let end: String
    var text: String
    let language: String
    var isActive = false
}

struct ContentView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var importedURL: URL?
    @State private var showingImporter = false
    @State private var selectionStart = "00:00:00.000"
    @State private var selectionEnd = "00:00:00.000"
    @State private var playbackRate = 1.0
    @State private var showTimestamps = true
    @State private var segments = [
        TranscriptSegment(start: "00:00.00", end: "00:08.42", text: "导入文件后，已完成的转录段会按顺序显示在这里。", language: "示例", isActive: true),
        TranscriptSegment(start: "00:08.42", end: "00:16.20", text: "点击时间可跳转播放，点击正文可直接编辑。", language: "示例"),
    ]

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
                importedURL = url
                selectionStart = "00:00:00.000"
                selectionEnd = "读取时长中"
            }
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
                    Text(importedURL?.lastPathComponent ?? "尚未导入文件").font(.title2.bold())
                    Text(importedURL == nil ? "支持本地音频和含音轨视频" : "原文件保持不变")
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
                        TextField("开始", text: $selectionStart).frame(width: 112)
                        Image(systemName: "arrow.right")
                        TextField("结束", text: $selectionEnd).frame(width: 112)
                    }
                    waveform
                    HStack {
                        Text("默认处理完整文件")
                        Spacer()
                        Text("拖动选区将在接入波形数据后启用")
                    }
                    .font(.caption2).foregroundStyle(.secondary)
                }
            }

            glassCard {
                VStack(spacing: 0) {
                    HStack {
                        Text("可编辑转录 · 点击时间跳转播放").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Toggle("显示时间戳", isOn: $showTimestamps).toggleStyle(.switch).controlSize(.small)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    Divider()
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach($segments) { $segment in
                                transcriptRow(segment: $segment)
                            }
                        }
                        .padding(8)
                    }
                }
            }

            player
        }
        .padding(18)
    }

    private var waveform: some View {
        GeometryReader { geometry in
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

    private func transcriptRow(segment: Binding<TranscriptSegment>) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if showTimestamps {
                Button {
                } label: {
                    VStack(alignment: .leading) {
                        Text(segment.wrappedValue.start).foregroundStyle(accent).bold()
                        Text(segment.wrappedValue.end).foregroundStyle(.secondary)
                    }
                    .font(.caption2.monospacedDigit())
                }
                .buttonStyle(.plain)
                .help("从该段开始播放")
            }
            TextField("转录文字", text: segment.text, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(2...6)
            Text(segment.wrappedValue.language)
                .font(.caption2.bold()).foregroundStyle(accent)
        }
        .padding(10)
        .background(segment.wrappedValue.isActive ? accent.opacity(0.14) : .clear, in: .rect(cornerRadius: 12))
        .overlay(alignment: .leading) {
            if segment.wrappedValue.isActive { RoundedRectangle(cornerRadius: 2).fill(accent).frame(width: 3).padding(.vertical, 5) }
        }
    }

    private var player: some View {
        glassCard {
            HStack(spacing: 8) {
                Button("段首", systemImage: "backward.end") {}
                Button("后退 5 秒", systemImage: "gobackward.5") {}
                Button("播放", systemImage: "play.fill") {}.buttonStyle(.glassProminent)
                Button("前进 5 秒", systemImage: "goforward.5") {}
                Slider(value: .constant(0.0), in: 0...1)
                Text("00:00.000 / 00:00.000").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Button("段尾", systemImage: "forward.end") {}
                Picker("倍速", selection: $playbackRate) {
                    ForEach([0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { Text("\($0, specifier: "%.2f")×") }
                }
                .labelsHidden().frame(width: 84)
            }
        }
    }

    private var inspector: some View {
        ScrollView {
            VStack(spacing: 10) {
                inspectorCard("转录任务", value: importedURL == nil ? "等待文件" : "准备就绪") {
                    ProgressView(value: 0)
                    Text("播放与转录分别控制").font(.caption).foregroundStyle(.secondary)
                    Button("开始转录", systemImage: "text.badge.plus") {}.disabled(importedURL == nil)
                }
                inspectorCard("识别模型", value: "内存正常") {
                    Picker("模型", selection: .constant("qwen3-asr-0.6b-fp16")) {
                        Text("自动 · Qwen3-ASR-0.6B · FP16").tag("qwen3-asr-0.6b-fp16")
                    }
                    Text("始终显示当前实际模型；对齐时先卸载 ASR。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                inspectorCard("时间戳", value: "字词级") {
                    Toggle("结果中显示", isOn: $showTimestamps)
                    Picker("显示精度", selection: .constant("10ms")) { Text("10 毫秒").tag("10ms") }
                    Text("显示位数不代表真实对齐准确度。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                inspectorCard("导出", value: "当前编辑版本") {
                    HStack { ForEach(["TXT", "TSV", "JSON", "SRT", "VTT"], id: \.self) { Text($0).font(.caption2.bold()).padding(5).background(accent.opacity(0.12), in: .rect(cornerRadius: 6)) } }
                    Picker("时间轴", selection: .constant("source")) { Text("保留原文件时间").tag("source") }
                    Button("导出所选格式", systemImage: "square.and.arrow.up") {}
                }
                inspectorCard("版本历史", value: "已自动保存") {
                    Label("当前版本", systemImage: "circle.fill").foregroundStyle(accent)
                    Text("历史将在 SQLite 数据层接入后显示。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(14)
        }
    }

    private func inspectorCard<Content: View>(_ title: String, value: String, @ViewBuilder content: () -> Content) -> some View {
        glassCard {
            VStack(alignment: .leading, spacing: 9) {
                HStack { Text(title).font(.caption.bold()); Spacer(); Text(value).font(.caption2).foregroundStyle(.secondary) }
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
