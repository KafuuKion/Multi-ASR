import AppKit
import AVKit
import SwiftUI
import UniformTypeIdentifiers

private enum KaraokeImportTarget {
    case lyrics
    case video

    var allowedContentTypes: [UTType] {
        switch self {
        case .lyrics: [.plainText, .json, .data]
        case .video: [.movie]
        }
    }
}

struct KaraokeWorkspaceView: View {
    @ObservedObject var karaoke: KaraokeViewModel
    @ObservedObject var fileViewModel: AppViewModel
    @ObservedObject var playback: PlaybackController
    let accent: Color
    let onRequestVideoImport: (URL) -> Void
    let onOpenFileTranscription: () -> Void

    @State private var showingImporter = false
    @State private var importTarget = KaraokeImportTarget.lyrics
    @State private var unitLevel = KaraokeUnitLevel.word
    @State private var pendingLossyExport: KaraokeLossyExport?
    @State private var showingTranscriptReplacementConfirmation = false

    var body: some View {
        GeometryReader { geometry in
            ScrollView(.horizontal) {
                workspaceContent
                    .frame(
                        width: max(geometry.size.width, 1_120),
                        height: geometry.size.height,
                        alignment: .topLeading
                    )
            }
            .scrollIndicators(.visible, axes: .horizontal)
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: importTarget.allowedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case let .success(urls):
                guard let url = urls.first else { return }
                switch importTarget {
                case .lyrics: karaoke.importLyrics(from: url)
                case .video: onRequestVideoImport(url)
                }
            case let .failure(error):
                fileViewModel.errorMessage = error.localizedDescription
            }
        }
        .confirmationDialog(
            "用当前转录重新生成歌词？",
            isPresented: $showingTranscriptReplacementConfirmation,
            titleVisibility: .visible
        ) {
            Button("替换歌词行与演唱单元", role: .destructive) {
                karaoke.generateFromTranscript()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("现有手工歌词行和演唱单元会被替换；歌手角色、配色、字幕样式和预览设置会保留。")
        }
        .confirmationDialog(
            "当前输出路径不会完整保留预览样式",
            isPresented: Binding(
                get: { pendingLossyExport != nil },
                set: { if !$0 { pendingLossyExport = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("继续输出") {
                let pending = pendingLossyExport
                pendingLossyExport = nil
                switch pending {
                case .ass: presentSubtitlePanel(format: "ass")
                case .video: presentVideoPanel()
                case nil: break
                }
            }
            Button("取消", role: .cancel) { pendingLossyExport = nil }
        } message: {
            Text("ASS 与当前 MP4/MOV 成片都会把渐变压成第一个色标，并忽略渐变角度、阴影角度、模糊、Gamma 及未唱状态的独立描边/阴影。歌词 JSON 会完整保存这些参数。")
        }
    }

    private var workspaceContent: some View {
        VStack(spacing: 12) {
            toolbar
            if karaoke.project.lines.isEmpty {
                if hasVideoMedia {
                    videoPreparationWorkspace
                } else {
                    emptyState
                }
            } else {
                HSplitView {
                    VSplitView {
                        preview
                            .frame(minHeight: 270)
                            .overlay(alignment: .bottom) {
                                WorkspaceSplitHandle(dragAxis: .vertical)
                                    .allowsHitTesting(false)
                                    .offset(y: 6)
                            }
                        editor
                            .frame(minHeight: 310)
                    }
                    // Preserve the line/unit minimums: 400 + 340 + divider.
                    .frame(minWidth: 741)
                    .background(SplitViewAutosaveConfigurator(name: "MultiASR.Karaoke.PreviewEditor"))
                    .overlay(alignment: .trailing) {
                        WorkspaceSplitHandle(dragAxis: .horizontal)
                            .allowsHitTesting(false)
                            .offset(x: 6)
                    }
                    inspector
                        .frame(minWidth: 280, idealWidth: 310, maxWidth: 360)
                }
                .background(SplitViewAutosaveConfigurator(name: "MultiASR.Karaoke.Inspector"))
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func presentImporter(_ target: KaraokeImportTarget) {
        importTarget = target
        showingImporter = true
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("歌词打轴").font(.title2.bold())
                Text(fileViewModel.importedURL?.lastPathComponent ?? "尚未打开媒体")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            workflowStep("1 视频", active: !hasVideoMedia)
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            workflowStep("2 转录 / 歌词", active: hasVideoMedia && karaoke.project.lines.isEmpty)
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            workflowStep("3 打轴 / 样式", active: !karaoke.project.lines.isEmpty && !karaoke.isOutputting)
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            workflowStep("4 成片", active: karaoke.isOutputting)
            Spacer()
            Menu("视频源", systemImage: "film") {
                Button(hasVideoMedia ? "更换视频…" : "导入视频…", systemImage: "film.stack") {
                    presentImporter(.video)
                }
                if hasVideoMedia {
                    Button("转录视频音轨", systemImage: "waveform.and.mic") {
                        onOpenFileTranscription()
                    }
                    .disabled(!hasTranscribableAudio)
                }
            }
            Button("从当前转录生成", systemImage: "text.badge.plus") {
                requestGenerateFromTranscript()
            }
            .disabled(fileViewModel.segments.isEmpty)
            Button("导入歌词", systemImage: "doc.badge.plus") {
                presentImporter(.lyrics)
            }
            Menu("导出 / 成片", systemImage: "square.and.arrow.up") {
                Button("导出 ASS 字幕…") { pendingLossyExport = .ass }
                Button("导出增强 LRC…") { presentSubtitlePanel(format: "lrc") }
                Button("导出歌词 JSON…") { presentSubtitlePanel(format: "json") }
                Divider()
                Button("生成 MP4 / MOV…") { pendingLossyExport = .video }
                    .disabled(!hasVideoMedia || karaoke.project.lines.isEmpty)
            }
            .buttonStyle(.borderedProminent)
            .tint(accent)
            .disabled(karaoke.project.lines.isEmpty || karaoke.isOutputting)
        }
    }

    private func requestGenerateFromTranscript() {
        guard !fileViewModel.segments.isEmpty else { return }
        if karaoke.project.lines.isEmpty {
            karaoke.generateFromTranscript()
        } else {
            showingTranscriptReplacementConfirmation = true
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
                Button("导入视频") { presentImporter(.video) }
                    .buttonStyle(.borderedProminent).tint(accent)
                Button("从当前转录生成") { karaoke.generateFromTranscript() }
                    .disabled(fileViewModel.segments.isEmpty)
                Button("导入歌词") { presentImporter(.lyrics) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .karaokeCard()
    }

    private var videoPreparationWorkspace: some View {
        VStack(spacing: 12) {
            preview
                .frame(minHeight: 280)
            VStack(spacing: 0) {
                playerBar
                Divider()
                VStack(spacing: 10) {
                    Label("视频已成为当前工程的统一媒体源", systemImage: "checkmark.circle.fill")
                        .font(.headline)
                    Text(
                        hasTranscribableAudio
                            ? "画面在上方实时预览；同一视频音轨可直接进入文件转录，完成后返回这里从转录生成歌词。"
                            : "画面可实时预览，但媒体探测未发现可转录音轨；仍可导入歌词并烧录成片。"
                    )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack {
                        Button("转录视频音轨", systemImage: "waveform.and.mic") {
                            onOpenFileTranscription()
                        }
                        .disabled(!hasTranscribableAudio)
                        .buttonStyle(.borderedProminent)
                        .tint(accent)
                        Button("从当前转录生成", systemImage: "text.badge.plus") {
                            requestGenerateFromTranscript()
                        }
                        .disabled(fileViewModel.segments.isEmpty)
                        Button("导入歌词", systemImage: "doc.badge.plus") {
                            presentImporter(.lyrics)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(18)
            }
            .karaokeCard(padding: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var preview: some View {
        ZStack {
            if playback.hasVideo {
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
                    Text(playback.fallbackNotice ?? "画面与ワイプ预览")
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
                    unsungStyle: singer?.unsungStyle ?? KaraokeSinger.defaultSinger.unsungStyle,
                    sungStyle: singer?.sungStyle ?? KaraokeSinger.defaultSinger.sungStyle,
                    fontName: karaoke.project.style.fontName,
                    fontSize: karaoke.project.style.fontSize,
                    isBold: karaoke.project.style.isBold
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
                lineList
                    .frame(minWidth: 400)
                    .overlay(alignment: .trailing) {
                        WorkspaceSplitHandle(dragAxis: .horizontal)
                            .allowsHitTesting(false)
                            .offset(x: 6)
                    }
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
                Text("歌手角色与配色").font(.headline)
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
                singerPaletteCard(singer)
            }
        }
        .karaokeCard()
    }

    private func singerPaletteCard(_ singer: KaraokeSinger) -> some View {
        VStack(alignment: .leading, spacing: 8) {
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
                get: {
                    karaoke.project.singers.first(where: { $0.id == singer.id })?.name
                        ?? singer.name
                },
                set: { karaoke.updateSinger(id: singer.id, name: $0) }
            ))
            KaraokeAccentEditor(accentHex: singer.accentColorHex) { value in
                karaoke.updateSingerAccent(id: singer.id, accentHex: value)
            }
            Toggle("主色变化时自动计算细则", isOn: Binding(
                get: {
                    karaoke.project.singers.first(where: { $0.id == singer.id })?
                        .automaticallyDerivesPalette ?? singer.automaticallyDerivesPalette
                },
                set: { karaoke.setSingerAutomaticDerivation(id: singer.id, enabled: $0) }
            ))
            HStack {
                Button("重新计算当前角色", systemImage: "arrow.clockwise") {
                    karaoke.recalculateSingerPalette(id: singer.id)
                }
                .controlSize(.small)
                Spacer()
                paletteSummary(singer.unsungStyle)
                Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                paletteSummary(singer.sungStyle)
            }
            Text("重新计算会替换当前角色的配色，可用 ⌘Z 撤销。")
                .font(.caption2).foregroundStyle(.secondary)
            DisclosureGroup(KaraokeVocalState.unsung.label) {
                singerVisualStateEditor(singer: singer, state: .unsung)
                    .padding(.top, 6)
            }
            DisclosureGroup(KaraokeVocalState.sung.label) {
                singerVisualStateEditor(singer: singer, state: .sung)
                    .padding(.top, 6)
            }
        }
        .padding(9)
        .background(
            Color(nsColor: .textBackgroundColor).opacity(0.32),
            in: .rect(cornerRadius: 11)
        )
    }

    private func paletteSummary(_ style: KaraokeVisualState) -> some View {
        HStack(spacing: 3) {
            RoundedRectangle(cornerRadius: 3)
                .fill(Color(karaokeHex: style.fill.representativeColorHex))
                .frame(width: 15, height: 15)
            RoundedRectangle(cornerRadius: 3)
                .fill(Color(karaokeHex: style.outline.paint.representativeColorHex))
                .frame(width: 15, height: 15)
            RoundedRectangle(cornerRadius: 3)
                .fill(Color(karaokeHex: style.shadow.paint.representativeColorHex))
                .frame(width: 15, height: 15)
        }
    }

    private func singerVisualStateEditor(
        singer: KaraokeSinger,
        state: KaraokeVocalState
    ) -> some View {
        let visual = state == .unsung ? singer.unsungStyle : singer.sungStyle
        return VStack(alignment: .leading, spacing: 8) {
            KaraokePaintEditor(title: "文字", paint: visual.fill) { paint in
                karaoke.updateSingerVisualState(id: singer.id, state: state) { $0.fill = paint }
            }
            Divider()
            Stepper(
                "描边宽度 \(visual.outline.width, specifier: "%.1f") pt",
                value: Binding(
                    get: { visual.outline.width },
                    set: { value in
                        karaoke.updateSingerVisualState(id: singer.id, state: state) {
                            $0.outline.width = value
                        }
                    }
                ),
                in: 0...10,
                step: 0.5
            )
            KaraokePaintEditor(title: "描边", paint: visual.outline.paint) { paint in
                karaoke.updateSingerVisualState(id: singer.id, state: state) {
                    $0.outline.paint = paint
                }
            }
            Divider()
            Stepper(
                "阴影距离 \(visual.shadow.distance, specifier: "%.1f") pt",
                value: Binding(
                    get: { visual.shadow.distance },
                    set: { value in
                        karaoke.updateSingerVisualState(id: singer.id, state: state) {
                            $0.shadow.distance = value
                        }
                    }
                ),
                in: 0...20,
                step: 0.5
            )
            Stepper(
                "阴影角度 \(visual.shadow.angleDegrees, specifier: "%.0f")°",
                value: Binding(
                    get: { visual.shadow.angleDegrees },
                    set: { value in
                        karaoke.updateSingerVisualState(id: singer.id, state: state) {
                            $0.shadow.angleDegrees = value
                        }
                    }
                ),
                in: 0...360,
                step: 5
            )
            Stepper(
                "阴影模糊 \(visual.shadow.blurRadius, specifier: "%.1f") pt",
                value: Binding(
                    get: { visual.shadow.blurRadius },
                    set: { value in
                        karaoke.updateSingerVisualState(id: singer.id, state: state) {
                            $0.shadow.blurRadius = value
                        }
                    }
                ),
                in: 0...20,
                step: 0.5
            )
            Stepper(
                "阴影 Gamma \(visual.shadow.gamma, specifier: "%.2f")",
                value: Binding(
                    get: { visual.shadow.gamma },
                    set: { value in
                        karaoke.updateSingerVisualState(id: singer.id, state: state) {
                            $0.shadow.gamma = value
                        }
                    }
                ),
                in: 0.2...3,
                step: 0.1
            )
            KaraokePaintEditor(title: "阴影", paint: visual.shadow.paint) { paint in
                karaoke.updateSingerVisualState(id: singer.id, state: state) {
                    $0.shadow.paint = paint
                }
            }
        }
        .font(.caption)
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
            Label(
                "ASS 与 MP4/MOV 使用同一降级路径：渐变取首色，阴影高级参数及未唱状态独立描边/阴影不保留；歌词 JSON 完整保留。",
                systemImage: "exclamationmark.triangle"
            )
            .font(.caption)
            .foregroundStyle(.orange)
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

    private var hasTranscribableAudio: Bool {
        fileViewModel.mediaAudioStreamCount > 0
    }

    private var hasVideoMedia: Bool {
        fileViewModel.mediaVideoStreamCount > 0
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

private enum KaraokeLossyExport {
    case ass
    case video
}

private struct KaraokeAccentEditor: View {
    let accentHex: String
    let onCommit: (String) -> Void

    @State private var draft: String
    @FocusState private var isFocused: Bool

    init(accentHex: String, onCommit: @escaping (String) -> Void) {
        self.accentHex = accentHex
        self.onCommit = onCommit
        _draft = State(initialValue: accentHex)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Circle()
                    .fill(Color(karaokeHex: normalizedDraft ?? accentHex))
                    .frame(width: 18, height: 18)
                TextField("主色 #RRGGBB", text: $draft)
                    .focused($isFocused)
                    .onSubmit(commitIfValid)
            }
            if normalizedDraft == nil {
                Text("请输入 6 位十六进制颜色，例如 #35C7C3。")
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .onChange(of: isFocused) { _, focused in
            if !focused { commitIfValid() }
        }
        .onChange(of: accentHex) { _, value in
            if !isFocused { draft = value }
        }
    }

    private var normalizedDraft: String? {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        let hexadecimal = CharacterSet(charactersIn: "0123456789ABCDEFabcdef")
        guard digits.count == 6,
              digits.unicodeScalars.allSatisfy(hexadecimal.contains)
        else { return nil }
        return "#" + digits.uppercased()
    }

    private func commitIfValid() {
        guard let normalizedDraft else { return }
        draft = normalizedDraft
        if normalizedDraft != accentHex { onCommit(normalizedDraft) }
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
            TextField(
                "歌词正文",
                text: Binding(get: { line.text }, set: { onTextChange($0) }),
                axis: .vertical
            )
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

private struct KaraokePaintEditor: View {
    let title: String
    let paint: KaraokePaint
    let onChange: (KaraokePaint) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.caption.bold())
                Spacer()
                Picker("类型", selection: Binding(
                    get: { paint.kind },
                    set: { kind in
                        var next = paint
                        next.kind = kind
                        if kind == .linearGradient, next.gradientStops.count < 2 {
                            next.gradientStops = [
                                KaraokeGradientStop(colorHex: next.solidColorHex, location: 0),
                                KaraokeGradientStop(colorHex: next.solidColorHex, location: 1),
                            ]
                        }
                        onChange(next)
                    }
                )) {
                    ForEach(KaraokePaintKind.allCases) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 106)
            }
            if paint.kind == .solid {
                HStack {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(karaokeHex: paint.solidColorHex))
                        .frame(width: 20, height: 20)
                    TextField("#RRGGBB", text: Binding(
                        get: { paint.solidColorHex },
                        set: { value in
                            var next = paint
                            next.solidColorHex = value
                            onChange(next)
                        }
                    ))
                }
            } else {
                ForEach(0..<2, id: \.self) { index in
                    let stop = gradientStop(at: index)
                    HStack {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color(karaokeHex: stop.colorHex))
                            .frame(width: 20, height: 20)
                        TextField("色标 \(index + 1)", text: Binding(
                            get: { gradientStop(at: index).colorHex },
                            set: { value in updateGradientStop(at: index, colorHex: value) }
                        ))
                    }
                }
                Stepper(
                    "渐变角度 \(paint.angleDegrees, specifier: "%.0f")°",
                    value: Binding(
                        get: { paint.angleDegrees },
                        set: { value in
                            var next = paint
                            next.angleDegrees = value
                            onChange(next)
                        }
                    ),
                    in: 0...360,
                    step: 5
                )
            }
        }
    }

    private func gradientStop(at index: Int) -> KaraokeGradientStop {
        if paint.gradientStops.indices.contains(index) { return paint.gradientStops[index] }
        return KaraokeGradientStop(colorHex: paint.solidColorHex, location: Double(index))
    }

    private func updateGradientStop(at index: Int, colorHex: String) {
        var next = paint
        while next.gradientStops.count < 2 {
            next.gradientStops.append(
                KaraokeGradientStop(
                    colorHex: next.solidColorHex,
                    location: Double(next.gradientStops.count)
                )
            )
        }
        next.gradientStops[index].colorHex = colorHex
        next.gradientStops[index].location = Double(index)
        onChange(next)
    }
}

private struct KaraokeWipeText: View {
    let text: String
    let progress: Double
    let unsungStyle: KaraokeVisualState
    let sungStyle: KaraokeVisualState
    let fontName: String
    let fontSize: Double
    let isBold: Bool

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                KaraokeStyledTextLayer(
                    text: text,
                    style: unsungStyle,
                    fontName: fontName,
                    fontSize: fontSize,
                    isBold: isBold
                )
                KaraokeStyledTextLayer(
                    text: text,
                    style: sungStyle,
                    fontName: fontName,
                    fontSize: fontSize,
                    isBold: isBold
                )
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
}

private struct KaraokeStyledTextLayer: View {
    let text: String
    let style: KaraokeVisualState
    let fontName: String
    let fontSize: Double
    let isBold: Bool

    var body: some View {
        let radians = style.shadow.angleDegrees * .pi / 180
        let shadowX = cos(radians) * style.shadow.distance
        let shadowY = sin(radians) * style.shadow.distance
        ZStack {
            paintedText(style.shadow.paint)
                .blur(radius: max(0, style.shadow.blurRadius))
                .offset(x: shadowX, y: shadowY)
                .opacity(pow(0.68, max(0.2, style.shadow.gamma)))
            ForEach(0..<8, id: \.self) { index in
                let angle = Double(index) * .pi / 4
                paintedText(style.outline.paint)
                    .offset(
                        x: cos(angle) * style.outline.width,
                        y: sin(angle) * style.outline.width
                    )
            }
            paintedText(style.fill)
        }
    }

    private func paintedText(_ paint: KaraokePaint) -> some View {
        Text(text)
            .font(.custom(fontName, size: fontSize).weight(isBold ? .bold : .regular))
            .lineLimit(1)
            .minimumScaleFactor(0.45)
            .foregroundStyle(shapeStyle(paint))
            .frame(maxWidth: .infinity, alignment: .center)
    }

    private func shapeStyle(_ paint: KaraokePaint) -> AnyShapeStyle {
        if paint.kind == .solid {
            return AnyShapeStyle(Color(karaokeHex: paint.solidColorHex))
        }
        let radians = paint.angleDegrees * .pi / 180
        let dx = cos(radians) * 0.5
        let dy = sin(radians) * 0.5
        let stops = paint.gradientStops.isEmpty
            ? [KaraokeGradientStop(colorHex: paint.solidColorHex, location: 0)]
            : paint.gradientStops
        return AnyShapeStyle(
            LinearGradient(
                stops: stops.map {
                    Gradient.Stop(
                        color: Color(karaokeHex: $0.colorHex),
                        location: min(max($0.location, 0), 1)
                    )
                },
                startPoint: UnitPoint(x: 0.5 - dx, y: 0.5 - dy),
                endPoint: UnitPoint(x: 0.5 + dx, y: 0.5 + dy)
            )
        )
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
