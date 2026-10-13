import Foundation

enum RevisionParagraphChangeKind: String, Sendable {
    case added, deleted, changed, unchanged

    var label: String {
        switch self {
        case .added: "新增"
        case .deleted: "删除"
        case .changed: "修改"
        case .unchanged: "未修改"
        }
    }
}

enum RevisionChangeAspect: String, Sendable {
    case text = "正文"
    case language = "语言"
    case timing = "段落时间"
    case sentences = "句子结构或时间"
    case words = "字词结构或时间"
    case order = "段落顺序"
}

struct RevisionParagraphChange: Identifiable, Sendable {
    let id: String
    let kind: RevisionParagraphChangeKind
    let historical: ProjectParagraph?
    let current: ProjectParagraph?
    let historicalPosition: Int?
    let currentPosition: Int?
    let aspects: [RevisionChangeAspect]
}

/// Changes describe the current working copy relative to the selected historical snapshot.
/// Stable paragraph IDs, rather than text similarity or quadratic character diffs, determine ownership.
struct RevisionComparison: Sendable {
    let paragraphs: [RevisionParagraphChange]
    let unassignedWordChangeCount: Int

    var addedCount: Int { paragraphs.filter { $0.kind == .added }.count }
    var deletedCount: Int { paragraphs.filter { $0.kind == .deleted }.count }
    var modifiedCount: Int { paragraphs.filter { $0.kind == .changed }.count }
    var unchangedCount: Int { paragraphs.filter { $0.kind == .unchanged }.count }
    var affectedCount: Int { addedCount + deletedCount + modifiedCount }

    init(historical: TranscriptStructure, current: TranscriptStructure, compareFullStructure: Bool = true) {
        let historicalByID = Dictionary(historical.paragraphs.enumerated().map { ($0.element.id, $0) }, uniquingKeysWith: { first, _ in first })
        let currentByID = Dictionary(current.paragraphs.enumerated().map { ($0.element.id, $0) }, uniquingKeysWith: { first, _ in first })
        let historicalSentences = Dictionary(grouping: historical.sentences, by: \.paragraphID)
        let currentSentences = Dictionary(grouping: current.sentences, by: \.paragraphID)
        let historicalWords = Self.groupWords(historical)
        let currentWords = Self.groupWords(current)
        // Inserting or deleting a paragraph must not count every later paragraph as reordered.
        let historicalSharedOrder = Dictionary(uniqueKeysWithValues: historical.paragraphs.filter { currentByID[$0.id] != nil }.enumerated().map { ($0.element.id, $0.offset) })
        let currentSharedOrder = Dictionary(uniqueKeysWithValues: current.paragraphs.filter { historicalByID[$0.id] != nil }.enumerated().map { ($0.element.id, $0.offset) })
        var changes: [RevisionParagraphChange] = []
        for (position, paragraph) in current.paragraphs.enumerated() {
            guard let (oldPosition, old) = historicalByID[paragraph.id] else {
                changes.append(RevisionParagraphChange(id: paragraph.id, kind: .added, historical: nil, current: paragraph, historicalPosition: nil, currentPosition: position, aspects: []))
                continue
            }
            var aspects: [RevisionChangeAspect] = []
            if old.text != paragraph.text { aspects.append(.text) }
            if old.language != paragraph.language { aspects.append(.language) }
            if old.boundary != paragraph.boundary { aspects.append(.timing) }
            if historicalSharedOrder[paragraph.id] != currentSharedOrder[paragraph.id] { aspects.append(.order) }
            if compareFullStructure {
                if (historicalSentences[paragraph.id] ?? []) != (currentSentences[paragraph.id] ?? []) { aspects.append(.sentences) }
                if (historicalWords.owned[paragraph.id] ?? []) != (currentWords.owned[paragraph.id] ?? []) { aspects.append(.words) }
            }
            changes.append(RevisionParagraphChange(id: paragraph.id, kind: aspects.isEmpty ? .unchanged : .changed, historical: old, current: paragraph, historicalPosition: oldPosition, currentPosition: position, aspects: aspects))
        }
        for (position, paragraph) in historical.paragraphs.enumerated() where currentByID[paragraph.id] == nil {
            changes.append(RevisionParagraphChange(id: paragraph.id, kind: .deleted, historical: paragraph, current: nil, historicalPosition: position, currentPosition: nil, aspects: []))
        }
        paragraphs = changes
        unassignedWordChangeCount = compareFullStructure ? Self.changedWords(historicalWords.unassigned, currentWords.unassigned) : 0
    }

