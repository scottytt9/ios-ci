import Foundation
import Observation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Trakt client: device sign-in, scrobbling, and syncing history, watchlist, progress and ratings.
/// Only catalogue titles (movie:ID and tv:ID:S:E, TMDB IDs) are sent; local files and TVmaze titles stay on the phone.
/// Mirrors the Android Trakt.java so both apps behave the same.
struct TraktClient {
    static let api = "https://api.trakt.tv"
    /// Trakt moved sign-in to its own host; the API host is the fallback.
    static let auth = "https://auth.trakt.tv"
    static let redirect = "urn:ietf:wg:oauth:2.0:oob"
    /// Where Trakt's own README sends developers to create an app.
    static let appsPage = URL(string: "https://app.trakt.tv/settings/apps")!
    /// Imports are capped so a long Trakt history can't overflow the profile code.
    static let movieLimit = 300, episodeLimit = 600, watchlistPages = 5

    struct DeviceCode { let deviceCode: String; let userCode: String; let verificationURL: URL; let expiresAt: Date; let interval: Int }

    struct Tokens: Codable {
        let access: String
        let refresh: String
        let expiresAt: Int64
        /// Refresh a day early so a sync never starts with a token about to expire.
        var stale: Bool { expiresAt > 0 && RoomInvite.wallClock() > expiresAt - 86_400_000 }
    }

    enum PollState { case authorized(Tokens), pending, slowDown, denied, expired, failed }

    /// A history entry to merge. at is Trakt's own time, so newer local edits win. Paused items carry a fraction
    /// and Trakt's runtime in seconds (0 when it sent none); the profile prefers the length it already knows.
    struct Imported { let playback: HistoryEntry.Playback; let fraction: Double; let runtime: Double; let complete: Bool; let at: Int64 }

    /// ratedMedia: the title details Trakt sent with each rating, so a rated title can steer recommendations.
    struct Pull {
        let history: [Imported]; let watchlist: [HistoryEntry.Playback.Media]; let ratings: [String: Int]
        let ratedMedia: [String: HistoryEntry.Playback.Media]
        let ratedAt: [String: Int64]
    }

    enum Failure: LocalizedError {
        case signedOut, rejected(Int), status(Int)
        var errorDescription: String? {
            switch self {
            case .signedOut: "Trakt sign-in expired. Connect Trakt again."
            case .rejected(let code): "Trakt didn’t accept this Client ID (\(code))."
            case .status(let code): "Trakt returned \(code)."
            }
        }
    }

    let clientID: String

    // MARK: Sign-in

    func deviceCode() async throws -> DeviceCode {
        let (code, data) = try await authPost("/oauth/device/code", ["client_id": clientID])
        guard code == 200, let value = Self.object(data), let device = value["device_code"] as? String,
              let user = value["user_code"] as? String else { throw Failure.rejected(code) }
        let url = (value["verification_url"] as? String).flatMap { $0.hasPrefix("https://") ? URL(string: $0) : nil }
            ?? URL(string: "https://trakt.tv/activate")!
        let expires = max(60, value["expires_in"] as? Int ?? 600)
        return DeviceCode(deviceCode: device, userCode: user, verificationURL: url,
                          expiresAt: Date().addingTimeInterval(TimeInterval(expires)), interval: max(1, value["interval"] as? Int ?? 5))
    }

    func poll(_ device: DeviceCode) async throws -> PollState {
        guard Date() < device.expiresAt else { return .expired }
        let (code, data) = try await authPost("/oauth/device/token", ["code": device.deviceCode, "client_id": clientID])
        switch code {
        case 200: return Self.tokens(data).map(PollState.authorized) ?? .failed
        case 400: return .pending
        case 429: return .slowDown
        case 418: return .denied
        case 409, 410: return .expired
        default: return .failed
        }
    }

    func refresh(_ tokens: Tokens) async throws -> Tokens {
        let (code, data) = try await authPost("/oauth/token", ["refresh_token": tokens.refresh, "client_id": clientID,
                                                               "redirect_uri": Self.redirect, "grant_type": "refresh_token"])
        guard code == 200, let fresh = Self.tokens(data) else { throw Failure.signedOut }
        return fresh
    }

    func revoke(_ tokens: Tokens) async { _ = try? await authPost("/oauth/revoke", ["token": tokens.access, "client_id": clientID]) }

    static func tokens(_ data: Data) -> Tokens? {
        guard let value = object(data), let access = value["access_token"] as? String, !access.isEmpty else { return nil }
        let created = (value["created_at"] as? Int64).map { $0 * 1000 } ?? RoomInvite.wallClock()
        let expires = created + (value["expires_in"] as? Int64 ?? 7 * 86_400) * 1000
        return Tokens(access: access, refresh: value["refresh_token"] as? String ?? "", expiresAt: expires)
    }

    private func authPost(_ path: String, _ body: [String: String]) async throws -> (Int, Data) {
        let payload = try JSONSerialization.data(withJSONObject: body)
        if let result = try? await send("POST", Self.auth + path, payload, tokens: nil), result.0 != 404, result.0 != 405 { return result }
        return try await send("POST", Self.api + path, payload, tokens: nil)
    }

