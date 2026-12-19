import Foundation

enum RecommendationKind: String, CaseIterable, Identifiable {
    case movie, tv

    var id: String { rawValue }
    var shelfTitle: String { self == .movie ? "Recommended Movies" : "Recommended TV Shows" }
    var name: String { self == .movie ? "Movies" : "TV Shows" }
}

struct RecommendationProfile {
    typealias Media = HistoryEntry.Playback.Media

    struct Plan {
        let kind: RecommendationKind
        let seeds: [Media]
        let genreQueries: [String]

        var signature: [String] { seeds.map(\.key) + genreQueries }
    }

    struct Candidate {
        let media: Media
        let votes: Int
        var seed: String? = nil
        var position = 0
    }

    struct Pick: Identifiable {
        let media: Media
        let reason: String?
        var id: String { media.key }
    }

    struct GenreOption: Identifiable {
        let id: Int
        let name: String
    }

    private struct Signal {
        var title: Media
        var watched = 0.0
        var saved = false
        var episodes: Set<String> = []
        /// Tier-list letter: S All-timer, A Loved it, B Liked it, C Mixed, D Hard pass.
        var tier = ""

        /// Tiers weigh as on Windows: S +8, A +5, B +2; Mixed and Hard pass count for nothing.
        var weight: Double {
            if tier == "C" || tier == "D" { return 0 }
            let rated: Double = tier == "S" ? 8 : tier == "A" ? 5 : tier == "B" ? 2 : 0
            return watched + (saved ? 1.5 : 0) + 0.23 * log2(Double(max(1, min(episodes.count, 6)))) + rated
        }

    }

    private struct GenreFamily {
        let name: String
        let labels: [String]
        let movies: String?
        let shows: String?

        init(_ name: String, _ labels: [String], _ movies: String?, _ shows: String?) {
            self.name = name
            self.labels = labels
            self.movies = movies
            self.shows = shows
        }

        func query(_ kind: RecommendationKind) -> String? { kind == .movie ? movies : shows }
    }

    private static let families = [
        GenreFamily("action and adventure", ["action", "adventure", "action & adventure"], "28|12", "10759"),
        GenreFamily("comedy", ["comedy"], "35", "35"),
        GenreFamily("drama", ["drama"], "18", "18"),
        GenreFamily("science fiction and fantasy", ["science fiction", "science-fiction", "fantasy", "sci-fi & fantasy"], "878|14", "10765"),
        GenreFamily("crime and mystery", ["crime", "mystery"], "80|9648", "80|9648"),
        GenreFamily("horror and thrillers", ["horror", "thriller"], "27|53", nil),
        GenreFamily("animation", ["animation"], "16", "16"),
        GenreFamily("family titles", ["family", "kids", "children"], "10751", "10751|10762"),
        GenreFamily("documentaries", ["documentary"], "99", "99"),
        GenreFamily("romance", ["romance"], "10749", nil),
        GenreFamily("war and history", ["war", "history", "war & politics"], "10752|36", "10768"),
        GenreFamily("reality TV", ["reality"], nil, "10764"),
        GenreFamily("westerns", ["western"], "37", "37"),
    ]

    private static let genreNames: [Int: String] = [
        12: "Adventure", 14: "Fantasy", 16: "Animation", 18: "Drama", 27: "Horror", 28: "Action",
        35: "Comedy", 36: "History", 37: "Western", 53: "Thriller", 80: "Crime", 99: "Documentary",
        878: "Science Fiction", 9648: "Mystery", 10402: "Music", 10749: "Romance", 10751: "Family",
        10752: "War", 10759: "Action & Adventure", 10762: "Kids", 10763: "News", 10764: "Reality",
        10765: "Sci-Fi & Fantasy", 10766: "Soap", 10767: "Talk", 10768: "War & Politics", 10770: "TV Movie",
    ]

    static func genreNames(for ids: [Int]) -> [String] { ids.compactMap { genreNames[$0] } }

