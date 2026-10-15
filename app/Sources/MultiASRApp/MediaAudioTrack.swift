import Foundation

struct MediaAudioTrack: Identifiable, Codable, Equatable, Sendable {
    let index: Int
    let ordinal: Int
    let language: String?
    let codec: String?
    let channels: Int?
    var id: Int { index }

    var label: String {
        var values = ["音轨\(ordinal + 1)"]
        if let language, !language.isEmpty, language != "und" { values.append(language) }
        if let channels { values.append("\(channels)声道") }
        if let codec { values.append(codec) }
        return values.joined(separator: " · ")
    }

    static func decode(_ message: BackendMessage) -> [MediaAudioTrack] {
        let streams = message["streams"]?.arrayValue ?? []
        var seen: Set<Int> = []
        let audioStreams = streams.compactMap(\.objectValue).filter { stream in
            guard stream["type"]?.stringValue == "audio",
                  let index = stream["index"]?.intValue, index >= 0 else { return false }
            return seen.insert(index).inserted
        }
        return audioStreams.enumerated().compactMap { ordinal, stream in
            guard let index = stream["index"]?.intValue else { return nil }
            return MediaAudioTrack(index: index, ordinal: ordinal, language: stream["language"]?.stringValue, codec: stream["codecName"]?.stringValue, channels: stream["channels"]?.intValue)
        }
    }
}
