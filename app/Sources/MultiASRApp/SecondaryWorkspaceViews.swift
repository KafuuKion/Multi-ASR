import SwiftUI

struct RealtimeWorkspaceView: View {
    @ObservedObject var realtime: RealtimeViewModel
    let accent: Color
    @State private var showingModelConfirmation = false
    @State private var pendingModelID: String?

    var body: some View {
        VStack(spacing: 14) {
            HStack(alignment: .top) {
                Text("麦克风近实时转录").font(.title2.bold())
                Spacer()
                sessionControls
            }

            HStack {
                Label(realtime.state.label, systemImage: stateSymbol)
                    .font(.headline)
                Spacer()
                Text(AppViewModel.formatTimestamp(realtime.elapsedSeconds))
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                Text(realtime.detectedLanguage)
                    .font(.caption.bold()).foregroundStyle(accent)
            }
            .cardStyle()

            if realtime.hasPendingArchive {
                VStack(alignment: .leading, spacing: 8) {
                    Text(realtime.pendingArchiveMessage).font(.caption).foregroundStyle(.orange)
                    Button(realtime.isRetryingArchive ? "正在保存" : "重试保存") {
                        Task { await realtime.retryPendingArchive() }
                    }
                    .disabled(realtime.isRetryingArchive || realtime.isSessionActive)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .cardStyle()
            }

            Group {
                if realtime.segments.isEmpty && realtime.partialText.isEmpty {
                    ContentUnavailableView(
                        realtime.isSessionActive ? "正在等待完整语音" : "尚无实时转录",
                        systemImage: realtime.isSessionActive ? "waveform.badge.mic" : "mic",
                        description: Text("开始后会显示临时文字；持续停顿后形成已确认片段。")
                    )
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(realtime.segments) { segment in
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack {
                                        Text(AppViewModel.formatTimestamp(segment.startSeconds))
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(accent)
                                        Text(segment.language)
                                            .font(.caption2.bold()).foregroundStyle(.secondary)
                                        Spacer()
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(accent)
                                    }
                                    Text(segment.text).textSelection(.enabled)
                                }
                                .padding(12)
                                .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 12))
                            }
                            if !realtime.partialText.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    Label("临时结果", systemImage: "ellipsis.bubble")
                                        .font(.caption.bold()).foregroundStyle(.secondary)
                                    partialText
                                }
                                .padding(12)
                                .background(accent.opacity(0.10), in: .rect(cornerRadius: 12))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 12)
                                        .stroke(accent.opacity(0.35), style: StrokeStyle(dash: [5, 4]))
                                }
                            }
                        }
                        .padding(10)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .cardStyle(padding: 0)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .confirmationDialog("确认本次使用此模型？", isPresented: $showingModelConfirmation, titleVisibility: .visible) {
            Button("确认并开始") { realtime.start(confirmedModelID: pendingModelID); pendingModelID = nil }
            Button("取消", role: .cancel) { pendingModelID = nil }
        } message: { Text(realtime.modelSelection.reason ?? "此模型需要明确确认。") }
        .alert(
            "实时转录无法继续",
            isPresented: Binding(
                get: { realtime.errorMessage != nil },
                set: { if !$0 { realtime.dismissError() } }
            )
        ) {
            Button("好") { realtime.dismissError() }
        } message: {
            Text(realtime.errorMessage ?? "未知错误")
        }
    }

    private var sessionControls: some View {
        HStack {
            if realtime.state == .listening {
                Button("暂停", systemImage: "pause.fill") { realtime.pause() }
                Button("停止", systemImage: "stop.fill") { realtime.stop() }
                    .buttonStyle(.borderedProminent).tint(.red)
            } else if realtime.state == .paused {
                Button("继续", systemImage: "play.fill") { realtime.resume() }
                    .buttonStyle(.borderedProminent)
                Button("停止", systemImage: "stop.fill") { realtime.stop() }
            } else if realtime.isSessionActive {
                ProgressView().controlSize(.small)
                Button("结束", systemImage: "stop.fill") { realtime.stop() }
            } else {
                Button("开始", systemImage: "mic.fill") {
                    if realtime.modelSelection.requiresConfirmation {
                        pendingModelID = realtime.modelSelection.modelID
                        showingModelConfirmation = true
                    } else { realtime.start() }
                }
                    .buttonStyle(.borderedProminent)
                    .disabled(!realtime.canStart)
                if !realtime.segments.isEmpty {
                    Button("清空", systemImage: "clear") { realtime.clearTranscript() }
                }
            }
        }
    }

    private var partialText: Text {
        let full = realtime.partialText
        let stable = realtime.stableText
        guard !stable.isEmpty, full.hasPrefix(stable) else {
            return Text(full).italic()
        }
        let remainder = String(full.dropFirst(stable.count))
        return Text("\(Text(stable).bold())\(Text(remainder))")
    }

    private var stateSymbol: String {
        switch realtime.state {
        case .listening: "waveform.badge.mic"
        case .paused: "pause.circle"
        case .loading, .requestingPermission: "hourglass"
        case .failed: "exclamationmark.triangle"
        default: "mic.circle"
        }
    }
}