    private let signals: [Signal]
    private let seen: Set<String>
    private let otherProviderTitles: [String: [Media]]
    private let today: String
    var hasSignals: Bool { signals.contains { $0.weight > 0 } }

    init(entries: [HistoryEntry], saved: [Media], ratings: [(media: Media, tier: String)] = [], now: Date = Date()) {
        let nowMilliseconds = now.timeIntervalSince1970 * 1000
        today = now.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        var signals: [String: Signal] = [:]
        var visited: Set<String> = []
        var aliases: [String: [Media]] = [:]
        let knownIDs = Dictionary((entries.map(\.playback.media) + saved + ratings.map { $0.media }).compactMap { title in
            Self.imdb(title).map { (title.key, $0) }
        }, uniquingKeysWith: { first, _ in first })

        func update(_ title: Media, weight: Double = 0, saved: Bool = false, episode: String? = nil, tier: String = "") {
            guard RecommendationKind(rawValue: title.kind) != nil else { return }
            visited.formUnion(Self.identities(title))
            if let alias = Self.alias(title) {
                if aliases[alias]?.contains(where: { $0.key == title.key }) != true {
                    aliases[alias, default: []].append(title)
                }
            }
            let identity = knownIDs[title.key] ?? title.key
            var signal = signals[identity] ?? Signal(title: title)
            if signal.title.provider == "tvmaze" && title.provider != "tvmaze" ||
                Self.tags(signal.title).isEmpty && !Self.tags(title).isEmpty && signal.title.provider == title.provider {
                signal.title = title
            }
            signal.watched = max(signal.watched, weight)
            signal.saved = signal.saved || saved
            if !tier.isEmpty { signal.tier = tier }
            if let episode { signal.episodes.insert(episode) }
            signals[identity] = signal
        }

        for entry in entries {
            let duration = entry.duration
            let progress = duration > 0 && entry.time >= max(30, min(480, duration * 0.15))
            guard entry.complete || progress else { continue }
            let days = max(0, (nowMilliseconds - Double(entry.updated)) / 86_400_000)
            let freshness = 0.25 + 0.75 * pow(2, -days / 150)
            let fraction = duration > 0 ? min(1, max(0, entry.time / duration)) : 0
            let weight = (entry.complete ? 3.0 : 0.45 + 2.2 * fraction) * freshness
            let episode = entry.playback.episode.map { "\($0.season):\($0.number)" }
            update(entry.playback.media, weight: weight, episode: entry.complete ? episode : nil)
        }
        for title in saved { update(title, saved: true) }
        for rating in ratings where TitleRatings.tiers.contains(rating.tier) { update(rating.media, tier: rating.tier) }
        self.signals = signals.values.sorted { a, b in a.weight == b.weight ? a.title.key < b.title.key : a.weight > b.weight }
        self.seen = visited
        self.otherProviderTitles = aliases
    }

    func plan(for kind: RecommendationKind) -> Plan {
        let preferences = taste(for: kind)
        let queries = preferences.keys.sorted {
            let left = preferences[$0, default: 0]
            let right = preferences[$1, default: 0]
            return left == right ? $0 < $1 : left > right
        }.compactMap { Self.families[$0].query(kind) }
        var eligible = signals.filter { $0.title.kind == kind.rawValue && $0.title.provider != "tvmaze" && ($0.title.id ?? 0) > 0 }
            .filter { $0.weight > 0 }
            .map { (signal: $0, genres: Self.tags($0.title)) }
        var chosen: [Set<Int>] = []
        var seeds: [Media] = []
        while !eligible.isEmpty && seeds.count < 5 {
            func score(_ index: Int) -> Double {
                let source = eligible[index]
                let similarity = chosen.map { Self.overlap(source.genres, $0) }.max() ?? 0
                return source.signal.weight / (1 + 1.5 * similarity)
            }
            let index = eligible.indices.max { score($0) < score($1) } ?? 0
            let source = eligible.remove(at: index)
            seeds.append(source.signal.title)
            chosen.append(source.genres)
        }
        return .init(kind: kind, seeds: seeds, genreQueries: Array(queries.prefix(4)))
    }

