import SwiftUI

struct RevisionHistoryView: View {
    @ObservedObject var viewModel: AppViewModel
    let openFile: () -> Void
    let accent: Color
    @State private var selectedRevisionID: String?
    @State private var preview: RevisionComparisonPreview?
    @State private var loading = false
    @State private var restoring = false
    @State private var savingNote = false
    @State private var note = ""
    @State private var savedNote = ""
    @State private var message: String?
    @State private var showUnchanged = false
    @State private var refreshCounter = 0
    @State private var previewRequestID = UUID()
    @State private var noteOperationID = UUID()

    init(
        viewModel: AppViewModel,
        openFile: @escaping () -> Void,
        accent: Color,
        initialRevisionID: String? = nil
    ) {
        _viewModel = ObservedObject(wrappedValue: viewModel)
        self.openFile = openFile
        self.accent = accent
        _selectedRevisionID = State(initialValue: initialRevisionID)
    }

    private struct PreviewRequest: Hashable {
        let documentID: String?
        let revisionID: String?
        let refreshCounter: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if viewModel.revisions.isEmpty {
                Text("导入文件并形成修订后在此显示。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("先选择版本查看差异，再决定是否恢复。差异按段落显示，相对于所选版本统计当前内容的新增、删除和修改。")
                    .font(.caption).foregroundStyle(.secondary)
                revisionList
                if note != savedNote {
                    Text("先保存或撤销当前备注编辑，再选择其他版本或恢复。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if loading {
                    ProgressView("正在读取修订")
                } else if let preview {
                    previewDetails(preview)
                } else {
                    Text("选择一个修订版本查看正文差异和备注。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let message {
                    Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
        .task(id: PreviewRequest(documentID: viewModel.documentID, revisionID: selectedRevisionID, refreshCounter: refreshCounter)) {
            await loadPreview()
        }
        .onChange(of: viewModel.documentID) { _, _ in
            selectedRevisionID = nil
            preview = nil
            note = ""
            savedNote = ""
            message = nil
        }
    }

    private var revisionList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(viewModel.revisions) { revision in
                    Button {
                        selectedRevisionID = revision.id
                    } label: {
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(revision.reason).font(.callout.bold()).foregroundStyle(.primary)
                                Text(revision.createdAt.formatted()).font(.caption2).foregroundStyle(.secondary)
                                if !revision.note.isEmpty {
                                    Text(revision.note).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            Spacer()
                            Text("\(revision.segmentCount)段").font(.caption).foregroundStyle(.secondary)
                            Image(systemName: selectedRevisionID == revision.id ? "checkmark.circle.fill" : "eye")
                                .foregroundStyle(accent)
                        }
                        .padding(10)
                        .background(selectedRevisionID == revision.id ? accent.opacity(0.10) : Color.clear, in: .rect(cornerRadius: 8))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(restoring || savingNote || note != savedNote)
                }
            }
        }
        .frame(height: min(230, max(100, CGFloat(viewModel.revisions.count) * 78)))
    }

    private func previewDetails(_ preview: RevisionComparisonPreview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("当前相对于此版本：\(preview.comparison.affectedCount)段有差异").font(.headline)
                Spacer()
                Button("刷新对比") { refreshCounter += 1 }
                    .disabled(restoring || savingNote || note != savedNote)
                Button(restoring ? "正在恢复" : "恢复此版本") { restore(preview) }
                    .buttonStyle(.borderedProminent).tint(accent)
                    .disabled(!preview.canRestore || restoring || savingNote || note != savedNote || viewModel.isWorking || viewModel.isAligning || viewModel.isExporting)
            }
            Text("新增\(preview.comparison.addedCount)段 · 删除\(preview.comparison.deletedCount)段 · 修改\(preview.comparison.modifiedCount)段 · 未修改\(preview.comparison.unchangedCount)段")
                .font(.caption).foregroundStyle(.secondary)
            Text("恢复会将当前内容恢复到所选版本，并另存一条修订；历史版本会保留。")
                .font(.caption).foregroundStyle(.secondary)
            if preview.structureVersion == 0 {
                Text("此旧版修订只保存了段落，未保存完整的句子和字词时间；仅对比和恢复段落，现有句子和字词记录会保留。")
                    .font(.caption).foregroundStyle(.orange)
            }
            if !preview.canRestore {
                Text("此版本没有段落，可查看和添加备注，无法恢复。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if preview.comparison.unassignedWordChangeCount > 0 {
                Text("另有\(preview.comparison.unassignedWordChangeCount)个未归属段落的字词发生变化，不计入段落数。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("版本备注").font(.caption.bold())
                    Spacer()
                    Button(savingNote ? "正在保存" : "保存备注") { saveNote(preview) }
                        .disabled(savingNote || restoring || note == savedNote)
                    if note != savedNote {
                        Button("撤销备注编辑") { note = savedNote }
                            .disabled(savingNote || restoring)
                    }
                }
                TextEditor(text: $note)
                    .font(.callout)
                    .frame(minHeight: 65, maxHeight: 100)
                    .disabled(savingNote || restoring)
                Text("备注独立保存，不改动此版本的正文和时间。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Toggle("显示未修改段落", isOn: $showUnchanged).font(.caption)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(preview.comparison.paragraphs.filter { showUnchanged || $0.kind != .unchanged }) { change in
                        changeRow(change)
                    }
                    if preview.comparison.affectedCount == 0 && !showUnchanged {
                        Text("段落正文、顺序和已保存的时间结构一致。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(height: 360)
        }
    }

    private func changeRow(_ change: RevisionParagraphChange) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(change.kind.label).font(.caption.bold()).foregroundStyle(change.kind == .deleted ? Color.orange : accent)
                if let position = change.historicalPosition { Text("历史第\(position + 1)段").font(.caption2) }
                if let position = change.currentPosition { Text("当前第\(position + 1)段").font(.caption2) }
                Spacer()
                Text(change.aspects.map(\.rawValue).joined(separator: "、"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if let historical = change.historical { paragraphText(historical, label: "历史版本") }
            if let current = change.current, change.kind != .unchanged { paragraphText(current, label: "当前内容") }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 8))
    }

    private func paragraphText(_ paragraph: ProjectParagraph, label: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label).font(.caption2.bold()).foregroundStyle(.secondary)
                Text(boundaryLabel(paragraph.boundary)).font(.caption2.monospaced()).foregroundStyle(.secondary)
                Text(paragraph.language).font(.caption2).foregroundStyle(.secondary)
            }
            Text(paragraph.text.isEmpty ? "（空正文）" : paragraph.text)
                .font(.callout).textSelection(.enabled)
        }
    }

