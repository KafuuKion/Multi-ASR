import Foundation

struct KaraokeProject: Codable, Equatable, Sendable {
    var lines: [KaraokeLine]
    var units: [KaraokeUnit]
    var singers: [KaraokeSinger]
    var style: KaraokeStyle
    var preview: KaraokePreviewSettings

    static let empty = KaraokeProject(
        lines: [],
        units: [],
        singers: [.defaultSinger],
        style: .default,
        preview: .default
    )

    func units(for lineID: String) -> [KaraokeUnit] {
        units.filter { $0.lineID == lineID }.sorted {
            ($0.boundary.startSeconds ?? .greatestFiniteMagnitude)
                < ($1.boundary.startSeconds ?? .greatestFiniteMagnitude)
        }
    }
}

struct KaraokeLine: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var text: String
    var language: String
    var singerID: String
    var boundary: ProjectTextBoundary
}

enum KaraokeUnitLevel: String, Codable, CaseIterable, Identifiable, Sendable {
    case word
    case syllable

    var id: String { rawValue }
    var label: String { self == .word ? "词" : "音节" }
}

struct KaraokeUnit: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var lineID: String
    var text: String
    var ruby: String
    var romanization: String
    var level: KaraokeUnitLevel
    var boundary: ProjectTextBoundary
}

enum KaraokePaintKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case solid
    case linearGradient

    var id: String { rawValue }
    var label: String { self == .solid ? "实色" : "渐变" }
}

struct KaraokeGradientStop: Codable, Equatable, Sendable {
    var colorHex: String
    var location: Double
}

struct KaraokePaint: Codable, Equatable, Sendable {
    var kind: KaraokePaintKind
    var solidColorHex: String
    var gradientStops: [KaraokeGradientStop]
    var angleDegrees: Double

    static func solid(_ colorHex: String) -> KaraokePaint {
        KaraokePaint(
            kind: .solid,
            solidColorHex: KaraokePaletteGenerator.normalizedHex(colorHex),
            gradientStops: [],
            angleDegrees: 0
        )
    }

    static func gradient(
        _ first: String,
        _ second: String,
        angleDegrees: Double = 90
    ) -> KaraokePaint {
        KaraokePaint(
            kind: .linearGradient,
            solidColorHex: KaraokePaletteGenerator.normalizedHex(first),
            gradientStops: [
                KaraokeGradientStop(
                    colorHex: KaraokePaletteGenerator.normalizedHex(first),
                    location: 0
                ),
                KaraokeGradientStop(
                    colorHex: KaraokePaletteGenerator.normalizedHex(second),
                    location: 1
                ),
            ],
            angleDegrees: angleDegrees
        )
    }

    var representativeColorHex: String {
        if kind == .solid { return KaraokePaletteGenerator.normalizedHex(solidColorHex) }
        return KaraokePaletteGenerator.normalizedHex(
            gradientStops.sorted(by: { $0.location < $1.location }).first?.colorHex
                ?? solidColorHex
        )
    }
}

struct KaraokeOutlineStyle: Codable, Equatable, Sendable {
    var width: Double
    var paint: KaraokePaint
}

struct KaraokeShadowStyle: Codable, Equatable, Sendable {
    var distance: Double
    var angleDegrees: Double
    var blurRadius: Double
    var gamma: Double
    var paint: KaraokePaint
}

enum KaraokeVocalState: String, CaseIterable, Identifiable, Sendable {
    case unsung
    case sung

    var id: String { rawValue }
    var label: String { self == .unsung ? "未唱状态" : "已唱状态" }
}

struct KaraokeVisualState: Codable, Equatable, Sendable {
    var fill: KaraokePaint
    var outline: KaraokeOutlineStyle
    var shadow: KaraokeShadowStyle
}

