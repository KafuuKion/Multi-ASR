import Foundation

enum TranscriptTimingState: String, Codable, CaseIterable, Sendable {
    case aligned
    case manual
    case stale
    case unresolved
}

struct ProjectTextBoundary: Codable, Equatable, Sendable {
    var startSeconds: Double?
    var endSeconds: Double?
    var state: TranscriptTimingState

    static let unresolved = ProjectTextBoundary(
        startSeconds: nil,
        endSeconds: nil,
        state: .unresolved
    )
}

struct ProjectMediaReference: Codable, Equatable, Sendable {
    var path: String
    var displayName: String
    var durationSeconds: Double?
    var fileIdentifier: String?
    var audioStreamIndex: Int? = nil
}

struct ProjectSelection: Codable, Equatable, Sendable {
    var startSeconds: Double?
    var endSeconds: Double?
}

struct ProjectParagraph: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var text: String
    var language: String
    var boundary: ProjectTextBoundary
}

struct ProjectSentence: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var paragraphID: String
    var text: String
    var language: String
    var boundary: ProjectTextBoundary
}

struct ProjectWord: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var paragraphID: String?
    var sentenceID: String?
    var text: String
    var boundary: ProjectTextBoundary
}

struct TranscriptStructure: Equatable, Sendable {
    var paragraphs: [ProjectParagraph]
    var sentences: [ProjectSentence]
    var words: [ProjectWord]
}

struct ProjectDocument: Codable, Equatable, Sendable {
    static let formatIdentifier = "multi-asr-project"
    static let currentVersion = 3
    static let fileExtension = "asrproj"

    var format: String
    var version: Int
    var id: String
    var timeline: Timeline
    var media: ProjectMediaReference
    var language: String
    var selection: ProjectSelection
    var paragraphs: [ProjectParagraph]
    var sentences: [ProjectSentence]
    var words: [ProjectWord]?
    var karaoke: KaraokeProject?

    enum Timeline: String, Codable, Sendable {
        case originalFile = "original-file"
    }

    init(
        id: String,
        media: ProjectMediaReference,
        language: String,
        selection: ProjectSelection,
        paragraphs: [ProjectParagraph],
        sentences: [ProjectSentence],
        words: [ProjectWord]?,
        karaoke: KaraokeProject? = nil
    ) {
        format = Self.formatIdentifier
        version = Self.currentVersion
        self.id = id
        timeline = .originalFile
        self.media = media
        self.language = language
        self.selection = selection
        self.paragraphs = paragraphs
        self.sentences = sentences
        self.words = words
        self.karaoke = karaoke
    }

    func relinkingMedia(to url: URL, durationSeconds: Double? = nil) -> ProjectDocument {
        var copy = self
        copy.media.path = url.standardizedFileURL.path
        copy.media.displayName = url.lastPathComponent
        if let durationSeconds {
            copy.media.durationSeconds = durationSeconds
        }
        return copy
    }

    func encodedData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    static func decode(from data: Data) throws -> ProjectDocument {
        try JSONDecoder().decode(ProjectDocument.self, from: data)
    }

