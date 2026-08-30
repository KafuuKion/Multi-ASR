import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum TranscriptExportFormat: String, CaseIterable, Identifiable, Sendable {
    case all
    case txt
    case txtTimed = "txt_timed"
    case tsv
    case json
    case srt
    case vtt

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .all: "全部可用格式"
        case .txt: "TXT"
        case .txtTimed: "TXT + 时间"
        case .tsv: "TSV · 字词时间"
        case .json: "JSON"
        case .srt: "SRT"
        case .vtt: "VTT"
        }
    }

    var isDirectoryOutput: Bool { self == .all }

    var filenameSuffix: String {
        switch self {
        case .all: ""
        case .txt: ".txt"
        case .txtTimed: ".timestamps.txt"
        case .tsv: ".tsv"
        case .json: ".json"
        case .srt: ".srt"
        case .vtt: ".vtt"
        }
    }

    var contentType: UTType {
        switch self {
        case .all: .folder
        case .json: .json
        default: .plainText
        }
    }

    static func available(hasWords: Bool) -> [TranscriptExportFormat] {
        allCases.filter { hasWords || $0 != .tsv }
    }

    func suggestedName(sourceBaseName: String) -> String {
        sourceBaseName + filenameSuffix
    }

    func replacingSuffix(in currentName: String, from oldFormat: TranscriptExportFormat) -> String {
        var stem = currentName
        let oldSuffix = oldFormat.filenameSuffix
        if !oldSuffix.isEmpty, stem.lowercased().hasSuffix(oldSuffix.lowercased()) {
            stem.removeLast(oldSuffix.count)
        }
        if stem.isEmpty { stem = "Export" }
        return stem + filenameSuffix
    }
}

struct TranscriptExportRequest: Sendable {
    let destinationURL: URL
    let format: TranscriptExportFormat
    let timeline: String
    let overwriteExisting: Bool
}

@MainActor
final class TranscriptExportPanelDraft: ObservableObject {
    @Published var format: TranscriptExportFormat
    @Published var timeline: String
    let hasWords: Bool

    init(format: TranscriptExportFormat, timeline: String, hasWords: Bool) {
        self.format = format
        self.timeline = timeline
        self.hasWords = hasWords
    }
}

@MainActor
final class TranscriptExportAccessoryNSView: NSView {
    let formatPopUpButton = NSPopUpButton(frame: .zero, pullsDown: false)
    let timelinePopUpButton = NSPopUpButton(frame: .zero, pullsDown: false)

    private var draft: TranscriptExportPanelDraft
    private var onFormatChange: (TranscriptExportFormat, TranscriptExportFormat) -> Void

    init(
        draft: TranscriptExportPanelDraft,
        onFormatChange: @escaping (TranscriptExportFormat, TranscriptExportFormat) -> Void
    ) {
        self.draft = draft
        self.onFormatChange = onFormatChange
        super.init(frame: NSRect(x: 0, y: 0, width: 330, height: 66))

        formatPopUpButton.target = self
        formatPopUpButton.action = #selector(formatSelectionChanged)
        timelinePopUpButton.target = self
        timelinePopUpButton.action = #selector(timelineSelectionChanged)
        rebuildFormatItems()
        rebuildTimelineItems()

        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "格式"), formatPopUpButton],
            [NSTextField(labelWithString: "时间轴"), timelinePopUpButton],
        ])
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.rowSpacing = 8
        grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        addSubview(grid)
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            grid.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            grid.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            grid.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 330),
        ])
        synchronize(draft: draft, onFormatChange: onFormatChange)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 330, height: 66)
    }

    func synchronize(
        draft: TranscriptExportPanelDraft,
        onFormatChange: @escaping (TranscriptExportFormat, TranscriptExportFormat) -> Void
    ) {
        self.draft = draft
        self.onFormatChange = onFormatChange
        if formatPopUpButton.itemArray.count != TranscriptExportFormat.available(hasWords: draft.hasWords).count {
            rebuildFormatItems()
        }
        selectRepresentedValue(draft.format.rawValue, in: formatPopUpButton)
        selectRepresentedValue(draft.timeline, in: timelinePopUpButton)
    }

    func chooseFormat(_ format: TranscriptExportFormat) {
        selectRepresentedValue(format.rawValue, in: formatPopUpButton)
        formatSelectionChanged()
    }

    func chooseTimeline(_ timeline: String) {
        selectRepresentedValue(timeline, in: timelinePopUpButton)
        timelineSelectionChanged()
    }

    @objc private func formatSelectionChanged() {
        guard let rawValue = formatPopUpButton.selectedItem?.representedObject as? String,
              let next = TranscriptExportFormat(rawValue: rawValue) else { return }
        let previous = draft.format
        guard previous != next else { return }
        draft.format = next
        onFormatChange(previous, next)
    }

    @objc private func timelineSelectionChanged() {
        guard let timeline = timelinePopUpButton.selectedItem?.representedObject as? String else { return }
        draft.timeline = timeline
    }

    private func rebuildFormatItems() {
        formatPopUpButton.removeAllItems()
        for format in TranscriptExportFormat.available(hasWords: draft.hasWords) {
            formatPopUpButton.addItem(withTitle: format.displayName)
            formatPopUpButton.lastItem?.representedObject = format.rawValue
        }
    }

    private func rebuildTimelineItems() {
        timelinePopUpButton.removeAllItems()
        for item in [("保留原文件时间", "source"), ("选区从 00:00 开始", "selection")] {
            timelinePopUpButton.addItem(withTitle: item.0)
            timelinePopUpButton.lastItem?.representedObject = item.1
        }
    }

    private func selectRepresentedValue(_ value: String, in popUpButton: NSPopUpButton) {
        guard let item = popUpButton.itemArray.first(where: {
            ($0.representedObject as? String) == value
        }) else { return }
        popUpButton.select(item)
    }
}

struct TranscriptExportPanelAccessoryView: NSViewRepresentable {
    @ObservedObject var draft: TranscriptExportPanelDraft
    let onFormatChange: (TranscriptExportFormat, TranscriptExportFormat) -> Void

    func makeNSView(context: Context) -> TranscriptExportAccessoryNSView {
        TranscriptExportAccessoryNSView(draft: draft, onFormatChange: onFormatChange)
    }

    func updateNSView(_ nsView: TranscriptExportAccessoryNSView, context: Context) {
        nsView.synchronize(draft: draft, onFormatChange: onFormatChange)
    }
}
