import Foundation

enum OnlineSubtitleTests {
    static func run() throws {
        let primary = "https://subs.strem.io/brazil.srt"
        let variants: [[String: String]] = [
            ["lang": "pt", "url": "https://subs.strem.io/portuguese.srt"],
            ["lang": "pt-PT", "url": "https://subs.strem.io/portugal.srt"],
            ["lang": "pt-BR", "url": primary],
            ["lang": "pob", "url": primary],
        ]
        let duplicate = try response(variants)
        let preferred = try OnlineSubtitles.preferredTrack(in: duplicate, language: "pt-BR")
        precondition(preferred?.url.absoluteString == primary)

        let differentCut = try response(variants + [["lang": "pob", "url": "https://subs.strem.io/another-cut.srt"]])
        let ambiguous = try OnlineSubtitles.preferredTrack(in: differentCut, language: "pt-BR")
        precondition(ambiguous == nil)

        let invalid = try response([
            ["lang": "en", "url": "https://subs.strem.io.example.net/foreign.srt"],
            ["lang": "en", "url": "http://subs.strem.io/plain.srt"],
            ["lang": "en", "url": "https://guest@subs.strem.io/identity.srt"],
            ["lang": "zh-Hant", "url": "https://subs.strem.io/traditional.srt"],
        ])
        let english = try OnlineSubtitles.preferredTrack(in: invalid, language: "en")
        let simplified = try OnlineSubtitles.preferredTrack(in: invalid, language: "zh-Hans")
        precondition(english == nil && simplified == nil)

        let other = (0..<36).map { index in
            ["lang": "fr-\(String(format: "%03d", index))", "url": "https://subs.strem.io/\(index).srt"]
        }
        let listing = try response(other + variants)
        let manual = try OnlineSubtitles.manualTracks(in: listing, preferredLanguage: "pt-BR")
        precondition(manual.count == 28 && manual.first?.url.absoluteString == primary)
        let afterManualLimit = try OnlineSubtitles.preferredTrack(in: listing, language: "pt-BR")
        precondition(afterManualLimit?.url.absoluteString == primary)
        print("Online subtitle language matching, variant identity and the manual list limit passed.")
    }

    private static func response(_ entries: [[String: String]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["subtitles": entries])
    }
}