    // MARK: Authorised calls

    /// Returns Trakt's status code; 409 means it just recorded the same thing.
    func scrobble(_ tokens: Tokens, action: String, body: [String: Any]) async throws -> Int {
        try await call(tokens, "POST", "/scrobble/" + action, body).0
    }

    /// Trakt's scrobble contract identifies an episode by its own ids, so the TMDB episode id is added when known.
    static func withEpisodeID(_ body: [String: Any], _ id: Int?) -> [String: Any] {
        guard let id, id > 0, var episode = body["episode"] as? [String: Any] else { return body }
        var result = body
        episode["ids"] = ["tmdb": id]
        result["episode"] = episode
        return result
    }

    func addHistory(_ tokens: Tokens, body: [String: Any]) async throws { try Self.expectOK(try await call(tokens, "POST", "/sync/history", body)) }

    func watchlist(_ tokens: Tokens, body: [String: Any], add: Bool) async throws {
        try Self.expectOK(try await call(tokens, "POST", add ? "/sync/watchlist" : "/sync/watchlist/remove", body))
    }

    func rate(_ tokens: Tokens, body: [String: Any], remove: Bool) async throws {
        try Self.expectOK(try await call(tokens, "POST", remove ? "/sync/ratings/remove" : "/sync/ratings", body))
    }

    func pull(_ tokens: Tokens) async throws -> Pull {
        var history = Self.watchedMovies(try await array(tokens, "/sync/watched/movies"))
        history += Self.watchedEpisodes(try await array(tokens, "/sync/watched/shows"))
        // Paused positions come after watched history, so a newer pause wins over an older "watched".
        history += Self.progress(try await array(tokens, "/sync/playback/movies?extended=full"))
        history += Self.progress(try await array(tokens, "/sync/playback/episodes?extended=full"))
        var watchlist: [HistoryEntry.Playback.Media] = []
        for type in ["movies", "shows"] {
            for page in 1...Self.watchlistPages {
                let rows = try await array(tokens, "/sync/watchlist/\(type)/added/desc?page=\(page)&limit=100")
                watchlist += Self.watchlist(rows)
                if rows.count < 100 { break }
            }
        }
        var ratings: [String: Int] = [:]
        var ratedMedia: [String: HistoryEntry.Playback.Media] = [:]
        var ratedAt: [String: Int64] = [:]
        for type in ["movies", "shows"] {
            let rows = try await array(tokens, "/sync/ratings/" + type)
            ratings.merge(Self.ratings(rows)) { $1 }
            for row in rows {
                guard let title = Self.watchlist([row]).first else { continue }
                ratedMedia[title.key] = title
                ratedAt[title.key] = Self.time(row["rated_at"])
            }
        }
        return Pull(history: history, watchlist: watchlist, ratings: ratings, ratedMedia: ratedMedia, ratedAt: ratedAt)
    }

    private func array(_ tokens: Tokens, _ path: String) async throws -> [[String: Any]] {
        let (code, data) = try await call(tokens, "GET", path, nil)
        if code == 404 { return [] }
        try Self.expectOK((code, data))
        return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
    }

    private func call(_ tokens: Tokens, _ method: String, _ path: String, _ body: [String: Any]?) async throws -> (Int, Data) {
        let payload = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        let result = try await send(method, Self.api + path, payload, tokens: tokens)
        if result.0 == 401 || result.0 == 403 { throw Failure.signedOut }
        return result
    }

