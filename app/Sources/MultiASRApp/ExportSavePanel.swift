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

struct TranscriptExportPanelAccessoryView: View {
    @ObservedObject var draft: TranscriptExportPanelDraft
    let onFormatChange: (TranscriptExportFormat, TranscriptExportFormat) -> Void

    var body: some View {
        Form {
            Picker(
                "格式",
                selection: Binding(
                    get: { draft.format },
                    set: { next in
                        let previous = draft.format
                        draft.format = next
                        onFormatChange(previous, next)
                    }
                )
            ) {
                ForEach(TranscriptExportFormat.available(hasWords: draft.hasWords)) { format in
                    Text(format.displayName).tag(format)
                }
            }
            Picker("时间轴", selection: $draft.timeline) {
                Text("保留原文件时间").tag("source")
                Text("选区从 00:00 开始").tag("selection")
            }
        }
        .formStyle(.grouped)
        .frame(width: 330)
        .fixedSize(horizontal: false, vertical: true)
    }
}
