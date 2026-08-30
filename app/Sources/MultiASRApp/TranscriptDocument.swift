import Foundation

struct WordTiming: Identifiable, Sendable, Equatable {
    let id: String
    var startSeconds: Double
    var endSeconds: Double
    let text: String
    var timingState: TranscriptTimingState = .aligned
}

struct TranscriptExportDocument: Encodable, Sendable {
    struct TimedText: Encodable, Sendable {
        let text: String
        let startSeconds: Double
        let endSeconds: Double
    }

    let sourcePath: String
    let modelID: String
    let text: String
    let selectionStartSeconds: Double
    let selectionEndSeconds: Double
    let segments: [TimedText]
    let words: [TimedText]?

    init(
        sourcePath: String,
        modelID: String,
        selectionStartSeconds: Double,
        selectionEndSeconds: Double,
        segments: [TranscriptSegment],
        words: [WordTiming]
    ) {
        self.sourcePath = sourcePath
        self.modelID = modelID
        text = segments.map(\.text).joined(separator: "\n")
        self.selectionStartSeconds = selectionStartSeconds
        self.selectionEndSeconds = selectionEndSeconds
        self.segments = segments.map {
            TimedText(text: $0.text, startSeconds: $0.startSeconds, endSeconds: $0.endSeconds)
        }
        self.words = words.isEmpty ? nil : words.map {
            TimedText(text: $0.text, startSeconds: $0.startSeconds, endSeconds: $0.endSeconds)
        }
    }

    func encodedData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}
