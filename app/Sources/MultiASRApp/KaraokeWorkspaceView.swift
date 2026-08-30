import AppKit
import AVKit
import SwiftUI
import UniformTypeIdentifiers

struct KaraokeWorkspaceView: View {
    @ObservedObject var karaoke: KaraokeViewModel
    @ObservedObject var fileViewModel: AppViewModel
    @ObservedObject var playback: PlaybackController
    let accent: Color

    @State private var showingLyricsImporter = false
    @State private var unitLevel = KaraokeUnitLevel.word

    var body: some View {
        VStack(spacing: 12) {
            toolbar
            if karaoke.project.lines.isEmpty {
                emptyState
            } else {
                HSplitView {
                    VSplitView {
                        preview
                            .frame(minHeight: 270)
                        editor
                            .frame(minHeight: 310)
                    }
                    .background(SplitViewAutosaveConfigurator(name: "MultiASR.Karaoke.PreviewEditor"))
                    inspector
                        .frame(minWidth: 280, idealWidth: 310, maxWidth: 360)
                }
                .background(SplitViewAutosaveConfigurator(name: "MultiASR.Karaoke.Inspector"))
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .fileImporter(
            isPresented: $showingLyricsImporter,
            allowedContentTypes: [.plainText, .json, .data],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case let .success(urls):
                if let url = urls.first { karaoke.importLyrics(from: url) }
            case let .failure(error):
                fileViewModel.errorMessage = error.localizedDescription
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("歌词打轴").font(.title2.bold())
                Text(fileViewModel.importedURL?.lastPathComponent ?? "尚未打开媒体")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            workflowStep("1 歌词", active: karaoke.project.lines.isEmpty)
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            workflowStep("2 打轴", active: !karaoke.project.lines.isEmpty)
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            workflowStep("3 样式", active: false)
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            workflowStep("4 导出", active: karaoke.isOutputting)
            Spacer()
            Button("从当前转录生成", systemImage: "text.badge.plus") {
                karaoke.generateFromTranscript()
            }
            .disabled(fileViewModel.segments.isEmpty)
            Button("导入歌词", systemImage: "doc.badge.plus") {
                showingLyricsImporter = true
            }
            Menu("导出 / 成片", systemImage: "square.and.arrow.up") {
                Button("导出 ASS 字幕…") { presentSubtitlePanel(format: "ass") }
                Button("导出增强 LRC…") { presentSubtitlePanel(format: "lrc") }
                Button("导出歌词 JSON…") { presentSubtitlePanel(format: "json") }
                Divider()
                Button("生成 MP4 / MOV…") { presentVideoPanel() }
                    .disabled(!hasVideoMedia || karaoke.project.lines.isEmpty)
            }
            .buttonStyle(.borderedProminent)
            .tint(accent)
            .disabled(karaoke.project.lines.isEmpty || karaoke.isOutputting)
        }
    }

    private func workflowStep(_ title: String, active: Bool) -> some View {
        Text(title)
            .font(.caption.bold())
            .foregroundStyle(active ? accent : .secondary)
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("准备歌词", systemImage: "music.note.list")
        } description: {
            Text(
                fileViewModel.importedURL == nil
                    ? "先在「文件转录」中用统一导入入口打开媒体或工程；也可以先导入歌词，打开媒体后再打轴。"
                    : "从当前转录生成歌词，或导入 TXT、LRC、ASS、歌词 JSON。"
            )
        } actions: {
            HStack {
                Button("从当前转录生成") { karaoke.generateFromTranscript() }
                    .buttonStyle(.borderedProminent).tint(accent)
                    .disabled(fileViewModel.segments.isEmpty)
                Button("导入歌词") { showingLyricsImporter = true }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .karaokeCard()
    }

    private var preview: some View {
        ZStack {
            if hasVideoMedia {
                KaraokeVideoSurface(player: playback.previewPlayer)
                    .background(Color.black)
            } else {
                LinearGradient(
                    colors: [Color(nsColor: .controlBackgroundColor), Color.black.opacity(0.65)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
            if karaoke.project.preview.showsSafeArea {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.white.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [7, 5]))
                    .padding(28)
                    .allowsHitTesting(false)
            }
            previewLyrics
                .padding(.horizontal, 42)
                .padding(.vertical, CGFloat(max(karaoke.project.style.marginVertical, 16)))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: previewAlignment)
                .allowsHitTesting(false)
            VStack {
                HStack {
                    Text("画面与ワイプ预览")
                        .font(.caption.bold())
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(.black.opacity(0.55), in: .capsule)
                    Spacer()
                    Text(AppViewModel.formatTimestamp(playback.currentTimeSeconds))
                        .font(.system(size: 11, design: .monospaced))
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(.black.opacity(0.55), in: .capsule)
                }
                Spacer()
            }
            .foregroundStyle(.white)
            .padding(12)
        }
        .clipShape(.rect(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).stroke(Color(nsColor: .separatorColor)) }
    }

    @ViewBuilder
    private var previewLyrics: some View {
        if let line = karaoke.line(at: playback.currentTimeSeconds) ?? karaoke.selectedLine {
            let units = karaoke.project.units(for: line.id)
            let singer = karaoke.project.singers.first(where: { $0.id == line.singerID })
                ?? karaoke.project.singers.first
            VStack(spacing: 8) {
                if karaoke.project.preview.showsRuby {
                    let ruby = units.map(\.ruby).filter { !$0.isEmpty }.joined(separator: "　")
                    if !ruby.isEmpty {
                        Text(ruby)
                            .font(.system(size: max(11, karaoke.project.style.fontSize * 0.38), weight: .semibold))
                    }
                }
                KaraokeWipeText(
                    text: line.text,
                    progress: karaoke.wipeProgress(for: line, at: playback.currentTimeSeconds),
                    baseColor: Color(karaokeHex: singer?.baseColorHex ?? "#F5F7F8"),
                    wipeColor: Color(karaokeHex: singer?.wipeColorHex ?? "#35C7C3"),
                    fontName: karaoke.project.style.fontName,
                    fontSize: karaoke.project.style.fontSize,
                    isBold: karaoke.project.style.isBold,
                    outlineWidth: karaoke.project.style.outlineWidth,
                    shadowDepth: karaoke.project.style.shadowDepth
                )
                if karaoke.project.preview.showsRomanization {
                    let romanization = units.map(\.romanization).filter { !$0.isEmpty }.joined(separator: " ")
                    if !romanization.isEmpty {
                        Text(romanization).font(.caption.bold())
                    }
                }
                if let next = nextLine(after: line.id) {
                    Text(next.text)
                        .font(.system(size: max(14, karaoke.project.style.fontSize * 0.55), weight: .semibold))
                        .foregroundStyle(.white.opacity(0.62))
                        .shadow(color: .black, radius: 2)
                        .padding(.top, 8)
                }
            }
        } else {
            Text("播放到有时间的歌词行以预览ワイプ")
                .font(.headline).foregroundStyle(.white.opacity(0.72))
        }
    }

    private var editor: some View {
        VStack(spacing: 0) {
            playerBar
            Divider()
            HSplitView {
                lineList.frame(minWidth: 400)
                unitTimeline.frame(minWidth: 340)
            }
            .background(SplitViewAutosaveConfigurator(name: "MultiASR.Karaoke.LineUnits"))
        }
        .karaokeCard(padding: 0)
    }

    private var playerBar: some View {
        HStack(spacing: 8) {
            Button("后退 5 秒", systemImage: "gobackward.5") { playback.skip(seconds: -5) }
                .labelStyle(.iconOnly).help("后退 5 秒")
            Button(playback.isPlaying ? "暂停" : "播放", systemImage: playback.isPlaying ? "pause.fill" : "play.fill") {
                playback.togglePlayback()
            }
            .buttonStyle(.borderedProminent).tint(accent)
            Button("前进 5 秒", systemImage: "goforward.5") { playback.skip(seconds: 5) }
                .labelStyle(.iconOnly).help("前进 5 秒")
            if let line = karaoke.selectedLine {
                Button("行开始取播放头") {
                    let end = max(line.boundary.endSeconds ?? playback.currentTimeSeconds, playback.currentTimeSeconds)
                    karaoke.updateLineBoundary(id: line.id, start: playback.currentTimeSeconds, end: end)
                }
                Button("行结束取播放头") {
                    let start = min(line.boundary.startSeconds ?? playback.currentTimeSeconds, playback.currentTimeSeconds)
                    karaoke.updateLineBoundary(id: line.id, start: start, end: playback.currentTimeSeconds)
                }
            }
            Spacer()
            Text("\(AppViewModel.formatTimestamp(playback.currentTimeSeconds)) / \(AppViewModel.formatTimestamp(playback.durationSeconds))")
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
        }
        .padding(10)
        .disabled(fileViewModel.importedURL == nil)
    }

    private var lineList: some View {
        VStack(spacing: 0) {
            HStack {
                Text("歌词行").font(.headline)
                Spacer()
                Button("新增", systemImage: "plus") { karaoke.addLine(after: karaoke.selectedLineID) }
                Button("拆为两行", systemImage: "rectangle.split.1x2") {
                    if let id = karaoke.selectedLineID { karaoke.splitLineAtMiddle(id) }
                }
                .disabled(karaoke.selectedLineID == nil)
                Button("与下一行合并", systemImage: "arrow.triangle.merge") {
                    if let id = karaoke.selectedLineID { karaoke.mergeLineWithNext(id) }
                }
                .disabled(karaoke.selectedLineID == nil)
            }
            .padding(10)
            Divider()
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(karaoke.project.lines) { line in
                        KaraokeLineRow(
                            line: line,
                            isSelected: karaoke.selectedLineID == line.id,
                            accent: accent,
                            onSelect: {
                                karaoke.selectLine(line.id)
                                if let start = line.boundary.startSeconds { playback.seek(to: start) }
                            },
                            onTextChange: { karaoke.updateLineText(id: line.id, text: $0) },
                            onBoundaryChange: { start, end in
                                karaoke.updateLineBoundary(id: line.id, start: start, end: end)
                            },
                            onDelete: { karaoke.deleteLine(line.id) }
                        )
                    }
                }
                .padding(8)
            }
        }
    }

    @ViewBuilder
    private var unitTimeline: some View {
        VStack(spacing: 0) {
            HStack {
                Text("演唱单元").font(.headline)
                Picker("层级", selection: $unitLevel) {
                    ForEach(KaraokeUnitLevel.allCases) { level in Text(level.label).tag(level) }
                }
                .labelsHidden().frame(width: 90)
                Spacer()
                Button("重新生成", systemImage: "square.split.2x1") {
                    if let lineID = karaoke.selectedLineID {
                        karaoke.regenerateUnits(lineID: lineID, level: unitLevel)
                    }
                }
                .disabled(karaoke.selectedLineID == nil)
            }
            .padding(10)
            Divider()
            if let lineID = karaoke.selectedLineID {
                let units = karaoke.project.units(for: lineID)
                if units.isEmpty {
                    ContentUnavailableView(
                        "尚无演唱单元",
                        systemImage: "character.cursor.ibeam",
                        description: Text("从真实字词时间生成，或按词/音节创建待确认草稿。")
                    )
                } else {
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(units) { unit in
                                Button {
                                    karaoke.selectedUnitID = unit.id
                                    if let start = unit.boundary.startSeconds { playback.seek(to: start) }
                                } label: {
                                    VStack(spacing: 5) {
                                        Text(unit.text).font(.headline)
                                        Text(timingLabel(unit.boundary))
                                            .font(.system(size: 10, design: .monospaced))
                                        Text(stateLabel(unit.boundary.state))
                                            .font(.caption2.bold())
                                    }
                                    .padding(10)
                                    .frame(minWidth: 82, minHeight: 82)
                                    .background(
                                        karaoke.selectedUnitID == unit.id ? accent.opacity(0.20) : Color(nsColor: .controlBackgroundColor),
                                        in: .rect(cornerRadius: 10)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(10)
                    }
                }
            } else {
                ContentUnavailableView("选择歌词行", systemImage: "cursorarrow.click")
            }
        }
    }

    private var inspector: some View {
        ScrollView {
            VStack(spacing: 12) {
                unitInspector
                singerInspector
                styleInspector
                previewInspector
                revisionInspector
                outputInspector
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private var unitInspector: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("ルビ与演唱单元").font(.headline)
            if let unit = karaoke.selectedUnit {
                TextField("文字", text: Binding(
                    get: { karaoke.selectedUnit?.text ?? "" },
                    set: { karaoke.updateUnit(id: unit.id, text: $0) }
                ))
                TextField("ルビ", text: Binding(
                    get: { karaoke.selectedUnit?.ruby ?? "" },
                    set: { karaoke.updateUnit(id: unit.id, ruby: $0) }
                ))
                TextField("罗马字", text: Binding(
                    get: { karaoke.selectedUnit?.romanization ?? "" },
                    set: { karaoke.updateUnit(id: unit.id, romanization: $0) }
                ))
                BoundaryTimestampEditor(
                    startSeconds: unit.boundary.startSeconds,
                    endSeconds: unit.boundary.endSeconds,
                    placeholder: "尚未确认单元时间"
                ) { start, end in
                    karaoke.updateUnitBoundary(id: unit.id, start: start, end: end)
                }
                HStack {
                    Button("开始取播放头") {
                        let end = max(unit.boundary.endSeconds ?? playback.currentTimeSeconds, playback.currentTimeSeconds)
                        karaoke.updateUnitBoundary(id: unit.id, start: playback.currentTimeSeconds, end: end)
                    }
                    Button("结束取播放头") {
                        let start = min(unit.boundary.startSeconds ?? playback.currentTimeSeconds, playback.currentTimeSeconds)
                        karaoke.updateUnitBoundary(id: unit.id, start: start, end: playback.currentTimeSeconds)
                    }
                }
                .controlSize(.small)
            } else {
                Text("选择一个演唱单元后编辑读音和边界。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .karaokeCard()
    }

    @ViewBuilder
    private var singerInspector: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("歌手角色").font(.headline)
                Spacer()
                Button("新增", systemImage: "plus") { karaoke.addSinger() }.labelStyle(.iconOnly)
            }
            if let line = karaoke.selectedLine {
                Picker("当前行", selection: Binding(
                    get: { karaoke.selectedLine?.singerID ?? line.singerID },
                    set: { karaoke.setSinger(lineID: line.id, singerID: $0) }
                )) {
                    ForEach(karaoke.project.singers) { singer in Text(singer.name).tag(singer.id) }
                }
            }
            ForEach(karaoke.project.singers) { singer in
                VStack(spacing: 6) {
                    HStack {
                        Text(singer.name).font(.caption.bold())
                        Spacer()
                        if singer.id != KaraokeSinger.defaultSinger.id {
                            Button(role: .destructive) { karaoke.removeSinger(singer.id) } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.plain).help("删除歌手角色")
                        }
                    }
                    TextField("名称", text: Binding(
                        get: { karaoke.project.singers.first(where: { $0.id == singer.id })?.name ?? singer.name },
                        set: { karaoke.updateSinger(id: singer.id, name: $0) }
                    ))
                    HStack {
                        Circle().fill(Color(karaokeHex: singer.baseColorHex)).frame(width: 14, height: 14)
                        TextField("未唱颜色", text: Binding(
                            get: { karaoke.project.singers.first(where: { $0.id == singer.id })?.baseColorHex ?? singer.baseColorHex },
                            set: { karaoke.updateSinger(id: singer.id, base: $0) }
                        ))
                        Circle().fill(Color(karaokeHex: singer.wipeColorHex)).frame(width: 14, height: 14)
                        TextField("已唱颜色", text: Binding(
                            get: { karaoke.project.singers.first(where: { $0.id == singer.id })?.wipeColorHex ?? singer.wipeColorHex },
                            set: { karaoke.updateSinger(id: singer.id, wipe: $0) }
                        ))
                    }
                }
            }
        }
        .karaokeCard()
    }

    private var styleInspector: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("字幕样式").font(.headline)
            TextField("字体名称", text: Binding(
                get: { karaoke.project.style.fontName },
                set: { value in karaoke.updateStyle { $0.fontName = value } }
            ))
            Stepper(
                "字号 \(karaoke.project.style.fontSize, specifier: "%.0f") pt",
                value: Binding(
                    get: { karaoke.project.style.fontSize },
                    set: { value in karaoke.updateStyle { $0.fontSize = value } }
                ),
                in: 16...96
            )
            Toggle("粗体", isOn: Binding(
                get: { karaoke.project.style.isBold },
                set: { value in karaoke.updateStyle { $0.isBold = value } }
            ))
            Stepper(
                "描边 \(karaoke.project.style.outlineWidth, specifier: "%.1f")",
                value: Binding(
                    get: { karaoke.project.style.outlineWidth },
                    set: { value in karaoke.updateStyle { $0.outlineWidth = value } }
                ),
                in: 0...8,
                step: 0.5
            )
            Stepper(
                "阴影 \(karaoke.project.style.shadowDepth, specifier: "%.1f")",
                value: Binding(
                    get: { karaoke.project.style.shadowDepth },
                    set: { value in karaoke.updateStyle { $0.shadowDepth = value } }
                ),
                in: 0...8,
                step: 0.5
            )
            Picker("位置", selection: Binding(
                get: { karaoke.project.style.verticalPosition },
                set: { value in karaoke.updateStyle { $0.verticalPosition = value } }
            )) {
                ForEach(KaraokeVerticalPosition.allCases) { position in
                    Text(position.label).tag(position)
                }
            }
            Stepper(
                "垂直边距 \(karaoke.project.style.marginVertical)",
                value: Binding(
                    get: { karaoke.project.style.marginVertical },
                    set: { value in karaoke.updateStyle { $0.marginVertical = value } }
                ),
                in: 0...300,
                step: 5
            )
        }
        .karaokeCard()
    }

    private var previewInspector: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("预览").font(.headline)
            Toggle("显示ルビ", isOn: Binding(
                get: { karaoke.project.preview.showsRuby },
                set: { value in karaoke.updatePreview { $0.showsRuby = value } }
            ))
            Toggle("显示罗马字", isOn: Binding(
                get: { karaoke.project.preview.showsRomanization },
                set: { value in karaoke.updatePreview { $0.showsRomanization = value } }
            ))
            Toggle("显示安全区", isOn: Binding(
                get: { karaoke.project.preview.showsSafeArea },
                set: { value in karaoke.updatePreview { $0.showsSafeArea = value } }
            ))
        }
        .karaokeCard()
    }

    private var revisionInspector: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("歌词版本").font(.headline)
                Spacer()
                Text(karaoke.saveState).font(.caption).foregroundStyle(.secondary)
            }
            if karaoke.revisions.isEmpty {
                Text("停止修改 2 秒后形成版本。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(karaoke.revisions.prefix(6)) { revision in
                    Button {
                        karaoke.restore(revision)
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(revision.reason).font(.caption.bold())
                                Text(revision.createdAt.formatted(date: .omitted, time: .standard))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("\(revision.lineCount) 行").font(.caption2)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .karaokeCard()
    }

    private var outputInspector: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("输出").font(.headline)
                Spacer()
                Text(karaoke.outputState).font(.caption).foregroundStyle(.secondary)
            }
            if karaoke.isOutputting {
                HStack {
                    ProgressView()
                    Button("取消输出", systemImage: "stop.circle") { karaoke.cancelOutput() }
                }
            }
            if !hasVideoMedia {
                Label("当前媒体没有可用于成片的视频画面；仍可导出字幕。", systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .karaokeCard()
    }

    private var previewAlignment: Alignment {
        switch karaoke.project.style.verticalPosition {
        case .top: .top
        case .center: .center
        case .bottom: .bottom
        }
    }

    private var hasVideoMedia: Bool {
        guard let url = fileViewModel.importedURL else { return false }
        if let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType {
            return type.conforms(to: .movie)
        }
        return UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true
    }

    private func nextLine(after id: String) -> KaraokeLine? {
        guard let index = karaoke.project.lines.firstIndex(where: { $0.id == id }),
              index + 1 < karaoke.project.lines.count else { return nil }
        return karaoke.project.lines[index + 1]
    }

    private func timingLabel(_ boundary: ProjectTextBoundary) -> String {
        guard let start = boundary.startSeconds, let end = boundary.endSeconds else { return "无时间" }
        return "\(AppViewModel.formatTimestamp(start))–\(AppViewModel.formatTimestamp(end))"
    }

    private func stateLabel(_ state: TranscriptTimingState) -> String {
        switch state {
        case .aligned: "已对齐"
        case .manual: "手动"
        case .stale: "需重做"
        case .unresolved: "待确认"
        }
    }

    private func presentSubtitlePanel(format: String) {
        let panel = NSSavePanel()
        panel.title = "导出歌词字幕"
        panel.prompt = "导出"
        panel.allowedContentTypes = [UTType(filenameExtension: format) ?? .data]
        panel.nameFieldStringValue = "\(outputBaseName).\(format)"
        guard let window = NSApp.keyWindow else { return }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            karaoke.export(to: url, format: format, overwrite: FileManager.default.fileExists(atPath: url.path))
        }
    }

    private func presentVideoPanel() {
        let panel = NSSavePanel()
        panel.title = "生成ニコカラ视频"
        panel.prompt = "生成"
        panel.allowedContentTypes = [UTType.mpeg4Movie, UTType.quickTimeMovie]
        panel.nameFieldStringValue = "\(outputBaseName)-karaoke.mp4"
        guard let window = NSApp.keyWindow else { return }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            karaoke.renderVideo(to: url, overwrite: FileManager.default.fileExists(atPath: url.path))
        }
    }

    private var outputBaseName: String {
        fileViewModel.importedURL?.deletingPathExtension().lastPathComponent ?? "Multi-ASR"
    }
}

