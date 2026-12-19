import Foundation

struct ExternalCaptions {
    private static let fileLimit = 8 * 1024 * 1024
    private static let windows1252: [UInt16] = [
        0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
        0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
        0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
        0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
    ]
    struct Cue { let start: Double; let end: Double; let text: String }
    let name: String
    private let cues: [Cue]
    private let ends: [Double]

    init(name: String, text: String) throws {
        self.name = name
        let normalized = text.drop(while: { $0 == "\u{FEFF}" })
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let blank = normalized.replacingOccurrences(of: "\n[ \t]+\n", with: "\n\n", options: .regularExpression)
        var found: [Cue] = []
        for block in blank.components(separatedBy: "\n\n") {
            let lines = block.components(separatedBy: "\n")
            guard let header = lines.first(where: { !$0.isEmpty }),
                  header != "NOTE", !header.hasPrefix("NOTE "), !header.hasPrefix("NOTE\t"),
                  header != "STYLE", header != "REGION",
                  let index = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timing = lines[index].components(separatedBy: "-->")
            guard timing.count == 2, let start = Self.timestamp(timing[0]),
                  let first = timing[1].split(whereSeparator: \.isWhitespace).first,
                  let end = Self.timestamp(String(first)), end > start else { continue }
            let caption = lines.dropFirst(index + 1).joined(separator: "\n")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&nbsp;", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !caption.isEmpty { found.append(Cue(start: start, end: end, text: String(caption.prefix(1000)))) }
            if found.count >= 50_000 { break }
        }
        guard !found.isEmpty else { throw CaptionError.format }
        cues = found.sorted { $0.start < $1.start }
        var latest = 0.0
        ends = cues.map { latest = max(latest, $0.end); return latest }
    }

    static func importFile(_ url: URL) throws -> Self {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        while let chunk = try file.read(upToCount: min(65_536, fileLimit + 1 - data.count)), !chunk.isEmpty {
            guard chunk.count <= fileLimit - data.count else { throw CaptionError.size }
            data.append(chunk)
        }
        guard let text = decode(data) else { throw CaptionError.format }
        return try Self(name: url.lastPathComponent, text: text)
    }

    static func decode(_ data: Data) -> String? {
        if data.starts(with: [0xFE, 0xFF]) || data.starts(with: [0xFF, 0xFE]) {
            return String(data: data, encoding: .utf16)
        }
        let prefix = data.prefix(128)
        let zeroes = prefix.enumerated().compactMap { $0.element == 0 ? $0.offset : nil }
        if !zeroes.isEmpty {
            guard prefix.count >= 4, zeroes.count * 4 >= prefix.count else { return nil }
            let even = zeroes.filter { $0.isMultiple(of: 2) }.count
            let odd = zeroes.count - even
            guard even >= 3 * odd || odd >= 3 * even else { return nil }
            return String(data: data, encoding: odd > even ? .utf16LittleEndian : .utf16BigEndian)
        }
        if let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) { return text }
        // Some Foundation builds omit single-byte encodings.
        var decoded = String.UnicodeScalarView()
        for byte in data {
            let value = (0x80...0x9F).contains(byte) ? windows1252[Int(byte) - 0x80] : UInt16(byte)
            if let scalar = UnicodeScalar(value) { decoded.append(scalar) }
        }
        return String(decoded)
    }

    func text(at position: Double, delay: Double = 0) -> String {
        guard position.isFinite, delay.isFinite else { return "" }
        let time = position - delay
        var lo = 0, hi = cues.count
        while lo < hi {
            let i = (lo + hi) / 2
            if cues[i].start <= time { lo = i + 1 } else { hi = i }
        }
        var i = lo - 1
        var lines: [String] = []
        while i >= 0 && ends[i] > time && lines.count < 6 {
            if cues[i].end > time { lines.append(cues[i].text) }
            i -= 1
        }
        return lines.reversed().joined(separator: "\n")
    }

    private static func timestamp(_ value: String) -> Double? {
        let parts = value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard (2...3).contains(parts.count), let seconds = Double(parts[parts.count - 1]), (0..<60).contains(seconds),
              let minutes = Int(parts[parts.count - 2]), (0..<60).contains(minutes) else { return nil }
        let hours = parts.count == 3 ? Int(parts[0]) ?? -1 : 0
        guard (0..<1000).contains(hours) else { return nil }
        return Double(hours * 3600 + minutes * 60) + seconds
    }

    enum CaptionError: LocalizedError {
        case format, size
        var errorDescription: String? {
            self == .size ? "Choose a subtitle file up to 8 MB." : "Choose an SRT or WebVTT subtitle file with readable cues."
        }
    }
}

enum SubtitleTiming {
    static let step = 0.25
    static let range = -60.0...60.0

    static func label(_ delay: Double) -> String {
        guard delay != 0 else { return "Synced" }
        let seconds = abs(delay).formatted(.number.precision(.fractionLength(0...2)))
        return "\(seconds) s \(delay < 0 ? "earlier" : "later")"
    }

    struct Landing {
        let target: Double
        let waitUntil: Int64

        func waiting(at position: Double, now: Int64) -> Bool {
            !position.isFinite || (now < waitUntil && abs(position - target) > 0.2)
        }
    }
}

struct CaptionStyle: Codable, Equatable {
    var font = "sans"
    var size = 26.0
    var opacity = 55.0
    var outline = 1.5
    var shadow = 2.0
    var bottom = 7.0
    var color = "#FFFFFF"

    static func load() -> Self {
        UserDefaults.standard.data(forKey: "caption-style").flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: "caption-style") }
    }
}