struct RealtimeInspectorView: View {
    @ObservedObject var realtime: RealtimeViewModel
    @ObservedObject var fileViewModel: AppViewModel
    @ObservedObject var memoryPressure: MemoryPressureMonitor
    @ObservedObject var preferences: AppPreferences

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                inspectorCard("实时会话", value: realtime.state.label) {
                    LabeledContent("确认片段", value: "\(realtime.segments.count)")
                    LabeledContent("当前语言", value: realtime.detectedLanguage)
                    LabeledContent(
                        "音频时长",
                        value: AppViewModel.formatTimestamp(realtime.elapsedSeconds)
                    )
                    .font(.caption)
                }
                inspectorCard("识别模型", value: selectedModel?.isAvailable == true ? "本地可用" : "不可用") {
                    ModelSelectionControls(mode: $preferences.realtimeModelSelectionMode, manualModelID: $realtime.selectedModelID, models: fileViewModel.models, usage: .realtime, pressure: memoryPressure.level, disabled: realtime.isSessionActive)
                    Label(
                        "内存压力：\(memoryPressure.label)",
                        systemImage: memoryPressure.isElevated ? "memorychip.fill" : "memorychip"
                    )
                    .font(.caption2)
                    .foregroundStyle(memoryPressure.isElevated ? Color.orange : Color.secondary)
                }
                inspectorCard("结果状态", value: "确认/临时分离") {
                    Label("实线卡片：已确认", systemImage: "checkmark.circle")
                    Label("虚线卡片：仍可能变化", systemImage: "ellipsis.bubble")
                    Text("实时路径不加载 ForcedAligner；需要精细时间时可在文件工作台处理录音文件。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var streamingModels: [ASRModel] {
        fileViewModel.models.filter { $0.kind == "asr" && $0.supportsStreaming }
    }

    private var selectedModel: ASRModel? {
        streamingModels.first(where: { $0.id == realtime.modelSelection.modelID })
    }
}

struct HistoryWorkspaceView: View {
    @ObservedObject var fileViewModel: AppViewModel
    @ObservedObject var realtime: RealtimeViewModel
    @ObservedObject var preferences: AppPreferences
    let openRealtime: () -> Void
    let openFile: () -> Void
    let accent: Color

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("历史记录").font(.title2.bold())

                section("实时会话") {
                    if realtime.history.isEmpty {
                        Text("尚无已保存的实时会话。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(realtime.history) { session in
                            Button {
                                realtime.loadHistory(session)
                                openRealtime()
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(session.preview.isEmpty ? "无文字" : session.preview)
                                            .lineLimit(2).foregroundStyle(.primary)
                                        Text("\(session.createdAt.formatted()) · \(session.segmentCount) 段 · \(AppViewModel.formatTimestamp(session.durationSeconds))")
                                            .font(.caption2).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                                }
                            }
                            .buttonStyle(.plain)
                            RealtimeRecordingHistoryActions(session: session, realtime: realtime, preferences: preferences)
                            Divider()
                        }
                    }
                }