private struct KaraokeLineRow: View {
    let line: KaraokeLine
    let isSelected: Bool
    let accent: Color
    let onSelect: () -> Void
    let onTextChange: (String) -> Void
    let onBoundaryChange: (Double, Double) -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Button(action: onSelect) {
                Image(systemName: isSelected ? "play.circle.fill" : "play.circle")
                    .foregroundStyle(isSelected ? accent : .secondary)
            }
            .buttonStyle(.plain)
            BoundaryTimestampEditor(
                startSeconds: line.boundary.startSeconds,
                endSeconds: line.boundary.endSeconds,
                placeholder: "无行时间",
                onCommit: onBoundaryChange
            )
            .frame(width: 150)
            TextField("歌词正文", text: Binding(get: { line.text }, set: onTextChange), axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...3)
            Text(stateLabel).font(.caption2.bold())
                .foregroundStyle(line.boundary.state == .stale ? .orange : .secondary)
            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain).help("删除歌词行")
        }
        .padding(9)
        .background(isSelected ? accent.opacity(0.12) : Color.clear, in: .rect(cornerRadius: 10))
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }

    private var stateLabel: String {
        switch line.boundary.state {
        case .aligned: "已对齐"
        case .manual: "手动"
        case .stale: "需重做"
        case .unresolved: "无时间"
        }
    }
}