    static func availableGenres(in candidates: [Candidate]) -> [GenreOption] {
        let available = Set(candidates.flatMap { tags($0.media) })
        return available.map { GenreOption(id: $0, name: families[$0].name.localizedCapitalized) }
            .sorted { $0.name < $1.name }
    }

    func rank(for kind: RecommendationKind, candidates: [Candidate], hidden: Set<String>, limit: Int = 30,
              selectedGenres: Set<Int> = [], moreVariety: Bool = false) -> [Pick] {
        let preferences = taste(for: kind)
        // "Not for me" lowers titles in the same genres, as the Windows "Hard pass" tier does.
        var aversion: [Int: Double] = [:]
        for signal in signals where (signal.tier == "C" || signal.tier == "D") && signal.title.kind == kind.rawValue {
            let tags = Self.tags(signal.title)
            let strength = signal.tier == "D" ? 0.85 : 0.3
            for tag in tags { aversion[tag] = min(1, aversion[tag, default: 0] + strength / sqrt(Double(max(1, tags.count)))) }
        }
        let origins = Dictionary(signals.map { ($0.title.key, $0) }, uniquingKeysWith: { first, _ in first })
        var pool: [String: (candidate: Candidate, sources: [String: Double])] = [:]
        for candidate in candidates {
            let title = candidate.media
            guard title.kind == kind.rawValue, Self.identities(title).isDisjoint(with: seen),
                  Self.identities(title).isDisjoint(with: hidden),
                  title.releaseDate.map({ $0.isEmpty || $0 <= today }) != false else { continue }
            if let alias = Self.alias(title), otherProviderTitles[alias]?.contains(where: {
                title.provider != $0.provider && (Self.imdb(title) == nil || Self.imdb($0) == nil)
            }) == true { continue }
            let key = title.key
            var entry = pool[key] ?? (candidate, [:])
            if candidate.votes > entry.candidate.votes || Self.imdb(entry.candidate.media) == nil && Self.imdb(title) != nil {
                entry.candidate = candidate
            }
            if let seed = candidate.seed, let origin = origins[seed] {
                let relation = min(1, 0.38 + 0.18 * origin.weight) / (1 + Double(candidate.position) / 22)
                entry.sources[seed] = max(relation, entry.sources[seed, default: 0])
            }
            pool[key] = entry
        }

        typealias Ranked = (pick: Pick, score: Double, genres: Set<Int>, sources: Set<String>)
        var ranked: [Ranked] = []
        for (candidate, sources) in pool.values {
            let title = candidate.media
            let tags = Self.tags(title)
            guard selectedGenres.isEmpty || !tags.isDisjoint(with: selectedGenres) else { continue }
            let genres = tags.sorted {
                let left = preferences[$0, default: 0]
                let right = preferences[$1, default: 0]
                return left == right ? $0 < $1 : left > right
            }
            let strongest = genres.first.map { preferences[$0, default: 0] } ?? 0
            let second = genres.dropFirst().first.map { preferences[$0, default: 0] } ?? 0
            let confidence = Double(max(0, candidate.votes)) / (Double(max(0, candidate.votes)) + 100)
            let rating = title.rating ?? 6.3
            let quality = rating.isFinite ? (min(10, max(0, rating)) - 6.3) * confidence * 0.3 : 0
            let relations = sources.values.sorted(by: >)
            let relation = 1.05 * (relations.first ?? 0) + 0.35 * (relations.dropFirst().first ?? 0)
            let penalty = tags.reduce(0.0) { $0 + aversion[$1, default: 0] } / Double(max(1, tags.count))
            let score = 1.35 * sqrt(strongest) + 0.25 * second + relation + quality + (title.poster == nil ? 0 : 0.06) - penalty
            let genreReason = genres.first.flatMap { strongest >= 0.3 ? "Matches your interest in \(Self.families[$0].name)" : nil }
            let selectedLabels = genres.filter { selectedGenres.contains($0) }.map { Self.families[$0].name.localizedCapitalized }
            let strongestSeed = sources.max { $0.value < $1.value }.flatMap { origins[$0.key] }
            let ratedReason = strongestSeed.flatMap { seed in
                ["S", "A", "B"].contains(seed.tier) ? "Because you \(seed.tier == "B" ? "liked" : "loved") \(seed.title.title)" : nil
            }
            let reason = selectedLabels.isEmpty ? ratedReason ?? genreReason ?? (sources.isEmpty ? nil : "Fits your viewing tastes")
                : selectedLabels.joined(separator: " · ")
            ranked.append((.init(media: title, reason: reason), score, tags, Set(sources.keys)))
        }

        var picks: [Pick] = []
        var remaining = ranked.sorted { a, b in a.score == b.score ? a.pick.id < b.pick.id : a.score > b.score }
        var recent: [Ranked] = []
        var emitted: Set<String> = []
        while !remaining.isEmpty && picks.count < limit {
            var index = 0
            var best = -Double.infinity
            for (position, candidate) in remaining.enumerated() {
                if candidate.score <= best { break }
                let repetition = recent.reduce(0.0) { penalty, previous in
                    penalty + 0.34 * Self.overlap(candidate.genres, previous.genres)
                        + 0.42 * Self.overlap(candidate.sources, previous.sources)
                }
                let score = candidate.score - (moreVariety ? 1.75 : 1) * repetition
                if score > best { best = score; index = position }
            }
            let next = remaining.remove(at: index)
            let keys = Self.identities(next.pick.media)
            guard emitted.isDisjoint(with: keys) else { continue }
            emitted.formUnion(keys)
            picks.append(next.pick)
            recent.append(next)
            if recent.count > 5 { recent.removeFirst() }
        }
        return picks
    }