    private func send(_ method: String, _ url: String, _ body: Data?, tokens: Tokens?) async throws -> (Int, Data) {
        var request = URLRequest(url: URL(string: url)!, timeoutInterval: 30)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("2", forHTTPHeaderField: "trakt-api-version")
        request.setValue(clientID, forHTTPHeaderField: "trakt-api-key")
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"
        request.setValue("Interlude/\(version) (iOS)", forHTTPHeaderField: "User-Agent")
        if let tokens { request.setValue("Bearer \(tokens.access)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    private static func expectOK(_ result: (Int, Data)) throws {
        guard (200..<300).contains(result.0) else { throw Failure.status(result.0) }
    }

    private static func object(_ data: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }

    // MARK: Outgoing bodies

    private static func parts(_ id: String) -> [Int]? {
        let pieces = id.split(separator: ":", omittingEmptySubsequences: false)
        guard pieces.count >= 2 else { return nil }
        let numbers = pieces.dropFirst().compactMap { Int($0) }
        return numbers.count == pieces.count - 1 && numbers[0] > 0 ? numbers : nil
    }

    private static func titled(_ media: HistoryEntry.Playback.Media, tmdb: Int) -> [String: Any] {
        var value: [String: Any] = ["ids": ["tmdb": tmdb], "title": media.title]
        if let year = media.year.flatMap({ Int($0.prefix(4)) }) { value["year"] = year }
        return value
    }

    /// The scrobble body for a catalogue playback, or nil for local files and TVmaze titles.
    static func scrobbleBody(_ playback: HistoryEntry.Playback, progress: Double) -> [String: Any]? {
        guard let numbers = parts(playback.id) else { return nil }
        let rounded = (min(100, max(0, progress)) * 100).rounded() / 100
        if playback.id.hasPrefix("movie:"), numbers.count == 1 {
            return ["movie": titled(playback.media, tmdb: numbers[0]), "progress": rounded]
        }
        if playback.id.hasPrefix("tv:"), numbers.count == 3 {
            return ["show": titled(playback.media, tmdb: numbers[0]), "episode": ["season": numbers[1], "number": numbers[2]], "progress": rounded]
        }
        return nil
    }

    /// Movies and single episodes only. A whole show is never sent: Trakt would mark every episode, with no undo here.
    static func historyBody(_ playbacks: [HistoryEntry.Playback], at: Int64) -> [String: Any] {
        let when = Date(timeIntervalSince1970: TimeInterval(at) / 1000).formatted(.iso8601)
        var movies: [[String: Any]] = []
        var shows: [Int: (title: [String: Any], seasons: [Int: [[String: Any]]])] = [:]
        var order: [Int] = []
        for playback in playbacks {
            guard let numbers = parts(playback.id) else { continue }
            if playback.id.hasPrefix("movie:"), numbers.count == 1 {
                var movie = titled(playback.media, tmdb: numbers[0]); movie["watched_at"] = when; movies.append(movie)
            } else if playback.id.hasPrefix("tv:"), numbers.count == 3 {
                if shows[numbers[0]] == nil { shows[numbers[0]] = (titled(playback.media, tmdb: numbers[0]), [:]); order.append(numbers[0]) }
                shows[numbers[0]]!.seasons[numbers[1], default: []].append(["number": numbers[2], "watched_at": when])
            }
        }
        let showRows: [[String: Any]] = order.map { id in
            var show = shows[id]!.title
            let seasons = shows[id]!.seasons
            show["seasons"] = seasons.keys.sorted().map { number -> [String: Any] in ["number": number, "episodes": seasons[number]!] }
            return show
        }
        return ["movies": movies, "shows": showRows]
    }

    /// Watchlist or rating body for a title. rating 0 means none.
    static func titleBody(_ media: HistoryEntry.Playback.Media, rating: Int = 0) -> [String: Any]? {
        guard let numbers = parts(media.key), numbers.count == 1, media.key.hasPrefix("movie:") || media.key.hasPrefix("tv:") else { return nil }
        var item = titled(media, tmdb: numbers[0])
        if rating > 0 { item["rating"] = rating }
        let none: [[String: Any]] = []
        return media.key.hasPrefix("movie:") ? ["movies": [item], "shows": none] : ["movies": none, "shows": [item]]
    }

    // MARK: Incoming rows

    static func time(_ value: Any?) -> Int64 {
        guard let text = value as? String else { return 0 }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return Int64(date.timeIntervalSince1970 * 1000) }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text).map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
    }

    static func mediaRow(_ item: [String: Any]?, kind: String) -> HistoryEntry.Playback.Media? {
        guard let item, let ids = item["ids"] as? [String: Any], let tmdb = ids["tmdb"] as? Int, tmdb > 0,
              let raw = item["title"] as? String else { return nil }
        let title = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        guard !title.isEmpty else { return nil }
        let year = (item["year"] as? Int).map(String.init)
        let imdb = (ids["imdb"] as? String).flatMap { $0.range(of: "^tt[0-9]{5,10}$", options: .regularExpression) != nil ? $0 : nil }
        return HistoryEntry.Playback.Media(key: "\(kind):\(tmdb)", kind: kind, title: title, year: year, id: tmdb, description: nil,
                                           genres: nil, poster: nil, backdrop: nil, imdbId: imdb, runtime: nil)
    }

    private static func episodePlayback(_ media: HistoryEntry.Playback.Media, season: Int, number: Int, title: String?) -> HistoryEntry.Playback? {
        guard season >= 0, number >= 1 else { return nil }
        let name = title.flatMap { $0.isEmpty ? nil : String($0.prefix(300)) }
        return HistoryEntry.Playback(id: "\(media.key):\(season):\(number)", media: media,
                                     label: "S\(season) E\(number)" + (name.map { " · \($0)" } ?? ""),
                                     episode: .init(season: season, number: number, title: name))
    }

    private static func newest(_ items: [Imported], limit: Int) -> [Imported] { Array(items.sorted { $0.at > $1.at }.prefix(limit)) }

    static func watchedMovies(_ rows: [[String: Any]]) -> [Imported] {
        newest(rows.compactMap { row in
            let at = time(row["last_watched_at"])
            guard let media = mediaRow(row["movie"] as? [String: Any], kind: "movie"), at > 0 else { return nil }
            return Imported(playback: .init(id: media.key, media: media, label: nil, episode: nil), fraction: 1, runtime: 0, complete: true, at: at)
        }, limit: movieLimit)
    }