private struct KaraokeVideoSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

private struct KaraokeWipeText: View {
    let text: String
    let progress: Double
    let baseColor: Color
    let wipeColor: Color
    let fontName: String
    let fontSize: Double
    let isBold: Bool
    let outlineWidth: Double
    let shadowDepth: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                styledText.foregroundStyle(baseColor)
                styledText
                    .foregroundStyle(wipeColor)
                    .mask {
                        HStack(spacing: 0) {
                            Rectangle()
                                .frame(width: geometry.size.width * min(max(progress, 0), 1))
                            Spacer(minLength: 0)
                        }
                    }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .frame(height: max(56, fontSize * 1.55))
    }

    private var styledText: some View {
        Text(text)
            .font(.custom(fontName, size: fontSize).weight(isBold ? .bold : .regular))
            .lineLimit(1)
            .minimumScaleFactor(0.45)
            .shadow(color: .black, radius: max(1, outlineWidth), x: 0, y: 0)
            .shadow(color: .black, radius: max(0, shadowDepth), x: 0, y: shadowDepth)
            .frame(maxWidth: .infinity, alignment: .center)
    }
}

private extension Color {
    init(karaokeHex: String) {
        let value = karaokeHex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var raw: UInt64 = 0
        Scanner(string: value).scanHexInt64(&raw)
        if value.count == 6 {
            self.init(
                red: Double((raw >> 16) & 0xFF) / 255,
                green: Double((raw >> 8) & 0xFF) / 255,
                blue: Double(raw & 0xFF) / 255
            )
        } else {
            self = .white
        }
    }
}

private extension View {
    func karaokeCard(padding: CGFloat = 12) -> some View {
        self.padding(padding)
            .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 16))
            .overlay {
                RoundedRectangle(cornerRadius: 16)
                    .stroke(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 1)
            }
    }
}