    private enum CodingKeys: String, CodingKey {
        case format
        case version
        case id
        case timeline
        case media
        case language
        case selection
        case paragraphs
        case sentences
        case words
        case karaoke
        case sourcePath
        case selectionStartSeconds
        case selectionEndSeconds
        case segments
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.formatIdentifier, forKey: .format)
        try container.encode(Self.currentVersion, forKey: .version)
        try container.encode(id, forKey: .id)
        try container.encode(Timeline.originalFile, forKey: .timeline)
        try container.encode(media, forKey: .media)
        try container.encode(language, forKey: .language)
        try container.encode(selection, forKey: .selection)
        try container.encode(paragraphs, forKey: .paragraphs)
        try container.encode(sentences, forKey: .sentences)
        try container.encodeIfPresent(words, forKey: .words)
        try container.encodeIfPresent(karaoke, forKey: .karaoke)
    }

    private struct LegacyTimedText: Decodable {
        let id: String?
        let text: String
        let startSeconds: Double?
        let endSeconds: Double?
        let language: String?
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if try container.decodeIfPresent(String.self, forKey: .format) == Self.formatIdentifier {
            let decodedVersion = try container.decode(Int.self, forKey: .version)
            guard (1...Self.currentVersion).contains(decodedVersion) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .version,
                    in: container,
                    debugDescription: "Unsupported multi-asr-project version: \(decodedVersion)"
                )
            }
            let decodedTimeline = try container.decode(Timeline.self, forKey: .timeline)
            guard decodedTimeline == .originalFile else {
                throw DecodingError.dataCorruptedError(
                    forKey: .timeline,
                    in: container,
                    debugDescription: "Project timestamps must use the original-file timeline."
                )
            }
            format = Self.formatIdentifier
            version = decodedVersion
            id = try container.decode(String.self, forKey: .id)
            timeline = decodedTimeline
            media = try container.decode(ProjectMediaReference.self, forKey: .media)
            language = try container.decode(String.self, forKey: .language)
            selection = try container.decode(ProjectSelection.self, forKey: .selection)
            paragraphs = try container.decode([ProjectParagraph].self, forKey: .paragraphs)
            sentences = try container.decode([ProjectSentence].self, forKey: .sentences)
            words = try container.decodeIfPresent([ProjectWord].self, forKey: .words)
            karaoke = try container.decodeIfPresent(KaraokeProject.self, forKey: .karaoke)
            return
        }

        let sourcePath = try container.decode(String.self, forKey: .sourcePath)
        let legacySegments = try container.decodeIfPresent([LegacyTimedText].self, forKey: .segments) ?? []
        let legacyWords = try container.decodeIfPresent([LegacyTimedText].self, forKey: .words)
        let documentLanguage = legacySegments.compactMap(\.language).first ?? "und"

        format = Self.formatIdentifier
        version = Self.currentVersion
        id = UUID().uuidString
        timeline = .originalFile
        media = ProjectMediaReference(
            path: sourcePath,
            displayName: URL(fileURLWithPath: sourcePath).lastPathComponent,
            durationSeconds: nil,
            fileIdentifier: nil
        )
        language = documentLanguage
        selection = ProjectSelection(
            startSeconds: try container.decodeIfPresent(Double.self, forKey: .selectionStartSeconds),
            endSeconds: try container.decodeIfPresent(Double.self, forKey: .selectionEndSeconds)
        )

        paragraphs = legacySegments.map { segment in
            ProjectParagraph(
                id: segment.id ?? UUID().uuidString,
                text: segment.text,
                language: segment.language ?? documentLanguage,
                boundary: Self.legacyBoundary(start: segment.startSeconds, end: segment.endSeconds)
            )
        }
        sentences = paragraphs.map { paragraph in
            ProjectSentence(
                id: UUID().uuidString,
                paragraphID: paragraph.id,
                text: paragraph.text,
                language: paragraph.language,
                boundary: .unresolved
            )
        }

        if let legacyWords {
            words = legacyWords.map { word in
                let paragraph = paragraphs.first { paragraph in
                    guard let wordStart = word.startSeconds,
                          let paragraphStart = paragraph.boundary.startSeconds,
                          let paragraphEnd = paragraph.boundary.endSeconds else { return false }
                    return wordStart >= paragraphStart && wordStart <= paragraphEnd
                }
                let sentence = sentences.first { $0.paragraphID == paragraph?.id }
                return ProjectWord(
                    id: word.id ?? UUID().uuidString,
                    paragraphID: paragraph?.id,
                    sentenceID: sentence?.id,
                    text: word.text,
                    boundary: Self.legacyBoundary(start: word.startSeconds, end: word.endSeconds)
                )
            }
        } else {
            words = nil
        }
        karaoke = nil
    }

    private static func legacyBoundary(start: Double?, end: Double?) -> ProjectTextBoundary {
        guard let start, let end else { return .unresolved }
        return ProjectTextBoundary(startSeconds: start, endSeconds: end, state: .aligned)
    }
}