    static func watchedEpisodes(_ rows: [[String: Any]]) -> [Imported] {
        var result: [Imported] = []
        for row in rows {
            guard let media = mediaRow(row["show"] as? [String: Any], kind: "tv") else { continue }
            for season in row["seasons"] as? [[String: Any]] ?? [] {
                for episode in season["episodes"] as? [[String: Any]] ?? [] {
                    let at = time(episode["last_watched_at"] ?? row["last_watched_at"])
                    guard at > 0, let playback = episodePlayback(media, season: season["number"] as? Int ?? -1,
                                                                 number: episode["number"] as? Int ?? -1, title: nil) else { continue }
                    result.append(Imported(playback: playback, fraction: 1, runtime: 0, complete: true, at: at))
                }
            }
        }
        return newest(result, limit: episodeLimit)
    }

    static func progress(_ rows: [[String: Any]]) -> [Imported] {
        rows.compactMap { row in
            let percent = (row["progress"] as? Double) ?? Double(row["progress"] as? Int ?? 0)
            let at = time(row["paused_at"])
            guard at > 0, percent > 0, percent < 100 else { return nil }
            if let episode = row["episode"] as? [String: Any] {
                guard let media = mediaRow(row["show"] as? [String: Any], kind: "tv"),
                      let playback = episodePlayback(media, season: episode["season"] as? Int ?? -1, number: episode["number"] as? Int ?? -1,
                                                     title: episode["title"] as? String) else { return nil }
                return Imported(playback: playback, fraction: percent / 100, runtime: Double(episode["runtime"] as? Int ?? 0) * 60, complete: false, at: at)
            }
            let movie = row["movie"] as? [String: Any]
            guard let media = mediaRow(movie, kind: "movie") else { return nil }
            return Imported(playback: .init(id: media.key, media: media, label: nil, episode: nil), fraction: percent / 100,
                            runtime: Double(movie?["runtime"] as? Int ?? 0) * 60, complete: false, at: at)
        }
    }

    static func watchlist(_ rows: [[String: Any]]) -> [HistoryEntry.Playback.Media] {
        rows.compactMap { row in
            row["movie"] != nil ? mediaRow(row["movie"] as? [String: Any], kind: "movie") : mediaRow(row["show"] as? [String: Any], kind: "tv")
        }
    }

    static func ratings(_ rows: [[String: Any]]) -> [String: Int] {
        var result: [String: Int] = [:]
        for row in rows {
            let movie = row["movie"] != nil
            guard let item = row[movie ? "movie" : "show"] as? [String: Any], let ids = item["ids"] as? [String: Any],
                  let tmdb = ids["tmdb"] as? Int, tmdb > 0, let rating = row["rating"] as? Int, (1...10).contains(rating) else { continue }
            result[(movie ? "movie:" : "tv:") + String(tmdb)] = rating
        }
        return result
    }

    /// Tier letters to Trakt's 1-10, the same table in every Interlude app: S 10, A 9, B 7, C 5, D 3.
    static func traktRating(_ tier: String) -> Int {
        switch tier {
        case "S": 10
        case "A": 9
        case "B": 7
        case "C": 5
        case "D": 3
        default: 0
        }
    }
    /// 9-10 love, 7-8 like, 1-4 not for me. 5-6 is mixed (the Windows "Mixed" tier), so it isn't a thumb either way.
    /// Trakt's 1-10 to a tier: 10 S, 9 A, 7-8 B, 5-6 C, 1-4 D.
    static func tier(_ rating: Int) -> String {
        if rating >= 10 { return "S" }
        if rating == 9 { return "A" }
        if rating >= 7 { return "B" }
        if rating >= 5 { return "C" }
        return rating >= 1 ? "D" : ""
    }
}

/// Title ratings, stored as the Windows tier-list letters so they travel between apps in profile codes and Trakt:
/// S All-timer, A Loved it, B Liked it, C Mixed, D Hard pass. The phone shows three Netflix-style choices on top:
/// Love this! (A, or S when it's already an all-timer), I like this (B) and Not for me (D). The full menu also offers S and C.
/// A snapshot of each rated title is kept so a title you rated without watching still counts.
enum TitleRatings {
    typealias Media = HistoryEntry.Playback.Media
    private static let store = "title-tiers-v1"
    private static let legacyStore = "title-ratings-v1"
    private static let mediaStore = "title-ratings-media-v1"
    static let limit = 500
    static let tiers: Set<String> = ["S", "A", "B", "C", "D"]
    /// Decoded ratings, cleared on every write; recommendations read them on each render.
    private static var cache: [(media: Media, tier: String)]?

    private static func tierMap() -> [String: String] {
        migrate()
        return UserDefaults.standard.dictionary(forKey: store) as? [String: String] ?? [:]
    }

    /// The tier letter, or "" when unrated.
    static func tier(_ key: String) -> String { tierMap()[key].flatMap { tiers.contains($0) ? $0 : nil } ?? "" }