    static func identities(_ title: Media) -> Set<String> {
        Set([title.key, imdb(title)].compactMap { $0 })
    }

    private static func overlap<T>(_ left: Set<T>, _ right: Set<T>) -> Double {
        let shared = left.intersection(right).count
        return shared == 0 ? 0 : Double(shared) / Double(left.count + right.count - shared)
    }

    private static func imdb(_ title: Media) -> String? {
        guard let id = title.imdbId?.lowercased(), id.hasPrefix("tt"), id.count > 2,
              id.dropFirst(2).allSatisfy(\.isNumber) else { return nil }
        return id
    }

    private static func alias(_ title: Media) -> String? {
        guard let year = title.year, year.count == 4, year.allSatisfy(\.isNumber) else { return nil }
        let name = title.title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en"))
            .filter { $0.isLetter || $0.isNumber }.lowercased()
        return name.isEmpty ? nil : "\(title.kind):\(year):\(name)"
    }

    private static func tags(_ title: Media) -> Set<Int> {
        let labels = title.genres.flatMap { $0.isEmpty ? nil : $0 } ?? title.genre.map { [$0] } ?? []
        let lowered = Set(labels.map { $0.lowercased() })
        return Set(families.indices.filter { !lowered.isDisjoint(with: families[$0].labels) })
    }

    private func taste(for kind: RecommendationKind) -> [Int: Double] {
        func normalized(_ signals: [Signal]) -> [Int: Double] {
            var weight: [Int: Double] = [:]
            // "Not for me" weighs nothing, so its genres never become a query.
            for signal in signals where signal.weight > 0 {
                let tags = Self.tags(signal.title)
                for tag in tags { weight[tag, default: 0] += signal.weight / sqrt(Double(tags.count)) }
            }
            let maxWeight = max(1, weight.values.max() ?? 1)
            return weight.mapValues { $0 / maxWeight }
        }
        let same = normalized(signals.filter { $0.title.kind == kind.rawValue })
        let other = normalized(signals.filter { $0.title.kind != kind.rawValue })
        var result = same
        for (genre, weight) in other { result[genre, default: 0] += weight * (same.isEmpty ? 0.68 : 0.24) }
        return result
    }
}