struct KaraokeSinger: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var name: String
    var accentColorHex: String
    var automaticallyDerivesPalette: Bool
    var unsungStyle: KaraokeVisualState
    var sungStyle: KaraokeVisualState

    var baseColorHex: String {
        get { unsungStyle.fill.representativeColorHex }
        set { unsungStyle.fill = .solid(newValue) }
    }

    var wipeColorHex: String {
        get { sungStyle.fill.representativeColorHex }
        set {
            accentColorHex = KaraokePaletteGenerator.normalizedHex(newValue)
            sungStyle.fill = .solid(newValue)
        }
    }

    init(
        id: String,
        name: String,
        accentColorHex: String,
        automaticallyDerivesPalette: Bool = true,
        unsungStyle: KaraokeVisualState? = nil,
        sungStyle: KaraokeVisualState? = nil
    ) {
        let palette = KaraokePaletteGenerator.palette(accentHex: accentColorHex)
        self.id = id
        self.name = name
        self.accentColorHex = KaraokePaletteGenerator.normalizedHex(accentColorHex)
        self.automaticallyDerivesPalette = automaticallyDerivesPalette
        self.unsungStyle = unsungStyle ?? palette.unsung
        self.sungStyle = sungStyle ?? palette.sung
    }

    init(id: String, name: String, baseColorHex: String, wipeColorHex: String) {
        let palette = KaraokePaletteGenerator.palette(accentHex: wipeColorHex)
        self.init(
            id: id,
            name: name,
            accentColorHex: wipeColorHex,
            automaticallyDerivesPalette: true,
            unsungStyle: KaraokeVisualState(
                fill: .solid(baseColorHex),
                outline: palette.unsung.outline,
                shadow: palette.unsung.shadow
            ),
            sungStyle: KaraokeVisualState(
                fill: .solid(wipeColorHex),
                outline: palette.sung.outline,
                shadow: palette.sung.shadow
            )
        )
    }

    mutating func recalculatePalette() {
        let palette = KaraokePaletteGenerator.palette(accentHex: accentColorHex)
        unsungStyle = palette.unsung
        sungStyle = palette.sung
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case baseColorHex
        case wipeColorHex
        case accentColorHex
        case automaticallyDerivesPalette
        case unsungStyle
        case sungStyle
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(String.self, forKey: .id)
        let name = try container.decode(String.self, forKey: .name)
        let legacyBase = try container.decodeIfPresent(String.self, forKey: .baseColorHex)
            ?? "#E7EEEE"
        let legacyWipe = try container.decodeIfPresent(String.self, forKey: .wipeColorHex)
            ?? "#35C7C3"
        let accent = try container.decodeIfPresent(String.self, forKey: .accentColorHex)
            ?? legacyWipe
        let palette = KaraokePaletteGenerator.palette(accentHex: accent)
        self.id = id
        self.name = name
        accentColorHex = KaraokePaletteGenerator.normalizedHex(accent)
        automaticallyDerivesPalette = try container.decodeIfPresent(
            Bool.self,
            forKey: .automaticallyDerivesPalette
        ) ?? true
        unsungStyle = try container.decodeIfPresent(
            KaraokeVisualState.self,
            forKey: .unsungStyle
        ) ?? KaraokeVisualState(
            fill: .solid(legacyBase),
            outline: palette.unsung.outline,
            shadow: palette.unsung.shadow
        )
        sungStyle = try container.decodeIfPresent(
            KaraokeVisualState.self,
            forKey: .sungStyle
        ) ?? KaraokeVisualState(
            fill: .solid(legacyWipe),
            outline: palette.sung.outline,
            shadow: palette.sung.shadow
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(baseColorHex, forKey: .baseColorHex)
        try container.encode(wipeColorHex, forKey: .wipeColorHex)
        try container.encode(accentColorHex, forKey: .accentColorHex)
        try container.encode(automaticallyDerivesPalette, forKey: .automaticallyDerivesPalette)
        try container.encode(unsungStyle, forKey: .unsungStyle)
        try container.encode(sungStyle, forKey: .sungStyle)
    }

    static let defaultSinger = KaraokeSinger(
        id: "lead",
        name: "主唱",
        accentColorHex: "#35C7C3"
    )
}

