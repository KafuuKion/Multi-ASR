import Foundation

struct TranscriptImportPayload: Equatable, Sendable {
    var paragraphs: [ProjectParagraph]?
    var sentences: [ProjectSentence]?
    var words: [ProjectWord]?
    var selection: ProjectSelection?
}

enum TranscriptImportError: LocalizedError {
    case unsupportedFormat(String)
    case invalidContent(String)

    var errorDescription: String? {
        switch self {
        case let .unsupportedFormat(extensionName):
            "不支持导入 .\(extensionName) 文件。"
        case let .invalidContent(message):
            "转录文件无法读取：\(message)"
        }
    }
}

enum TranscriptImportParser {
    static let supportedExtensions = ["txt", "tsv", "json", "srt", "vtt"]

    static func parse(url: URL) throws -> TranscriptImportPayload {
        try parse(data: Data(contentsOf: url), fileExtension: url.pathExtension)
    }

    static func parse(data: Data, fileExtension: String) throws -> TranscriptImportPayload {
        let extensionName = fileExtension.lowercased()
        if extensionName == "json" {
            let project: ProjectDocument
            do {
                project = try ProjectDocument.decode(from: data)
            } catch DecodingError.dataCorrupted(let context) {
                throw TranscriptImportError.invalidContent(context.debugDescription)
            }
            return TranscriptImportPayload(
                paragraphs: project.paragraphs,
                sentences: project.sentences,
                words: project.words,
                selection: project.selection
            )
        }
        guard supportedExtensions.contains(extensionName) else {
            throw TranscriptImportError.unsupportedFormat(extensionName)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw TranscriptImportError.invalidContent("文件不是 UTF-8 文本。")
        }
        switch extensionName {
        case "tsv": return try parseTSV(text)
        case "srt", "vtt": return try parseCues(text)
        case "txt":
            let timed = try parseTimedText(text)
            return timed.paragraphs?.isEmpty == false ? timed : try parsePlainText(text)
        default:
            throw TranscriptImportError.unsupportedFormat(extensionName)
        }
    }

    private static func parsePlainText(_ text: String) throws -> TranscriptImportPayload {
        let lines = text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !lines.isEmpty else { throw TranscriptImportError.invalidContent("文件没有可导入的正文。") }
        return TranscriptImportPayload(
            paragraphs: lines.map { paragraph(text: $0, start: nil, end: nil) },
            sentences: [],
            words: nil,
            selection: nil
        )
    }

    private static func parseTimedText(_ text: String) throws -> TranscriptImportPayload {
        var paragraphs: [ProjectParagraph] = []
        for line in text.components(separatedBy: .newlines) {
            guard line.hasPrefix("["), let closing = line.firstIndex(of: "]") else { continue }
            let range = String(line[line.index(after: line.startIndex)..<closing])
            guard let (start, end) = parseRange(range) else { continue }
            let body = line[line.index(after: closing)...].trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty else { continue }
            paragraphs.append(paragraph(text: body, start: start, end: end))
        }
        return TranscriptImportPayload(paragraphs: paragraphs, sentences: [], words: nil, selection: nil)
    }

    private static func parseCues(_ text: String) throws -> TranscriptImportPayload {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var paragraphs: [ProjectParagraph] = []
        var index = 0
        while index < lines.count {
            guard lines[index].contains("-->") else { index += 1; continue }
            let rangeLine = lines[index]
            index += 1
            var body: [String] = []
            while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                body.append(lines[index])
                index += 1
            }
            guard let (start, end) = parseRange(rangeLine), !body.isEmpty else { continue }
            paragraphs.append(paragraph(text: body.joined(separator: "\n"), start: start, end: end))
        }
        guard !paragraphs.isEmpty else {
            throw TranscriptImportError.invalidContent("未找到有效的字幕时间段。")
        }
        return TranscriptImportPayload(paragraphs: paragraphs, sentences: [], words: nil, selection: nil)
    }

    private static func parseTSV(_ text: String) throws -> TranscriptImportPayload {
        var words: [ProjectWord] = []
        for (index, line) in text.components(separatedBy: .newlines).enumerated() {
            if index == 0, line.lowercased().hasPrefix("start\tend\t") { continue }
            guard !line.isEmpty else { continue }
            let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3,
                  let start = Double(fields[0]),
                  let end = Double(fields[1]),
                  end >= start else {
                throw TranscriptImportError.invalidContent("TSV 第 \(index + 1) 行时间无效。")
            }
            words.append(ProjectWord(
                id: UUID().uuidString,
                paragraphID: nil,
                sentenceID: nil,
                text: String(fields[2]),
                boundary: ProjectTextBoundary(startSeconds: start, endSeconds: end, state: .aligned)
            ))
        }
        guard !words.isEmpty else { throw TranscriptImportError.invalidContent("TSV 没有可导入的字词。") }
        return TranscriptImportPayload(paragraphs: nil, sentences: nil, words: words, selection: nil)
    }

    private static func paragraph(text: String, start: Double?, end: Double?) -> ProjectParagraph {
        ProjectParagraph(
            id: UUID().uuidString,
            text: text,
            language: "und",
            boundary: ProjectTextBoundary(
                startSeconds: start,
                endSeconds: end,
                state: start == nil || end == nil ? .unresolved : .aligned
            )
        )
    }

    private static func parseRange(_ value: String) -> (Double, Double)? {
        let parts = value.components(separatedBy: "-->")
        guard parts.count == 2,
              let start = parseTimestamp(parts[0]),
              let end = parseTimestamp(parts[1]),
              end >= start else { return nil }
        return (start, end)
    }

    private static func parseTimestamp(_ value: String) -> Double? {
        let cleaned = value.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = cleaned.split(separator: ":")
        guard parts.count == 3,
              let hours = Double(parts[0]),
              let minutes = Double(parts[1]),
              let seconds = Double(parts[2]),
              minutes >= 0, minutes < 60,
              seconds >= 0, seconds < 60 else { return nil }
        return hours * 3_600 + minutes * 60 + seconds
    }
}
