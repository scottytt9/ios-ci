import Foundation

enum SubtitleBehavior: String, CaseIterable, Identifiable {
    case off, automatic, on

    var id: Self { self }
    var title: String {
        switch self {
        case .off: "Off"
        case .automatic: "Automatic"
        case .on: "On"
        }
    }
    var explanation: String {
        switch self {
        case .off: "Start videos with subtitles off."
        case .automatic: "Show forced subtitles or subtitles when the audio is in another language."
        case .on: "Show subtitles in your preferred language whenever available."
        }
    }
}

struct PlaybackLanguagePreferences: Equatable {
    enum SubtitlePlan: Equatable { case off, forced, full }

    var audioLanguage: String
    var subtitleBehavior: SubtitleBehavior
    var subtitleLanguage: String
    var onlineSubtitles: Bool

    var preferredSubtitleLanguage: String {
        TrackLanguage.normalize(subtitleLanguage) ?? Locale.preferredLanguages.lazy.compactMap(TrackLanguage.normalize).first ?? "en"
    }

    func subtitlePlan(audio: String?) -> SubtitlePlan {
        switch subtitleBehavior {
        case .off: .off
        case .on: .full
        case .automatic:
            if let audio = TrackLanguage.normalize(audio), !TrackLanguage.matches(preferredSubtitleLanguage, audio) {
                .full
            } else {
                .forced
            }
        }
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        let legacySubtitle = defaults.string(forKey: "subtitle-language")
        let behavior = defaults.string(forKey: "subtitle-behavior").flatMap(SubtitleBehavior.init(rawValue:))
            ?? (legacySubtitle == "off" ? .off : TrackLanguage.identify(legacySubtitle) == nil ? .automatic : .on)
        let audio = defaults.string(forKey: "preferred-audio-language") ?? defaults.string(forKey: "audio-language")
        let subtitle = defaults.string(forKey: "preferred-subtitle-language") ?? legacySubtitle
        return Self(audioLanguage: TrackLanguage.identify(audio) ?? "", subtitleBehavior: behavior,
                    subtitleLanguage: TrackLanguage.identify(subtitle) ?? "",
                    onlineSubtitles: defaults.bool(forKey: "automatic-online-subtitles"))
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(audioLanguage, forKey: "preferred-audio-language")
        defaults.set(subtitleBehavior.rawValue, forKey: "subtitle-behavior")
        defaults.set(subtitleLanguage, forKey: "preferred-subtitle-language")
        defaults.set(onlineSubtitles, forKey: "automatic-online-subtitles")
    }
}

enum TrackLanguage {
    static let languages = [
        "ar", "bn", "bg", "ca", "zh-hans", "zh-hant", "hr", "cs", "da", "nl", "en", "en-gb", "en-us", "et",
        "fi", "fr", "fr-ca", "de", "el", "he", "hi", "hu", "is", "id", "it", "ja", "ko", "lv", "lt", "ms",
        "no", "fa", "pl", "pt", "pt-br", "ro", "ru", "sr", "sk", "sl", "es", "es-419", "sv", "ta", "te",
        "th", "tr", "uk", "ur", "vi",
    ]
    private static let aliases = [
        "ara": "ar", "ben": "bn", "bul": "bg", "cat": "ca", "chi": "zh", "zho": "zh", "cmn": "zh",
        "hrv": "hr", "ces": "cs", "cze": "cs", "dan": "da", "dut": "nl", "nld": "nl", "eng": "en",
        "est": "et", "fin": "fi", "fra": "fr", "fre": "fr", "deu": "de", "ger": "de", "gre": "el", "ell": "el",
        "heb": "he", "iw": "he", "hin": "hi", "hun": "hu", "ice": "is", "isl": "is", "ind": "id", "in": "id",
        "ita": "it", "jpn": "ja", "kor": "ko", "lav": "lv", "lit": "lt", "may": "ms", "msa": "ms",
        "nor": "no", "per": "fa", "fas": "fa", "pol": "pl", "por": "pt", "pob": "pt-br",
        "ron": "ro", "rum": "ro", "rus": "ru", "srp": "sr", "slk": "sk", "slo": "sk",
        "slv": "sl", "spa": "es", "spl": "es-419", "swe": "sv", "tam": "ta", "tel": "te",
        "tha": "th", "tur": "tr", "ukr": "uk", "urd": "ur", "vie": "vi",
    ]
    private static let english = Locale(identifier: "en")
    private static let trackNames: [(name: String, code: String)] = {
        let identifiers = Set(languages + languages.compactMap { $0.split(separator: "-").first.map(String.init) })
        var names: [String: String] = [:]
        for code in identifiers.sorted() {
            for locale in [english, .current] {
                let field = code.contains("-") ? locale.localizedString(forIdentifier: code) : locale.localizedString(forLanguageCode: code)
                if let field { names[words(field)] = code }
            }
        }
        names["brazilian portuguese"] = "pt-br"
        names["english uk"] = "en-gb"
        names["english us"] = "en-us"
        names["latin american spanish"] = "es-419"
        names["simplified chinese"] = "zh-hans"
        names["traditional chinese"] = "zh-hant"
        return names.map { (name: $0.key, code: $0.value) }.sorted {
            $0.name.count == $1.name.count ? $0.name < $1.name : $0.name.count > $1.name.count
        }
    }()