struct KaraokePaletteGenerator {
    static func normalizedHex(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard value.count == 6,
              UInt64(value, radix: 16) != nil else { return "#35C7C3" }
        return "#" + value.uppercased()
    }

    static func palette(
        accentHex: String
    ) -> (unsung: KaraokeVisualState, sung: KaraokeVisualState) {
        let accent = normalizedHex(accentHex)
        let hsl = hslComponents(accent)
        let pale = hex(hue: hsl.hue, saturation: 0.14, lightness: 0.90)
        let outline = hex(
            hue: hsl.hue,
            saturation: min(max(hsl.saturation * 0.72, 0.34), 0.68),
            lightness: 0.18
        )
        let shadow = hex(
            hue: hsl.hue,
            saturation: min(max(hsl.saturation * 0.58, 0.28), 0.58),
            lightness: 0.08
        )
        let outlineStyle = KaraokeOutlineStyle(width: 3, paint: .solid(outline))
        let shadowStyle = KaraokeShadowStyle(
            distance: 2,
            angleDegrees: 90,
            blurRadius: 2,
            gamma: 1,
            paint: .solid(shadow)
        )
        return (
            KaraokeVisualState(
                fill: .solid(pale),
                outline: outlineStyle,
                shadow: shadowStyle
            ),
            KaraokeVisualState(
                fill: .solid(accent),
                outline: outlineStyle,
                shadow: shadowStyle
            )
        )
    }

    private static func rgb(_ hex: String) -> (Double, Double, Double) {
        let value = normalizedHex(hex).dropFirst()
        let raw = UInt64(value, radix: 16) ?? 0x35C7C3
        return (
            Double((raw >> 16) & 0xFF) / 255,
            Double((raw >> 8) & 0xFF) / 255,
            Double(raw & 0xFF) / 255
        )
    }

    private static func hslComponents(
        _ hex: String
    ) -> (hue: Double, saturation: Double, lightness: Double) {
        let (red, green, blue) = rgb(hex)
        let maximum = max(red, green, blue)
        let minimum = min(red, green, blue)
        let delta = maximum - minimum
        let lightness = (maximum + minimum) / 2
        guard delta > 0 else { return (0, 0, lightness) }
        let saturation = delta / (1 - abs(2 * lightness - 1))
        let rawHue: Double
        if maximum == red {
            rawHue = ((green - blue) / delta).truncatingRemainder(dividingBy: 6)
        } else if maximum == green {
            rawHue = (blue - red) / delta + 2
        } else {
            rawHue = (red - green) / delta + 4
        }
        let hue = (rawHue / 6).truncatingRemainder(dividingBy: 1)
        return (hue < 0 ? hue + 1 : hue, saturation, lightness)
    }

    private static func hex(hue: Double, saturation: Double, lightness: Double) -> String {
        let chroma = (1 - abs(2 * lightness - 1)) * saturation
        let sector = hue * 6
        let intermediate = chroma * (1 - abs(sector.truncatingRemainder(dividingBy: 2) - 1))
        let tuple: (Double, Double, Double)
        switch sector {
        case 0..<1: tuple = (chroma, intermediate, 0)
        case 1..<2: tuple = (intermediate, chroma, 0)
        case 2..<3: tuple = (0, chroma, intermediate)
        case 3..<4: tuple = (0, intermediate, chroma)
        case 4..<5: tuple = (intermediate, 0, chroma)
        default: tuple = (chroma, 0, intermediate)
        }
        let match = lightness - chroma / 2
        let red = Int(((tuple.0 + match) * 255).rounded())
        let green = Int(((tuple.1 + match) * 255).rounded())
        let blue = Int(((tuple.2 + match) * 255).rounded())
        return String(format: "#%02X%02X%02X", red, green, blue)
    }
}

