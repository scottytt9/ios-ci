import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct OnlineSubtitle: Identifiable, Hashable, Sendable {
    let id: String
    let lang: String
    let label: String
    let url: URL
}

enum OnlineSubtitles {
    enum Failure: LocalizedError {
        case missingSelection, missingImdb, unsupportedKind, episodeRequired, invalidResponse, unsupportedURL, tooManyRedirects, tooLarge, unreadable

        var errorDescription: String? {
            switch self {
            case .missingSelection: return "No title is selected for online subtitles."
            case .missingImdb: return "No IMDb ID is available for online subtitles."
            case .unsupportedKind: return "Online subtitles are only available for movies and TV shows."
            case .episodeRequired: return "Choose an episode first."
            case .invalidResponse: return "OpenSubtitles didn’t return a valid subtitle list."
            case .unsupportedURL: return "Unsupported subtitle URL."
            case .tooManyRedirects: return "Too many subtitle redirects."
            case .tooLarge: return "Subtitle file is too large."
            case .unreadable: return "Couldn’t read those subtitles."
            }
        }
    }

    private static let byteLimit = 4 * 1024 * 1024
    private static let manualLimit = 28
    private static let endpointHost = "opensubtitles-v3.strem.io"

    private static let listings = CatalogueTransfer(configuration: configuration()) {
        $0.host == endpointHost && allowedURL($0)
    }
    private static let downloads = CatalogueTransfer(configuration: configuration(), redirects: .acceptedHosts(limit: 2)) {
        allowedURL($0)
    }

    private static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.httpShouldSetCookies = false
        return configuration
    }

    static func allowedURL(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              let host = url.host?.lowercased(),
              !host.isEmpty else { return false }
        return host == "strem.io" || host.hasSuffix(".strem.io")
            || host == "opensubtitles.org" || host.hasSuffix(".opensubtitles.org")
    }

    static func lookup(for selection: HistoryEntry.Playback?, preferredLanguage: String? = nil) async throws -> [OnlineSubtitle] {
        guard let selection else { throw Failure.missingSelection }
        let data = try await listing(for: selection)
        return try manualTracks(in: data, preferredLanguage: preferredLanguage)
    }

    static func preferredCaptions(for selection: HistoryEntry.Playback, language: String) async throws -> ExternalCaptions? {
        guard let language = TrackLanguage.normalize(language) else { return nil }
        let data = try await listing(for: selection)
        guard let track = try preferredTrack(in: data, language: language) else { return nil }
        let text = try await download(track.url)
        try Task.checkCancellation()
        let captions = try ExternalCaptions(name: track.label, text: text)
        try Task.checkCancellation()
        return captions
    }

    private static func listing(for selection: HistoryEntry.Playback) async throws -> Data {
        try Task.checkCancellation()
        let media = selection.media
        guard media.kind == "movie" || media.kind == "tv" else { throw Failure.unsupportedKind }
        if media.kind == "tv", selection.episode.map({ $0.season >= 0 && $0.number >= 1 }) != true {
            throw Failure.episodeRequired
        }
        guard let imdb = try await Catalogue.imdb(media),
              imdb.range(of: "^tt[0-9]{7,12}$", options: .regularExpression) != nil else {
            throw Failure.missingImdb
        }
        try Task.checkCancellation()
        let route: String
        if media.kind == "tv", let episode = selection.episode {
            route = "series/\(imdb):\(episode.season):\(episode.number)"
        } else {
            route = "movie/\(imdb)"
        }
        guard let endpoint = URL(string: "https://\(endpointHost)/subtitles/\(route).json") else {
            throw Failure.invalidResponse
        }
        var request = URLRequest(url: endpoint, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await transfer(request, through: listings)
        guard (200..<300).contains(response.statusCode) else { throw Failure.invalidResponse }
        return data
    }

    private static func rows(in data: Data) throws -> [Any] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.invalidResponse
        }
        return root["subtitles"] as? [Any] ?? []
    }

    private static func candidate(in raw: Any) -> (lang: String, url: URL)? {
        guard let row = raw as? [String: Any],
              let rawURL = (row["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: rawURL), allowedURL(url) else { return nil }
        let language = (row["lang"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (language.isEmpty || language.utf8.count > 64 ? "und" : language.lowercased(), url)
    }

    static func manualTracks(in data: Data, preferredLanguage: String?) throws -> [OnlineSubtitle] {
        let language = TrackLanguage.normalize(preferredLanguage) ?? "en"
        var groups: [Int: [OnlineSubtitle]] = [:]
        var counts: [String: Int] = [:]
        var seen: [String: Set<URL>] = [:]
        for (index, row) in try rows(in: data).enumerated() {
            guard let candidate = candidate(in: row) else { continue }
            let normalized = TrackLanguage.identify(candidate.lang)
            let score = TrackLanguage.matchScore(for: language, candidate: normalized)
            let count = (counts[candidate.lang] ?? 0) + 1
            guard count <= 4, (groups[score]?.count ?? 0) < manualLimit,
                  seen[candidate.lang, default: []].insert(candidate.url).inserted else { continue }
            counts[candidate.lang] = count
            let base = normalized.map(TrackLanguage.label) ?? candidate.lang.uppercased()
            let label = count > 1 ? "\(base) #\(count)" : base
            groups[score, default: []].append(OnlineSubtitle(id: String(index), lang: candidate.lang, label: label, url: candidate.url))
        }
        return Array(groups.keys.sorted(by: >).lazy.flatMap { groups[$0] ?? [] }.prefix(manualLimit))
    }

    static func preferredTrack(in data: Data, language: String) throws -> OnlineSubtitle? {
        var best: OnlineSubtitle?
        var bestScore = 0
        var ambiguous = false
        for (index, row) in try rows(in: data).enumerated() {
            guard let candidate = candidate(in: row) else { continue }
            let normalized = TrackLanguage.identify(candidate.lang)
            let score = TrackLanguage.matchScore(for: language, candidate: normalized)
            guard score > 0, score >= bestScore else { continue }
            if score > bestScore {
                bestScore = score
                ambiguous = false
                let label = normalized.map(TrackLanguage.label) ?? candidate.lang.uppercased()
                best = OnlineSubtitle(id: String(index), lang: candidate.lang, label: label, url: candidate.url)
            } else if candidate.url != best?.url {
                // The provider identifies the title and language, and may return several differently timed cuts.
                ambiguous = true
            }
        }
        return ambiguous ? nil : best
    }

    static func download(_ url: URL) async throws -> String {
        guard allowedURL(url) else { throw Failure.unsupportedURL }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        let (data, response) = try await transfer(request, through: downloads)
        guard (200..<300).contains(response.statusCode) else { throw Failure.unreadable }
        guard let text = ExternalCaptions.decode(data) else { throw Failure.unreadable }
        return text
    }

    private static func transfer(_ request: URLRequest, through transfer: CatalogueTransfer) async throws -> CatalogueTransfer.Response {
        do {
            let result = try await transfer.data(for: request, limit: byteLimit)
            try Task.checkCancellation()
            return result
        } catch CatalogueTransfer.Failure.tooLarge {
            throw Failure.tooLarge
        } catch CatalogueTransfer.Failure.tooManyRedirects {
            throw Failure.tooManyRedirects
        }
    }
}