    static func normalize(_ value: String?) -> String? {
        guard let value else { return nil }
        let tag = value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "_", with: "-").lowercased()
        let parts = tag.split(separator: "-", omittingEmptySubsequences: false)
        guard let first = parts.first, (2...3).contains(first.count), !["off", "und", "mul", "zxx"].contains(first),
              first.utf8.allSatisfy({ (97...122).contains($0) }), parts.count <= 4,
              parts.dropFirst().allSatisfy({ part in
                  (2...8).contains(part.count) && part.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
              }) else { return nil }
        let base = String(first)
        if first.count == 3 && aliases[base] == nil {
            guard let name = english.localizedString(forLanguageCode: base), name.lowercased() != base else { return nil }
        }
        return ([aliases[base] ?? base] + parts.dropFirst().map(String.init)).joined(separator: "-")
    }

    static func identify(_ tag: String?, name: String? = nil) -> String? {
        if let tag = normalize(tag) { return tag }
        guard let name = name ?? tag else { return nil }
        let label = " \(words(name)) "
        if let match = trackNames.first(where: { !$0.name.isEmpty && label.contains(" \($0.name) ") }) { return match.code }
        for word in label.split(separator: " ") {
            if let known = aliases[String(word)] { return known }
        }
        return nil
    }

    static func matches(_ a: String?, _ b: String?) -> Bool { matchScore(for: a, candidate: b) > 0 }

    static func matchScore(for preference: String?, candidate: String?) -> Int {
        guard let preference = normalize(preference), let candidate = normalize(candidate) else { return 0 }
        if preference == candidate { return 3 }
        let preferred = preference.split(separator: "-"), offered = candidate.split(separator: "-")
        guard preferred.first == offered.first else { return 0 }
        if let wantedScript = script(preferred), let offeredScript = script(offered), wantedScript != offeredScript { return 0 }
        return offered.count == 1 ? 2 : 1
    }

    static func bestMatch(for preference: String?, in candidates: [String?]) -> Int? {
        var best: Int?
        var score = 0
        for (index, candidate) in candidates.enumerated() {
            let next = matchScore(for: preference, candidate: candidate)
            if next > score { score = next; best = index }
        }
        return best
    }

    static func label(for code: String) -> String {
        Locale.current.localizedString(forIdentifier: code) ?? code.uppercased()
    }

    static func looksForced(_ name: String) -> Bool { words(name).split(separator: " ").contains("forced") }

    private static func script(_ parts: [Substring]) -> Substring? {
        if let explicit = parts.dropFirst().first(where: { $0.count == 4 }) { return explicit }
        if parts.first == "zh" {
            if parts.contains("cn") || parts.contains("sg") { return "hans" }
            if parts.contains("tw") || parts.contains("hk") || parts.contains("mo") { return "hant" }
        }
        return nil
    }

    private static func words(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }
}