    /// The phone's three choices: 3 love (S or A), 2 like (B), 1 not for me (D), 0 none or mixed (C).
    static func get(_ key: String) -> Int { thumbs(tier(key)) }

    static func thumbs(_ tier: String) -> Int {
        switch tier {
        case "S", "A": 3
        case "B": 2
        case "D": 1
        default: 0
        }
    }

    /// Thumbs to a tier, keeping an all-timer when Love is picked again.
    static func tier(forThumbs thumbs: Int, current: String) -> String {
        switch thumbs {
        case 5: "S"
        case 4: "C"
        case 3: current == "S" ? "S" : "A"
        case 2: "B"
        case 1: "D"
        default: ""
        }
    }

    /// Sets a tier; media may be nil when only the key is known, keeping any snapshot already saved. "" clears it.
    static func setTier(_ key: String, _ tier: String, media: Media? = nil) {
        var all = tierMap()
        var snapshots = UserDefaults.standard.dictionary(forKey: mediaStore) as? [String: Data] ?? [:]
        if !tiers.contains(tier) {
            all[key] = nil
            snapshots[key] = nil
        } else {
            all[key] = tier
            if let media, media.poster != nil || media.genres?.isEmpty == false || snapshots[key] == nil,
               let data = try? JSONEncoder().encode(media) {
                snapshots[key] = data
            }
        }
        UserDefaults.standard.set(all, forKey: store)
        UserDefaults.standard.set(snapshots, forKey: mediaStore)
        cache = nil
    }

    /// Every rated title that has details, for recommendations and profile codes.
    static func all() -> [(media: Media, tier: String)] {
        if let cache { return cache }
        let snapshots = UserDefaults.standard.dictionary(forKey: mediaStore) as? [String: Data] ?? [:]
        var result: [(media: Media, tier: String)] = []
        for (key, tier) in tierMap() {
            guard result.count < limit, tiers.contains(tier), let data = snapshots[key],
                  let media = try? JSONDecoder().decode(Media.self, from: data) else { continue }
            result.append((media, tier))
        }
        cache = result
        return result
    }

    /// The profile code's "ratings" field, shared with the Windows tier list.
    static func export() -> [ProfileFile.RatedTitle] { all().map { .init(media: $0.media, tier: $0.tier) } }

    /// Adds and updates ratings from a profile code; the incoming rating wins for a title rated on both.
    static func merge(_ rows: [ProfileFile.RatedTitle], replacing: Bool = false) {
        var all = tierMap()
        if replacing { all.removeAll() }
        var snapshots = UserDefaults.standard.dictionary(forKey: mediaStore) as? [String: Data] ?? [:]
        if replacing { snapshots.removeAll() }
        for row in rows.prefix(limit) {
            guard let key = key(row.media), tiers.contains(row.tier), let data = try? JSONEncoder().encode(row.media) else { continue }
            all[key] = row.tier
            snapshots[key] = data
        }
        UserDefaults.standard.set(all, forKey: store)
        UserDefaults.standard.set(snapshots, forKey: mediaStore)
        cache = nil
    }

    /// Applies many tiers at once (a Trakt pull) with one write per store.
    static func setAll(_ ratings: [String: String], media: [String: Media]) {
        var all = tierMap()
        var snapshots = UserDefaults.standard.dictionary(forKey: mediaStore) as? [String: Data] ?? [:]
        for (key, tier) in ratings where tiers.contains(tier) {
            all[key] = tier
            if snapshots[key] == nil, let title = media[key], let data = try? JSONEncoder().encode(title) { snapshots[key] = data }
        }
        UserDefaults.standard.set(all, forKey: store)
        UserDefaults.standard.set(snapshots, forKey: mediaStore)
        cache = nil
    }

    /// Rated titles still missing genres and art, such as ratings that came from Trakt.
    static func bare() -> [Media] {
        all().map { $0.media }.filter { $0.poster == nil && $0.genres?.isEmpty != false }
    }

    /// Replaces a rated title's snapshot with fuller details.
    static func refresh(_ media: Media) {
        guard let key = key(media) else { return }
        let current = tier(key)
        if !current.isEmpty { setTier(key, current, media: media) }
    }

    static func label(_ thumbs: Int) -> String {
        switch thumbs {
        case 1: return "Not for me"
        case 2: return "I like this"
        case 3: return "Love this!"
        case 4: return "Mixed"
        case 5: return "All-timer"
        default: return "Rate"
        }
    }
    static func icon(_ thumbs: Int, filled: Bool = true) -> String {
        switch thumbs {
        case 1: filled ? "hand.thumbsdown.fill" : "hand.thumbsdown"
        case 3: "heart.fill"
        case 4: "minus.circle.fill"
        case 5: "star.fill"
        default: filled && thumbs == 2 ? "hand.thumbsup.fill" : "hand.thumbsup"
        }
    }
    static func key(_ media: HistoryEntry.Playback.Media) -> String? {
        media.key.hasPrefix("movie:") || media.key.hasPrefix("tv:") ? media.key : nil
    }