    private static func groupWords(_ structure: TranscriptStructure) -> (owned: [String: [ProjectWord]], unassigned: [ProjectWord]) {
        let sentenceOwners = Dictionary(structure.sentences.map { ($0.id, $0.paragraphID) }, uniquingKeysWith: { first, _ in first })
        let paragraphIDs = Set(structure.paragraphs.map(\.id))
        var owned: [String: [ProjectWord]] = [:]
        var unassigned: [ProjectWord] = []
        for word in structure.words {
            let owner = word.paragraphID ?? word.sentenceID.flatMap { sentenceOwners[$0] }
            if let owner, paragraphIDs.contains(owner) {
                owned[owner, default: []].append(word)
            } else {
                unassigned.append(word)
            }
        }
        return (owned, unassigned)
    }

    private static func changedWords(_ historical: [ProjectWord], _ current: [ProjectWord]) -> Int {
        let before = Dictionary(historical.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let after = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }.count
    }
}

struct RevisionComparisonPreview: Sendable {
    let documentID: String
    let revision: RevisionSummary
    let comparison: RevisionComparison
    let structureVersion: Int
    let canRestore: Bool
}

extension TranscriptStructure {
    /// Overlay unsaved edits without creating inferred sentences or discarding unresolved words.
    func overlayWorkingCopy(segments: [TranscriptSegment], words currentWords: [WordTiming], sentenceBoundaries: [String: ProjectTextBoundary]) -> TranscriptStructure {
        let savedParagraphs = Dictionary(paragraphs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let currentParagraphs = segments.map { segment in
            ProjectParagraph(id: segment.id, text: segment.text, language: segment.language, boundary: ProjectTextBoundary(startSeconds: segment.timingState == .unresolved ? nil : segment.startSeconds, endSeconds: segment.timingState == .unresolved ? nil : segment.endSeconds, state: segment.timingState))
        }
        let currentParagraphByID = Dictionary(currentParagraphs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let validParagraphIDs = Set(currentParagraphByID.keys)
        let updatedSentences = sentences.filter { validParagraphIDs.contains($0.paragraphID) }.map { sentence in
            var updated = sentence
            if let boundary = sentenceBoundaries[sentence.id] { updated.boundary = boundary }
            return updated
        }
        let currentWordsByID = Dictionary(currentWords.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var consumed = Set<String>()
        var updatedWords: [ProjectWord] = []
        for saved in words {
            if let current = currentWordsByID[saved.id] {
                var updated = saved
                updated.text = current.text
                updated.boundary = ProjectTextBoundary(startSeconds: current.startSeconds, endSeconds: current.endSeconds, state: current.timingState)
                updatedWords.append(updated)
                consumed.insert(current.id)
            } else if saved.boundary.startSeconds == nil || saved.boundary.endSeconds == nil {
                let ownerUnchanged = saved.paragraphID.map { owner in savedParagraphs[owner]?.text == currentParagraphByID[owner]?.text && validParagraphIDs.contains(owner) } ?? true
                if ownerUnchanged { updatedWords.append(saved) }
            }
        }
        for current in currentWords where !consumed.contains(current.id) {
            updatedWords.append(ProjectWord(id: current.id, paragraphID: nil, sentenceID: nil, text: current.text, boundary: ProjectTextBoundary(startSeconds: current.startSeconds, endSeconds: current.endSeconds, state: current.timingState)))
        }
        return TranscriptStructure(paragraphs: currentParagraphs, sentences: updatedSentences, words: updatedWords)
    }
}