    private func boundaryLabel(_ boundary: ProjectTextBoundary) -> String {
        guard let start = boundary.startSeconds, let end = boundary.endSeconds else { return "未定位时间" }
        return "\(AppViewModel.formatTimestamp(start)) 至 \(AppViewModel.formatTimestamp(end))"
    }

    @MainActor
    private func loadPreview() async {
        let requestID = UUID()
        previewRequestID = requestID
        preview = nil
        message = nil
        loading = false
        guard let selectedRevisionID, let revision = viewModel.revisions.first(where: { $0.id == selectedRevisionID }) else { return }
        loading = true
        do {
            let loaded = try await viewModel.previewRevision(revision)
            guard previewRequestID == requestID, !Task.isCancelled else { return }
            preview = loaded
            note = loaded?.revision.note ?? ""
            savedNote = note
            loading = false
        } catch {
            guard previewRequestID == requestID, !Task.isCancelled else { return }
            message = error.localizedDescription
            loading = false
        }
    }

    private func saveNote(_ preview: RevisionComparisonPreview) {
        let operationID = UUID()
        noteOperationID = operationID
        let submittedNote = note
        savingNote = true
        message = nil
        Task { @MainActor in
            defer { if noteOperationID == operationID { savingNote = false } }
            do {
                let updated = try await viewModel.saveRevisionNote(preview.revision, note: submittedNote)
                guard selectedRevisionID == preview.revision.id, viewModel.documentID == preview.documentID, let updated else { return }
                savedNote = updated.note
                message = "备注已保存。"
            } catch {
                guard selectedRevisionID == preview.revision.id, viewModel.documentID == preview.documentID else { return }
                message = error.localizedDescription
            }
        }
    }

    private func restore(_ preview: RevisionComparisonPreview) {
        guard viewModel.documentID == preview.documentID, let task = viewModel.restoreRevision(preview.revision) else { return }
        restoring = true
        message = nil
        Task { @MainActor in
            await task.value
            restoring = false
            guard viewModel.documentID == preview.documentID else { return }
            if viewModel.saveState == "已保存" {
                refreshCounter += 1
                openFile()
            } else {
                message = viewModel.errorMessage ?? "恢复未完成。"
            }
        }
    }
}