    /// Moves thumbs saved by earlier test builds (1-3) into tiers once.
    private static func migrate() {
        guard let old = UserDefaults.standard.dictionary(forKey: legacyStore) else { return }
        var all = UserDefaults.standard.dictionary(forKey: store) as? [String: String] ?? [:]
        for (key, value) in old { if let thumbs = value as? Int, (1...3).contains(thumbs) { all[key] = tier(forThumbs: thumbs, current: "") } }
        UserDefaults.standard.set(all, forKey: store)
        UserDefaults.standard.removeObject(forKey: legacyStore)
    }
}

/// Connects Interlude to Trakt on this phone. The Client ID and tokens live in the Keychain like other credentials and
/// never go into the profile code. Writes are spaced at least a second apart, as Trakt asks.
@MainActor
@Observable
final class TraktSync {
    static let shared = TraktSync()
    private static let keychainAccount = "Trakt"
    private static let autoSyncGap: Int64 = 30 * 60 * 1000

    struct Account: Codable { var clientID: String; var tokens: TraktClient.Tokens? }

    private(set) var account: Account?
    private(set) var status = ""
    private(set) var syncing = false
    private(set) var ratingRevision = 0
    var lastSync: Int64 { Int64(UserDefaults.standard.double(forKey: "trakt-last-sync")) }
    var connected: Bool { account?.tokens != nil }
    @ObservationIgnored weak var history: HistoryStore?

    @ObservationIgnored private var lastWrite: Date = .distantPast
    @ObservationIgnored private var lastAction: [String: String] = [:]
    @ObservationIgnored private var writes: Task<Void, Never>?
    @ObservationIgnored private var enrichTried = Set<String>()
    @ObservationIgnored private var episodeIDs: [String: Int] = [:]
    /// Refresh tokens are single-use, so concurrent callers share one refresh.
    @ObservationIgnored private var refreshing: Task<TraktClient.Tokens, Error>?

    private init() {
        if let stored = TorBox.key(account: Self.keychainAccount), let data = stored.data(using: .utf8) {
            account = try? JSONDecoder().decode(Account.self, from: data)
        }
    }

    private func save(_ value: Account) throws {
        let data = try JSONEncoder().encode(value)
        try TorBox.save(String(decoding: data, as: UTF8.self), account: Self.keychainAccount)
        account = value
    }

    func rememberClientID(_ id: String) throws { try save(Account(clientID: id, tokens: nil)) }

    func signedIn(clientID: String, tokens: TraktClient.Tokens) throws {
        try save(Account(clientID: clientID, tokens: tokens))
        UserDefaults.standard.removeObject(forKey: "trakt-last-sync")
    }

    func disconnect() {
        let old = account
        TorBox.remove(account: Self.keychainAccount)
        account = nil
        status = ""
        lastAction = [:]
        UserDefaults.standard.removeObject(forKey: "trakt-rating-edits")
        enrichTried = []
        UserDefaults.standard.removeObject(forKey: "trakt-last-sync")
        if let old, let tokens = old.tokens { Task { await TraktClient(clientID: old.clientID).revoke(tokens) } }
    }

    private func authorized() async throws -> (TraktClient, TraktClient.Tokens) {
        guard let account, let tokens = account.tokens else { throw TraktClient.Failure.signedOut }
        let client = TraktClient(clientID: account.clientID)
        guard tokens.stale, !tokens.refresh.isEmpty else { return (client, tokens) }
        if let refreshing { return (client, try await refreshing.value) }
        let task = Task { try await client.refresh(tokens) }
        refreshing = task
        defer { refreshing = nil }
        let fresh = try await task.value
        try save(Account(clientID: account.clientID, tokens: fresh))
        return (client, fresh)
    }

    /// Runs Trakt writes one at a time, at most one a second. Failures leave changes on this phone only.
    private func write(_ work: @escaping (TraktClient, TraktClient.Tokens) async throws -> Void) {
        guard connected else { return }
        let previous = writes
        writes = Task {
            await previous?.value
            let wait = 1.1 - Date().timeIntervalSince(lastWrite)
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            lastWrite = Date()
            do { let (client, tokens) = try await authorized(); try await work(client, tokens) }
            catch TraktClient.Failure.signedOut { status = TraktClient.Failure.signedOut.localizedDescription }
            catch { /* Best effort: the next sync catches up. */ }
        }
    }

    // MARK: Scrobbling and pushes

    /// Start, pause or stop with the percentage watched. Trakt marks a title watched when it stops above 80%.
    func scrobble(_ playback: HistoryEntry.Playback, action: String, time: Double, duration: Double) {
        guard connected, duration > 0, time.isFinite else { return }
        let progress = min(100, time * 100 / duration)
        if action == "stop" && progress < 1 { lastAction[playback.id] = nil; return }
        if action != "start" && lastAction[playback.id] == action { return }
        guard let body = TraktClient.scrobbleBody(playback, progress: progress) else { return }
        lastAction[playback.id] = action == "stop" ? nil : action
        write { [weak self] client, tokens in
            guard let self else { return }
            let full = TraktClient.withEpisodeID(body, await self.episodeID(body))
            let code = try await client.scrobble(tokens, action: action, body: full)
            if !(200..<300).contains(code), code != 409 { self.status = "Trakt didn’t accept a scrobble (\(code))." }
        }
    }