enum KaraokeVerticalPosition: String, Codable, CaseIterable, Identifiable, Sendable {
    case top
    case center
    case bottom

    var id: String { rawValue }
    var label: String {
        switch self {
        case .top: "顶部"
        case .center: "中央"
        case .bottom: "底部"
        }
    }

    var assAlignment: Int {
        switch self {
        case .top: 8
        case .center: 5
        case .bottom: 2
        }
    }
}

struct KaraokeStyle: Codable, Equatable, Sendable {
    var fontName: String
    var fontSize: Double
    var isBold: Bool
    var outlineWidth: Double
    var shadowDepth: Double
    var verticalPosition: KaraokeVerticalPosition
    var marginVertical: Int

    static let `default` = KaraokeStyle(
        fontName: "Hiragino Sans",
        fontSize: 42,
        isBold: true,
        outlineWidth: 3,
        shadowDepth: 1,
        verticalPosition: .bottom,
        marginVertical: 60
    )
}

struct KaraokePreviewSettings: Codable, Equatable, Sendable {
    var showsRuby: Bool
    var showsRomanization: Bool
    var showsSafeArea: Bool

    static let `default` = KaraokePreviewSettings(
        showsRuby: true,
        showsRomanization: false,
        showsSafeArea: false
    )
}

struct KaraokeRevisionSummary: Identifiable, Sendable {
    let id: String
    let createdAt: Date
    let reason: String
    let lineCount: Int
}

enum KaraokeImportError: LocalizedError {
    case unsupportedFormat
    case invalidFile(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat:
            "仅支持 TXT、LRC、ASS 和歌词 JSON。"
        case let .invalidFile(message):
            "歌词文件无法读取：\(message)"
        }
    }
}

