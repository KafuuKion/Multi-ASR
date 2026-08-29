import Foundation

struct SentenceProjection: Identifiable, Sendable {
    let id: String
    let segmentID: String
    let textRange: NSRange
    let text: String
    let words: [WordTiming]

    var startSeconds: Double? { words.first?.startSeconds }
    var endSeconds: Double? { words.last?.endSeconds }
}

enum SentenceProjectionBuilder {
    private static let terminators = CharacterSet(charactersIn: "。！？.!?；;：:\n\r")
    private static let ignoredCharacters = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)

    static func build(
        segments: [TranscriptSegment],
        words: [WordTiming]
    ) -> [SentenceProjection] {
        var projections: [SentenceProjection] = []
        var wordIndex = 0

        for segment in segments {
            for range in sentenceRanges(in: segment.text) {
                let text = (segment.text as NSString).substring(with: range)
                let targetCount = comparableCharacterCount(text)
                var assignedWords: [WordTiming] = []
                var assignedCount = 0

                while wordIndex < words.count {
                    let word = words[wordIndex]
                    let wordCount = comparableCharacterCount(word.text)
                    if assignedCount >= targetCount, wordCount > 0, !assignedWords.isEmpty {
                        break
                    }
                    assignedWords.append(word)
                    assignedCount += wordCount
                    wordIndex += 1
                }

                projections.append(
                    SentenceProjection(
                        id: "\(segment.id):\(range.location)",
                        segmentID: segment.id,
                        textRange: range,
                        text: text,
                        words: assignedWords
                    )
                )
            }
        }

        if wordIndex < words.count, let last = projections.popLast() {
            projections.append(
                SentenceProjection(
                    id: last.id,
                    segmentID: last.segmentID,
                    textRange: last.textRange,
                    text: last.text,
                    words: last.words + words[wordIndex...]
                )
            )
        }
        return projections
    }

    static func sentenceRanges(in text: String) -> [NSRange] {
        let source = text as NSString
        guard source.length > 0 else { return [] }
        var ranges: [NSRange] = []
        var start = 0

        for index in 0..<source.length {
            guard let scalar = UnicodeScalar(source.character(at: index)) else { continue }
            if terminators.contains(scalar) {
                appendTrimmedRange(NSRange(location: start, length: index + 1 - start), in: source, to: &ranges)
                start = index + 1
            }
        }
        if start < source.length {
            appendTrimmedRange(NSRange(location: start, length: source.length - start), in: source, to: &ranges)
        }
        return ranges
    }

    private static func appendTrimmedRange(
        _ range: NSRange,
        in source: NSString,
        to ranges: inout [NSRange]
    ) {
        var lower = range.location
        var upper = NSMaxRange(range)
        while lower < upper,
              let scalar = UnicodeScalar(source.character(at: lower)),
              CharacterSet.whitespacesAndNewlines.contains(scalar) {
            lower += 1
        }
        while upper > lower,
              let scalar = UnicodeScalar(source.character(at: upper - 1)),
              CharacterSet.whitespacesAndNewlines.contains(scalar) {
            upper -= 1
        }
        if upper > lower {
            ranges.append(NSRange(location: lower, length: upper - lower))
        }
    }

    private static func comparableCharacterCount(_ text: String) -> Int {
        text.unicodeScalars.reduce(into: 0) { count, scalar in
            if !ignoredCharacters.contains(scalar) { count += 1 }
        }
    }
}