    /// Callers pass only titles that weren't already watched, because each call adds a play on Trakt.
    private func episodeID(_ body: [String: Any]) async -> Int? {
        guard let show = (body["show"] as? [String: Any])?["ids"] as? [String: Any], let id = show["tmdb"] as? Int,
              let episode = body["episode"] as? [String: Any], let season = episode["season"] as? Int,
              let number = episode["number"] as? Int else { return nil }
        let key = "\(id):\(season):\(number)"
        if let known = episodeIDs[key] { return known }
        guard let found = try? await Catalogue.episodeID(show: id, season: season, number: number) else { return nil }
        episodeIDs[key] = found
        return found
    }

    func markWatched(_ playbacks: [HistoryEntry.Playback]) {
        guard connected, !playbacks.isEmpty else { return }
        let body = TraktClient.historyBody(playbacks, at: RoomInvite.wallClock())
        guard ((body["movies"] as? [Any])?.count ?? 0) + ((body["shows"] as? [Any])?.count ?? 0) > 0 else { return }
        write { client, tokens in try await client.addHistory(tokens, body: body) }
    }

    func watchlist(_ media: HistoryEntry.Playback.Media, add: Bool) {
        guard let body = TraktClient.titleBody(media) else { return }
        write { client, tokens in try await client.watchlist(tokens, body: body, add: add) }
    }

    func rate(_ media: HistoryEntry.Playback.Media, thumbs: Int) {
        rate(media, tier: TitleRatings.tier(forThumbs: thumbs, current: ""))
    }

    func rate(_ media: HistoryEntry.Playback.Media, tier: String) {
        guard let key = TitleRatings.key(media) else { return }
        TitleRatings.setTier(key, tier, media: media)
        if connected {
            var edits = UserDefaults.standard.dictionary(forKey: "trakt-rating-edits") as? [String: Int64] ?? [:]
            edits[key] = RoomInvite.wallClock()
            UserDefaults.standard.set(edits, forKey: "trakt-rating-edits")
        }
        ratingRevision += 1
        guard let body = TraktClient.titleBody(media, rating: TraktClient.traktRating(tier)) else { return }
        write { client, tokens in try await client.rate(tokens, body: body, remove: tier.isEmpty) }
    }

    /// Ratings changed outside this class, such as a profile import.
    func ratingsChanged() {
        ratingRevision += 1
    }

    // MARK: Pulling

    func sync(force: Bool = false) async {
        guard connected, !syncing, let history else { return }
        guard force || RoomInvite.wallClock() - lastSync >= Self.autoSyncGap else { return }
        syncing = true
        status = "Syncing with Trakt…"
        defer { syncing = false }
        do {
            let (client, tokens) = try await authorized()
            let pulled = try await client.pull(tokens)
            let (changed, saved) = history.importTrakt(pulled.history, watchlist: pulled.watchlist)
            let edits = UserDefaults.standard.dictionary(forKey: "trakt-rating-edits") as? [String: Int64] ?? [:]
            let fresh = pulled.ratings.filter { (edits[$0.key] ?? 0) <= (pulled.ratedAt[$0.key] ?? 0) }
            TitleRatings.setAll(fresh.mapValues { TraktClient.tier($0) }, media: pulled.ratedMedia)
            ratingRevision += 1
            UserDefaults.standard.set(Double(RoomInvite.wallClock()), forKey: "trakt-last-sync")
            status = changed + saved == 0 ? "Up to date with Trakt."
                : "Synced \(changed) history \(changed == 1 ? "entry" : "entries") and \(saved) My List \(saved == 1 ? "title" : "titles") from Trakt."
            Task { await enrich(history) }
        } catch {
            status = (error as? TraktClient.Failure).map { _ in error.localizedDescription } ?? "Couldn’t reach Trakt. Try again later."
        }
    }

    /// Trakt sends no artwork, so imported titles get posters from TMDB when it's connected, in batches.
    private func enrich(_ history: HistoryStore) async {
        while true {
            var batch: [HistoryEntry.Playback.Media] = []
            for media in history.bareTitles() + TitleRatings.bare() where batch.count < 40 && enrichTried.insert(media.key).inserted {
                batch.append(media)
            }
            guard !batch.isEmpty else { return }
            for media in batch {
                guard let full = try? await Catalogue.details(CatalogueTitle(snapshot: media)) else { continue }
                history.enrich(full.media)
                TitleRatings.refresh(full.media)
            }
            ratingRevision += 1
        }
    }
}