enum KaraokeImportParser {
    static func parse(url: URL) throws -> KaraokeProject {
        let data = try Data(contentsOf: url)
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "json", "karaoke":
            do { return try JSONDecoder().decode(KaraokeProject.self, from: data) }
            catch { throw KaraokeImportError.invalidFile(error.localizedDescription) }
        case "lrc":
            return parseLRC(String(decoding: data, as: UTF8.self))
        case "ass", "ssa":
            return parseASS(String(decoding: data, as: UTF8.self))
        case "txt":
            return parseTXT(String(decoding: data, as: UTF8.self))
        default:
            throw KaraokeImportError.unsupportedFormat
        }
    }

    static func parseTXT(_ text: String) -> KaraokeProject {
        var project = KaraokeProject.empty
        let timedPattern = try? NSRegularExpression(
            pattern: #"^\[([^\]]+)\s*-->\s*([^\]]+)\]\s*(.*)$"#
        )
        project.lines = text.components(separatedBy: .newlines).compactMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let match = timedPattern?.firstMatch(in: trimmed, range: range),
               let startRange = Range(match.range(at: 1), in: trimmed),
               let endRange = Range(match.range(at: 2), in: trimmed),
               let textRange = Range(match.range(at: 3), in: trimmed),
               let start = assTimestamp(String(trimmed[startRange])),
               let end = assTimestamp(String(trimmed[endRange])),
               end >= start {
                return KaraokeLine(
                    id: UUID().uuidString,
                    text: String(trimmed[textRange]),
                    language: "und",
                    singerID: KaraokeSinger.defaultSinger.id,
                    boundary: ProjectTextBoundary(startSeconds: start, endSeconds: end, state: .aligned)
                )
            }
            return KaraokeLine(
                id: UUID().uuidString,
                text: trimmed,
                language: "und",
                singerID: KaraokeSinger.defaultSinger.id,
                boundary: .unresolved
            )
        }
        return project
    }

    static func parseLRC(_ text: String) -> KaraokeProject {
        var project = KaraokeProject.empty
        let linePattern = try? NSRegularExpression(pattern: #"^\[(\d+):(\d+(?:\.\d+)?)\](.*)$"#)
        let unitPattern = try? NSRegularExpression(pattern: #"<(\d+):(\d+(?:\.\d+)?)>([^<]+)"#)
        var parsed: [(line: KaraokeLine, units: [KaraokeUnit])] = []
        for raw in text.components(separatedBy: .newlines) {
            let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
            guard let match = linePattern?.firstMatch(in: raw, range: range),
                  let minuteRange = Range(match.range(at: 1), in: raw),
                  let secondRange = Range(match.range(at: 2), in: raw),
                  let bodyRange = Range(match.range(at: 3), in: raw),
                  let minutes = Double(raw[minuteRange]),
                  let seconds = Double(raw[secondRange]) else { continue }
            let start = minutes * 60 + seconds
            let body = String(raw[bodyRange])
            let lineID = UUID().uuidString
            var units: [KaraokeUnit] = []
            unitPattern?.enumerateMatches(
                in: body,
                range: NSRange(body.startIndex..<body.endIndex, in: body)
            ) { match, _, _ in
                guard let match,
                      let minuteRange = Range(match.range(at: 1), in: body),
                      let secondRange = Range(match.range(at: 2), in: body),
                      let textRange = Range(match.range(at: 3), in: body),
                      let minutes = Double(body[minuteRange]),
                      let seconds = Double(body[secondRange]) else { return }
                units.append(
                    KaraokeUnit(
                        id: UUID().uuidString,
                        lineID: lineID,
                        text: String(body[textRange]),
                        ruby: "",
                        romanization: "",
                        level: .word,
                        boundary: ProjectTextBoundary(
                            startSeconds: minutes * 60 + seconds,
                            endSeconds: nil,
                            state: .aligned
                        )
                    )
                )
            }
            let visibleText = units.isEmpty
                ? body.trimmingCharacters(in: .whitespaces)
                : units.map(\.text).joined()
            parsed.append((
                KaraokeLine(
                    id: lineID,
                    text: visibleText,
                    language: "und",
                    singerID: KaraokeSinger.defaultSinger.id,
                    boundary: ProjectTextBoundary(startSeconds: start, endSeconds: nil, state: .aligned)
                ),
                units
            ))
        }
        for index in parsed.indices {
            let nextStart = index + 1 < parsed.count
                ? parsed[index + 1].line.boundary.startSeconds
                : nil
            parsed[index].line.boundary.endSeconds = nextStart
            if nextStart == nil { parsed[index].line.boundary.state = .unresolved }
            for unitIndex in parsed[index].units.indices {
                let nextUnitStart = unitIndex + 1 < parsed[index].units.count
                    ? parsed[index].units[unitIndex + 1].boundary.startSeconds
                    : nextStart
                parsed[index].units[unitIndex].boundary.endSeconds = nextUnitStart
                if nextUnitStart == nil { parsed[index].units[unitIndex].boundary.state = .unresolved }
            }
        }
        project.lines = parsed.map(\.line)
        project.units = parsed.flatMap(\.units)
        return project
    }

    static func parseASS(_ text: String) -> KaraokeProject {
        var project = KaraokeProject.empty
        var styles: [String: (KaraokeSinger, KaraokeStyle)] = [:]
        for raw in text.components(separatedBy: .newlines) where raw.hasPrefix("Style:") {
            let fields = raw.dropFirst("Style:".count)
                .split(separator: ",", maxSplits: 22, omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
            guard fields.count >= 22 else { continue }
            let styleName = fields[0]
            let singerID = "ass-" + styleName.replacingOccurrences(
                of: #"[^A-Za-z0-9_-]"#, with: "-", options: .regularExpression
            )
            let singer = KaraokeSinger(
                id: singerID,
                name: styleName,
                baseColorHex: hexFromASSColor(fields[4]) ?? "#F5F7F8",
                wipeColorHex: hexFromASSColor(fields[3]) ?? "#35C7C3"
            )
            let alignment = Int(fields[18]) ?? 2
            let position: KaraokeVerticalPosition = alignment >= 7
                ? .top : (alignment >= 4 ? .center : .bottom)
            let importedStyle = KaraokeStyle(
                fontName: fields[1].isEmpty ? KaraokeStyle.default.fontName : fields[1],
                fontSize: Double(fields[2]) ?? KaraokeStyle.default.fontSize,
                isBold: (Int(fields[7]) ?? 0) != 0,
                outlineWidth: Double(fields[16]) ?? KaraokeStyle.default.outlineWidth,
                shadowDepth: Double(fields[17]) ?? KaraokeStyle.default.shadowDepth,
                verticalPosition: position,
                marginVertical: Int(fields[21]) ?? KaraokeStyle.default.marginVertical
            )
            styles[styleName] = (singer, importedStyle)
        }
        if !styles.isEmpty {
            project.singers = styles.values.map(\.0).sorted { $0.name < $1.name }
            project.style = styles.values.first?.1 ?? .default
        }

        let karaokePattern = try? NSRegularExpression(pattern: #"\{\\(?:k|K|kf|ko)(\d+)\}([^\{]*)"#)
        for raw in text.components(separatedBy: .newlines) where raw.hasPrefix("Dialogue:") {
            let fields = raw.dropFirst("Dialogue:".count).split(separator: ",", maxSplits: 9, omittingEmptySubsequences: false)
            guard fields.count == 10,
                  let start = assTimestamp(String(fields[1])),
                  let end = assTimestamp(String(fields[2])) else { continue }
            let styleName = String(fields[3]).trimmingCharacters(in: .whitespaces)
            let singerID = styles[styleName]?.0.id ?? project.singers.first?.id ?? KaraokeSinger.defaultSinger.id
            let body = String(fields[9])
            let lineID = UUID().uuidString
            var cursor = start
            var units: [KaraokeUnit] = []
            karaokePattern?.enumerateMatches(
                in: body,
                range: NSRange(body.startIndex..<body.endIndex, in: body)
            ) { match, _, _ in
                guard let match,
                      let durationRange = Range(match.range(at: 1), in: body),
                      let textRange = Range(match.range(at: 2), in: body),
                      let centiseconds = Double(body[durationRange]) else { return }
                let unitEnd = min(end, cursor + centiseconds / 100)
                units.append(
                    KaraokeUnit(
                        id: UUID().uuidString,
                        lineID: lineID,
                        text: String(body[textRange]).replacingOccurrences(of: "\\N", with: " "),
                        ruby: "",
                        romanization: "",
                        level: .syllable,
                        boundary: ProjectTextBoundary(startSeconds: cursor, endSeconds: unitEnd, state: .aligned)
                    )
                )
                cursor = unitEnd
            }
            let plain = body
                .replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: "\\N", with: " ")
            project.lines.append(
                KaraokeLine(
                    id: lineID,
                    text: units.isEmpty ? plain : units.map(\.text).joined(),
                    language: "und",
                    singerID: singerID,
                    boundary: ProjectTextBoundary(startSeconds: start, endSeconds: end, state: .aligned)
                )
            )
            project.units.append(contentsOf: units)
        }
        return project
    }

    private static func hexFromASSColor(_ value: String) -> String? {
        let cleaned = value.uppercased()
            .replacingOccurrences(of: "&H", with: "")
            .replacingOccurrences(of: "&", with: "")
        guard cleaned.count >= 6 else { return nil }
        let bgr = String(cleaned.suffix(6))
        let blue = bgr.prefix(2)
        let green = bgr.dropFirst(2).prefix(2)
        let red = bgr.suffix(2)
        return "#\(red)\(green)\(blue)"
    }

    private static func assTimestamp(_ value: String) -> Double? {
        let parts = value.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard parts.count == 3,
              let hours = Double(parts[0]),
              let minutes = Double(parts[1]),
              let seconds = Double(parts[2]) else { return nil }
        return hours * 3600 + minutes * 60 + seconds
    }
}