                section("当前文件修订") {
                    RevisionHistoryView(viewModel: fileViewModel, openFile: openFile, accent: accent)
                }
            }
            .padding(18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { await realtime.refreshHistory() }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }
}

struct ModelManagementView: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var memoryPressure: MemoryPressureMonitor
    @ObservedObject private var runtime: AppRuntime
    let accent: Color
    @State private var pendingDeletionModelID: String?

    init(
        viewModel: AppViewModel,
        memoryPressure: MemoryPressureMonitor,
        accent: Color,
        runtime: AppRuntime = .shared
    ) {
        self.viewModel = viewModel
        self.memoryPressure = memoryPressure
        self.accent = accent
        self.runtime = runtime
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("模型管理").font(.title2.bold())
                Label("内存压力：\(memoryPressure.label)", systemImage: "memorychip")
                    .foregroundStyle(memoryPressure.isElevated ? Color.orange : Color.secondary)
                ForEach(viewModel.models) { model in
                    VStack(alignment: .leading, spacing: 9) {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(model.displayName).font(.headline)
                                Text(model.id).font(.caption2.monospaced()).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(
                                model.isAvailable
                                    ? "本地可用"
                                    : (model.downloadState == "incomplete" ? "下载未完成" : "未下载")
                            )
                            .font(.caption.bold())
                            .foregroundStyle(model.isAvailable ? accent : .secondary)
                        }
                        HStack {
                            Text(ByteCountFormatter.string(fromByteCount: Int64(model.expectedDownloadBytes), countStyle: .file))
                            if model.validationState == "unverified" {
                                Label("尚未验证，仅建议先试跑确认", systemImage: "exclamationmark.triangle")
                                    .foregroundStyle(.orange)
                            } else {
                                Text(model.validationState)
                            }
                            if model.supportsStreaming { Label("支持实时", systemImage: "waveform.badge.mic") }
                        }
                        .font(.caption2).foregroundStyle(.secondary)
                        HStack {
                            ForEach(model.roles, id: \.self) { role in
                                Text(role).font(.caption2).padding(.horizontal, 6).padding(.vertical, 3)
                                    .background(accent.opacity(0.10), in: .capsule)
                            }
                            Spacer()
                            if viewModel.downloadingModelID == model.id
                                || runtime.catalogDownloadingModelID == model.id {
                                ProgressView().controlSize(.small)
                                Text("正在下载").font(.caption)
                            } else if viewModel.deletingModelID == model.id {
                                ProgressView().controlSize(.small)
                                Text("正在删除").font(.caption)
                            } else {
                                if ModelManagementDownloadPolicy.canOfferDownload(model) {
                                    Button(
                                        model.downloadState == "incomplete" ? "继续下载" : "下载",
                                        systemImage: "arrow.down.circle"
                                    ) {
                                        runtime.downloadModelFromManagement(model.id)
                                    }
                                    .disabled(viewModel.downloadingModelID != nil
                                        || runtime.catalogDownloadingModelID != nil)
                                }
                                if model.canDelete {
                                    Button(role: .destructive) {
                                        pendingDeletionModelID = model.id
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .help("删除 \(model.displayName)")
                                    .accessibilityLabel("删除 \(model.displayName)")
                                }
                            }
                        }
                    }
                    .cardStyle()
                }
            }
            .padding(18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .confirmationDialog(
            "删除模型？",
            isPresented: Binding(
                get: { pendingDeletionModelID != nil },
                set: { if !$0 { pendingDeletionModelID = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let modelID = pendingDeletionModelID {
                Button("删除模型", role: .destructive) {
                    pendingDeletionModelID = nil
                    viewModel.deleteModel(modelID)
                }
            }
            Button("取消", role: .cancel) {
                pendingDeletionModelID = nil
            }
        } message: {
            let name = viewModel.models.first { $0.id == pendingDeletionModelID }?.displayName
                ?? pendingDeletionModelID
                ?? "该模型"
            Text("将删除「\(name)」的本地完整或未完成下载；之后仍可重新下载。")
        }
    }
}

enum ModelManagementDownloadPolicy {
    static func canOfferDownload(_ model: ASRModel) -> Bool {
        !model.isAvailable
    }
}

struct SettingsWorkspaceView: View {
    @ObservedObject var shortcuts: GlobalShortcutManager
    @ObservedObject var applicationShortcuts: ApplicationShortcutManager
    @ObservedObject var preferences: AppPreferences
    @State private var waveformCacheMessage: String?

    private var accent: Color { preferences.controlTint }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("设置").font(.title2.bold())

                Text("外观与结果行为").font(.headline)
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("控件使用系统强调色", isOn: $preferences.useSystemAccentColor)
                    Toggle(
                        "点击段落、句子或字词后自动播放",
                        isOn: $preferences.clickStartsPlayback
                    )
                    Text("关闭自动播放后，点击仍会移动播放位置。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle(
                        "选择条目时改变播放位置",
                        isOn: $preferences.selectionMovesPlaybackPosition
                    )
                    Text("控制键盘选择前后条目时是否同步定位；负数 offset 表示提前定位。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    offsetStepper(
                        "段落定位 offset",
                        value: $preferences.paragraphClickOffsetSeconds
                    )
                    offsetStepper(
                        "句子定位 offset",
                        value: $preferences.sentenceClickOffsetSeconds
                    )
                    offsetStepper(
                        "字词定位 offset",
                        value: $preferences.wordClickOffsetSeconds
                    )
                    Toggle(
                        "转录完成后自动生成字词时间",
                        isOn: $preferences.autoGenerateWordTimings
                    )
                    Text("只影响之后开始的新转录；正文编辑后可手动重新生成。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .cardStyle()

                Text("实时录音").font(.headline)
                VStack(alignment: .leading, spacing: 12) {
                    Picker("默认目标格式", selection: $preferences.realtimeRecordingFormat) {
                        Text("WAV（保留母版格式）").tag("wav")
                        Text("M4A（AAC压缩）").tag("m4a")
                        Text("FLAC（整数无损编码）").tag("flac")
                    }
                    Toggle("转换成功后保留录音母版", isOn: $preferences.realtimeKeepRecordingMaster)
                    Text("母版保留麦克风原采样率和声道，使用无损WAV。暂停期间不写入静音；结束识别后才转换格式。转换失败始终保留母版。设置只影响之后启动的新录音。")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("M4A为有损压缩；浮点母版转为FLAC时可能量化样本。关闭保留后，成功转换的母版移入录音目录的保留副本文件夹。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .cardStyle()

                Text("波形缓存").font(.headline)
                VStack(alignment: .leading, spacing: 12) {
                    Picker("内存缓存上限", selection: $preferences.waveformMemoryCacheMegabytes) {
                        ForEach([64, 128, 256, 512, 1_024, 2_048], id: \.self) { value in
                            Text("\(value) MB").tag(value)
                        }
                    }
                    Text(
                        "按 1,000 Hz、Double 峰值估算，可缓存约 \(preferences.estimatedWaveformMemoryHoursAtFullResolution, specifier: "%.1f") 小时完整分辨率；实际会优先保存当前视窗及前后预取范围。"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Toggle("启用磁盘波形缓存", isOn: $preferences.waveformDiskCacheEnabled)
                    Picker("自动清理", selection: $preferences.waveformDiskCacheRetentionDays) {
                        Text("7 天未使用").tag(7)
                        Text("30 天未使用").tag(30)
                        Text("90 天未使用").tag(90)
                        Text("不自动清理").tag(0)
                    }
                    .disabled(!preferences.waveformDiskCacheEnabled)
                    HStack {
                        Button("立即清理磁盘缓存", systemImage: "trash") {
                            do {
                                try preferences.clearWaveformDiskCache()
                                waveformCacheMessage = "磁盘波形缓存已清理"
                            } catch {
                                waveformCacheMessage = "清理失败：\(error.localizedDescription)"
                            }
                        }
                        .disabled(!preferences.waveformDiskCacheEnabled)
                        if let waveformCacheMessage {
                            Text(waveformCacheMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .cardStyle()

                Text("全局快捷键").font(.headline)
                ForEach(GlobalShortcutAction.allCases) { action in
                    ShortcutEditorRow(
                        action: action,
                        manager: shortcuts,
                        accent: accent,
                        recorderTint: preferences.controlTintNSColor
                    )
                }
                if let error = shortcuts.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).font(.caption)
                }

                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("应用内快捷键").font(.headline)
                        Text("仅在文件转录工作台生效；Escape 可解除输入焦点。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("全部恢复默认") { applicationShortcuts.resetAllToDefaults() }
                }
                ForEach(ApplicationShortcutGroup.allCases) { group in
                    DisclosureGroup(group.label) {
                        VStack(spacing: 8) {
                            ForEach(ApplicationShortcutAction.allCases.filter { $0.group == group }) { action in
                                ApplicationShortcutEditorRow(
                                    action: action,
                                    manager: applicationShortcuts,
                                    accent: accent,
                                    recorderTint: preferences.controlTintNSColor
                                )
                            }
                        }
                        .padding(.top, 8)
                    }
                    .cardStyle()
                }
                if let error = applicationShortcuts.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).font(.caption)
                }
            }
            .padding(18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func offsetStepper(_ title: String, value: Binding<Double>) -> some View {
        Stepper(value: value, in: -5...5, step: 0.1) {
            HStack {
                Text(title)
                Spacer()
                Text("\(value.wrappedValue, specifier: "%.1f") 秒")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct ShortcutEditorRow: View {
    let action: GlobalShortcutAction
    @ObservedObject var manager: GlobalShortcutManager
    let accent: Color
    let recorderTint: NSColor

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(action.label).font(.headline)
                Text("点击右侧区域，然后直接按下组合键。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            GlobalShortcutRecorderView(definition: definition, tintColor: recorderTint)
                .frame(width: 180, height: 28)
            Button {
                _ = manager.update(action, definition: nil)
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("禁用 \(action.label)")
            .accessibilityLabel("禁用 \(action.label)")
        }
        .cardStyle()
    }

    private var definition: Binding<GlobalShortcutDefinition?> {
        Binding(
            get: { manager.definition(for: action) },
            set: { _ = manager.update(action, definition: $0) }
        )
    }
}

private struct ApplicationShortcutEditorRow: View {
    let action: ApplicationShortcutAction
    @ObservedObject var manager: ApplicationShortcutManager
    let accent: Color
    let recorderTint: NSColor

    var body: some View {
        HStack(spacing: 10) {
            Text(action.label).font(.callout)
            Spacer()
            ShortcutRecorderView(definition: definition, tintColor: recorderTint)
                .frame(width: 180, height: 28)
            Button("恢复默认") {
                manager.resetToDefault(action)
            }
            .buttonStyle(.plain)
            .foregroundStyle(accent)
            Button {
                _ = manager.update(action, definition: nil)
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("禁用 \(action.label)")
            .accessibilityLabel("禁用 \(action.label)")
        }
        .padding(9)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.28), in: .rect(cornerRadius: 10))
    }

    private var definition: Binding<ApplicationShortcutDefinition?> {
        Binding(
            get: { manager.definition(for: action) },
            set: { _ = manager.update(action, definition: $0) }
        )
    }
}

@MainActor
private func inspectorCard<Content: View>(
    _ title: String,
    value: String,
    @ViewBuilder content: () -> Content
) -> some View {
    VStack(alignment: .leading, spacing: 9) {
        HStack {
            Text(title).font(.caption.bold())
            Spacer()
            Text(value).font(.caption2).foregroundStyle(.secondary)
        }
        content()
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .cardStyle()
}

private extension View {
    func cardStyle(padding: CGFloat = 12) -> some View {
        self
            .padding(padding)
            .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 16))
            .overlay {
                RoundedRectangle(cornerRadius: 16)
                    .stroke(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 1)
            }
    }
}