#if canImport(UIKit)
/// The Trakt section of Profile → Connections: a device-code sign-in that needs only a Client ID.
@MainActor
struct TraktConnectionSection: View {
    private let trakt = TraktSync.shared
    @Environment(\.openURL) private var openURL
    @State private var clientID = TraktSync.shared.account?.clientID ?? ""
    @State private var device: TraktClient.DeviceCode?
    @State private var message = ""
    @State private var working = false
    @State private var signIn: Task<Void, Never>?

    var body: some View {
        Section {
            if trakt.connected {
                Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
                Text(trakt.status.isEmpty ? lastSynced : trakt.status).font(.footnote).foregroundStyle(.secondary)
                Text("What you watch here is scrobbled to Trakt. Watched titles, your watchlist, paused positions and ratings come back into History, My List and Continue Watching. Unwatching or removing history here stays on this phone.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Sync now") { Task { await trakt.sync(force: true) } }.disabled(trakt.syncing)
                Button("Disconnect", role: .destructive) { trakt.disconnect(); device = nil; message = "" }
            } else {
                Text("Keep your history, watchlist and ratings in step with Trakt and every app connected to it.")
                Text("1. Create a Trakt API app in Trakt's settings. Any name works; use urn:ietf:wg:oauth:2.0:oob as the redirect URI.\n2. Paste the app's Client ID below and get a sign-in code.")
                    .font(.footnote).foregroundStyle(.secondary)
                Link("Create a Trakt API app", destination: TraktClient.appsPage)
                TextField("Trakt Client ID", text: $clientID)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(working)
                Button(device == nil ? "Get sign-in code" : "New code") { start() }
                    .disabled(working || clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if let device {
                    Text(device.userCode.uppercased()).font(.system(.largeTitle, design: .monospaced).bold())
                        .frame(maxWidth: .infinity).textSelection(.enabled)
                        .accessibilityLabel("Sign-in code \(device.userCode.map(String.init).joined(separator: " "))")
                    Button("Open Trakt") { openURL(device.verificationURL) }
                }
                if working { ProgressView() }
                if !message.isEmpty { Text(message).font(.footnote).foregroundStyle(.orange) }
            }
        } header: { Label("Trakt", systemImage: "checklist") }
        .onDisappear { signIn?.cancel() }
    }

    private var lastSynced: String {
        trakt.lastSync == 0 ? "Not synced yet." : "Last synced " +
            Date(timeIntervalSince1970: TimeInterval(trakt.lastSync) / 1000).formatted(.relative(presentation: .named)) + "."
    }

    private func start() {
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id.range(of: "^[0-9A-Za-z]{20,100}$", options: .regularExpression) != nil else {
            message = "Paste the Client ID from your Trakt API app."; return
        }
        signIn?.cancel()
        working = true
        message = "Asking Trakt for a code…"
        signIn = Task {
            do {
                try trakt.rememberClientID(id)
                let client = TraktClient(clientID: id)
                let code = try await client.deviceCode()
                working = false
                device = code
                UIPasteboard.general.string = code.userCode
                message = "Open \(code.verificationURL.host() ?? "trakt.tv")\(code.verificationURL.path()), sign in, and enter this code. It’s copied for you. Waiting for Trakt…"
                var interval = code.interval
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(interval))
                    switch (try? await client.poll(code)) ?? .pending {
                    case .pending: continue
                    case .slowDown: interval += 5
                    case .authorized(let tokens):
                        try trakt.signedIn(clientID: id, tokens: tokens)
                        device = nil; message = ""
                        await trakt.sync(force: true)
                        return
                    case .denied: message = "Trakt sign-in was declined."; return
                    case .expired: message = "That code expired. Get a new one."; return
                    case .failed: message = "Trakt didn’t accept the sign-in. Check the Client ID and try again."; return
                    }
                }
            } catch is CancellationError {
            } catch {
                working = false
                message = error.localizedDescription
            }
        }
    }
}

/// Netflix-style rating control: not for me, like, love. Picking the current rating again clears it.
@MainActor
struct RatingMenu: View {
    let media: HistoryEntry.Playback.Media
    private let trakt = TraktSync.shared

    var body: some View {
        let _ = trakt.ratingRevision
        if let key = TitleRatings.key(media) {
            let tier = TitleRatings.tier(key)
            let current = tier == "S" ? 5 : tier == "C" ? 4 : TitleRatings.thumbs(tier)
            Menu {
                ForEach([3, 2, 1, 5, 4], id: \.self) { thumbs in
                    Button { trakt.rate(media, thumbs: current == thumbs ? 0 : thumbs) } label: {
                        Label(TitleRatings.label(thumbs) + (current == thumbs ? " ✓" : ""), systemImage: TitleRatings.icon(thumbs))
                    }
                }
            } label: {
                if current >= 4 {
                    Label(TitleRatings.label(current), systemImage: TitleRatings.icon(current))
                } else {
                    Label(TitleRatings.label(current), systemImage: TitleRatings.icon(current, filled: current != 0)).labelStyle(.iconOnly)
                }
            }
            .accessibilityLabel(current == 0 ? "Rate \(media.title)" : "Rated \(TitleRatings.label(current)). Change rating")
        }
    }
}
#endif
