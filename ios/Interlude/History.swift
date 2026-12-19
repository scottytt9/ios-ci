import Observation
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct HistoryEntry: Codable, Identifiable {
    struct Playback: Codable {
        struct Media: Codable {
            let key: String
            let kind: String
            let title: String
            let year: String?
            let id: Int?
            let description: String?
            let genres: [String]?
            let poster: String?
            let backdrop: String?
            let imdbId: String?
            let runtime: Double?
            var rating: Double? = nil
            var genre: String? = nil
            var releaseDate: String? = nil
            var provider: String? = nil

            var runtimeLabel: String? {
                guard let runtime, let minutes = Int(exactly: runtime.rounded(.down)), minutes > 0 else { return nil }
                if minutes < 60 { return "\(minutes)m" }
                return minutes % 60 == 0 ? "\(minutes / 60)h" : "\(minutes / 60)h \(minutes % 60)m"
            }
        }
        struct Episode: Codable { let season: Int; let number: Int; let title: String? }
        let id: String
        let media: Media
        let label: String?
        let episode: Episode?
    }
    let playback: Playback
    let time: Double
    let duration: Double
    let updated: Int64
    let complete: Bool
    let modified: Int64?
    let seriesOverride: Int64?
    var importedFromStremio: ImportedHistory? = nil
    var id: String { playback.id }
    var changed: Int64 { modified ?? updated }
}

struct ImportedHistory: Codable {
    let title: String
    let importedAt: Int64
    let watchedDate: String?
    let imdbRating: Double?
    let reportedPercent: Double?
}

struct HistoryFile: FileDocument, Codable {
    static var readableContentTypes: [UTType] { [.json] }
    var format = "interlude-watch-history"
    var version = 1
    var entries: [HistoryEntry]
    var removals: [String: Int64]?

    init(entries: [HistoryEntry] = [], removals: [String: Int64]? = nil) {
        self.entries = entries
        self.removals = removals
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, data.count <= 8 * 1024 * 1024 else { throw ProfileError.history }
        self = try JSONDecoder().decode(Self.self, from: data)
        guard isValid else { throw ProfileError.history }
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: try JSONEncoder().encode(self))
    }
}

@MainActor
@Observable
final class HistoryStore {
    private(set) var entries: [HistoryEntry] = []
    private(set) var list: [HistoryEntry.Playback.Media] = []
    private(set) var themes = ProfileThemes()
    private(set) var hiddenRecommendations = Set(UserDefaults.standard.stringArray(forKey: "hidden-recommendations-v1") ?? [])
    private var removals: [String: Int64] = [:]
    private let key = "watch-history-v1"
    private let persistence = DispatchQueue(label: "app.interlude.profile")

    init() {
        if let data = UserDefaults.standard.data(forKey: "profile-v1"), let profile = try? JSONDecoder().decode(ProfileFile.self, from: data) {
            list = profile.list
            themes = profile.themes
            entries = profile.history.entries.sorted { $0.updated > $1.updated }
            removals = profile.history.removals ?? [:]
        } else if let data = UserDefaults.standard.data(forKey: key), let file = try? JSONDecoder().decode(HistoryFile.self, from: data) {
            entries = file.entries.sorted { $0.updated > $1.updated }
            removals = file.removals ?? [:]
        }
        TraktSync.shared.history = self
        #if canImport(UIKit)
        Task { [weak self] in
            while self != nil && !Task.isCancelled {
                if self?.syncLinked == true && UIApplication.shared.applicationState == .active {
                    await self?.syncLondon()
                }
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
        #endif
    }

    private var previousUpload: Data?
    private var syncRevision = ""
    private struct SyncLibrary: Codable {
        let history: HistoryFile
        let list: [HistoryEntry.Playback.Media]
        let ratings: [ProfileFile.RatedTitle]
        let base: String
        var revision: String? = nil
    }

    struct Device: Decodable, Identifiable { let id, name: String; let current: Bool }
    private(set) var devices: [Device] = []
    private(set) var syncLinked = TorBox.key(account: "Private sync") != nil
    private(set) var syncing = false
    private(set) var syncStatus = ""

    func unlinkLondon() {
        guard !syncing else { return }
        devices = []
        TorBox.remove(account: "Private sync")
        UserDefaults.standard.removeObject(forKey: "private-sync-base")
        syncLinked = false
        syncStatus = "Disconnected. Your library is still here."
    }

    func syncLondon(code: String? = nil, revoke: String? = nil) async {
        guard !syncing, let secret = code ?? TorBox.key(account: "Private sync") else { return }
        guard secret.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
            syncStatus = "Check your private sync code."
            return
        }
        syncing = true
        defer { syncing = false }
        do {
            let history = HistoryFile(entries: entries.filter { !$0.id.hasPrefix("file:") },
                                      removals: removals.filter { !$0.key.hasPrefix("file:") })
            let local = SyncLibrary(history: history, list: list.filter { $0.kind != "file" },
                                    ratings: TitleRatings.export(),
                                    base: code == nil ? (UserDefaults.standard.string(forKey: "private-sync-base") ?? "") : "")
            var request = URLRequest(url: URL(string: "https://192.0.2.1/sync")!, timeoutInterval: 12)
            request.httpMethod = "POST"
            request.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let payload = try encoder.encode(local)
            if code == nil && previousUpload == payload {
                request.httpBody = try encoder.encode(["probe": syncRevision])
            } else { request.httpBody = payload }
            var body = try JSONSerialization.jsonObject(with: request.httpBody!) as? [String:Any] ?? [:]
            if let revoke { body = ["revoke":revoke] }
            body["device"] = "iPhone"
            request.httpBody = try JSONSerialization.data(withJSONObject:body)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ProfileError.invalid }
            struct Session: Decodable { let credential: String?; let devices: [Device]? }
            let session = try JSONDecoder().decode(Session.self, from:data)
            if let credential = session.credential {
                try TorBox.save(credential, account:"Private sync")
                syncLinked = true
            }
            devices = session.devices ?? []
            if revoke != nil { syncStatus = "Device disconnected."; return }
            if let probe = try JSONSerialization.jsonObject(with: data) as? [String: Any], probe["unchanged"] as? Bool == true {
                syncStatus = "Synced at " + Date().formatted(date: .omitted, time: .shortened)
                return
            }
            let next = try JSONDecoder().decode(SyncLibrary.self, from: data)
            guard next.history.isValid, next.list.allSatisfy({ ProfileFile.validID($0.key) }) else { throw ProfileError.invalid }
            if code != nil && session.credential == nil {
                try TorBox.save(secret, account: "Private sync")
                syncLinked = true
            }
            guard local.list.map({ $0.key }) == list.filter({ $0.kind != "file" }).map({ $0.key }),
                  local.ratings.map({ $0.media.key + $0.tier }).sorted() == TitleRatings.export().map({ $0.media.key + $0.tier }).sorted()
            else { syncStatus = "Library changed. Sync will retry."; return }
            list = next.list + list.filter { $0.kind == "file" }
            TitleRatings.merge(next.ratings, replacing: true)
            merge(next.history)
            previousUpload = payload
            syncRevision = next.revision ?? ""
            UserDefaults.standard.set(next.base, forKey: "private-sync-base")
            syncStatus = "Synced at " + Date().formatted(date: .omitted, time: .shortened)
        } catch { syncStatus = "Sync unavailable. Check your code and connection." }
    }

    var document: HistoryFile { HistoryFile(entries: entries, removals: removals) }
    var profile: ProfileFile { ProfileFile(history: document, list: list, themes: themes, ratings: TitleRatings.export()) }
    private(set) var hiddenCards = Set(UserDefaults.standard.stringArray(forKey:"up-next-hidden-v1") ?? [])
    func hideCard(_ key: String, hidden: Bool) {
        if hidden { hiddenCards.insert(key) } else { hiddenCards.remove(key) }
        if hiddenCards.count > 400, let old = hiddenCards.first(where:{ $0 != key }) { hiddenCards.remove(old) }
        UserDefaults.standard.set(hiddenCards.sorted(), forKey:"up-next-hidden-v1")
    }

    var unfinished: [HistoryEntry] {
        let completedShows = Dictionary(entries.compactMap { entry -> (String, Int64)? in
            let media = entry.playback.media
            return media.kind == "tv" && entry.id == media.key && entry.complete ? (media.key, entry.updated) : nil
        }, uniquingKeysWith: max)
        return entries.filter { entry in
            guard !entry.complete, entry.time > 0, entry.duration > entry.time else { return false }
            let media = entry.playback.media
            guard media.kind == "tv", entry.id != media.key, let completed = completedShows[media.key] else { return true }
            return entry.seriesOverride == completed
        }
    }

    func apply(_ profile: ProfileFile) {
        list = profile.list
        themes = profile.themes
        merge(profile.history)
        if let ratings = profile.ratings {
            TitleRatings.merge(ratings)
            TraktSync.shared.ratingsChanged()
        }
    }

    func selectTheme(_ id: String) {
        themes.selected = id
        save()
    }

    func saveTheme(name: String, background: String, accent: String) {
        let theme = ProfileTheme(id: "custom-" + UUID().uuidString.lowercased(), name: name, background: background, accent: accent)
        themes.custom.append(theme)
        selectTheme(theme.id)
    }

    func deleteTheme(_ id: String) {
        themes.custom.removeAll { $0.id == id }
        if themes.selected == id { themes.selected = ProfileTheme.presets[0].id }
        save()
    }

    var removedFromList: HistoryEntry.Playback.Media?
    func undoListRemoval() {
        guard let item = removedFromList else { return }
        removedFromList = nil
        if !list.contains(where: { $0.key == item.key }) { toggleSaved(item) }
    }

    func toggleSaved(_ media: HistoryEntry.Playback.Media) {
        let adding = !list.contains(where: { $0.key == media.key })
        removedFromList = adding ? nil : media
        if adding { list.insert(media, at: 0) } else { list.removeAll { $0.key == media.key } }
        save()
        TraktSync.shared.watchlist(media, add: adding)
    }

    func setRecommendationHidden(_ media: HistoryEntry.Playback.Media, hidden: Bool) {
        let keys = RecommendationProfile.identities(media)
        if hidden { hiddenRecommendations.formUnion(keys) }
        else { hiddenRecommendations.subtract(keys) }
        UserDefaults.standard.set(hiddenRecommendations.sorted(), forKey: "hidden-recommendations-v1")
    }

    func setWatched(_ playback: HistoryEntry.Playback, complete: Bool) {
        setWatched([playback], complete: complete)
    }

    func isWatched(_ playback: HistoryEntry.Playback) -> Bool {
        let prior = entries.first { $0.id == playback.id }
        if prior?.complete == true { return true }
        return completedSeries(for: playback).map { prior?.seriesOverride != $0.updated } ?? false
    }

    private func completedSeries(for playback: HistoryEntry.Playback) -> HistoryEntry? {
        guard playback.media.kind == "tv", playback.id != playback.media.key else { return nil }
        return entries.first { $0.id == playback.media.key && $0.complete }
    }

    func setWatched(_ items: [HistoryEntry.Playback], complete: Bool) {
        // Trakt adds a play for every push, so only titles that weren't watched before are sent.
        if complete { TraktSync.shared.markWatched(items.filter { !isWatched($0) }) }
        let now = RoomInvite.wallClock()
        var edits: [HistoryEntry] = []
        var deleted: [String: Int64] = [:]
        let priorEntries = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { newer, _ in newer })
        for playback in items {
            let prior = priorEntries[playback.id]
            let show = completedSeries(for: playback)
            let modified = max(now, (prior?.changed ?? 0) + 1, (removals[playback.id] ?? 0) + 1)
            if !complete && show == nil && (prior?.duration ?? 0) == 0 {
                if prior != nil { deleted[playback.id] = modified }
                continue
            }
            let duration = prior?.duration ?? 0
            let at = prior?.time ?? 0
            edits.append(HistoryEntry(playback: prior?.playback ?? playback, time: !complete && duration > 0 && at >= duration * 0.95 ? 0 : at,
                duration: duration, updated: now, complete: complete, modified: modified, seriesOverride: complete ? nil : show?.updated,
                importedFromStremio: prior?.importedFromStremio))
        }
        merge(HistoryFile(entries: edits, removals: deleted))
    }

    func merge(_ file: HistoryFile) {
        for (id, time) in file.removals ?? [:] { removals[id] = max(removals[id] ?? 0, time) }
        var table: [String: HistoryEntry] = [:]
        for entry in entries + file.entries where entry.changed > (removals[entry.id] ?? 0) {
            if entry.changed > (table[entry.id]?.changed ?? 0) { table[entry.id] = entry }
        }
        entries = table.values.sorted { $0.updated > $1.updated }
        save()
    }

    // MARK: Trakt imports

    /// Merges a Trakt pull in one pass and saves once. Each item is stamped with Trakt's own time, so a newer local
    /// edit or removal wins. Paused positions use the length already known here over Trakt's runtime, and a position
    /// within 2% of the local one is ignored, so our own scrobbles coming back change nothing.
    /// Returns how many history entries and My List titles changed. Nothing is pushed back to Trakt.
    func importTrakt(_ items: [TraktClient.Imported], watchlist: [HistoryEntry.Playback.Media]) -> (Int, Int) {
        var table = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { newer, _ in newer })
        var changed: [String: HistoryEntry] = [:]
        for item in items {
            let playback = item.playback
            guard ProfileFile.validID(playback.id), ProfileFile.validID(playback.media.key),
                  (1..<8_640_000_000_000_000).contains(item.at) else { continue }
            let prior = table[playback.id]
            guard (prior?.changed ?? 0) < item.at, (removals[playback.id] ?? 0) < item.at else { continue }
            var time = 0.0, duration = prior?.duration ?? 0
            if item.complete {
                if prior?.complete == true { continue }
            } else {
                guard item.fraction > 0, item.fraction < 1 else { continue }
                let known = prior?.duration ?? 0
                let length = known > 0 ? known : item.runtime > 0 ? item.runtime : (playback.media.runtime ?? 0) * 60
                guard length > 0, length <= 1_000_000 else { continue }
                if let prior, !prior.complete, known > 0, abs(prior.time / known - item.fraction) < 0.02 { continue }
                time = min(length, (length * item.fraction).rounded())
                duration = length
            }
            // Keep the richer local copy of the title (artwork, description) when there is one.
            let entry = HistoryEntry(playback: prior?.playback ?? playback, time: time, duration: duration, updated: item.at,
                                     complete: item.complete, modified: item.at, seriesOverride: nil,
                                     importedFromStremio: prior?.importedFromStremio)
            table[playback.id] = entry
            changed[playback.id] = entry
        }
        var known = Set(list.map(\.key))
        let added = watchlist.filter { ProfileFile.validID($0.key) && known.insert($0.key).inserted }
        list += added
        if !changed.isEmpty { merge(HistoryFile(entries: Array(changed.values))) } else if !added.isEmpty { save() }
        return (changed.count, added.count)
    }

    /// Catalogue titles in My List or history that have no artwork yet, newest first.
    func bareTitles() -> [HistoryEntry.Playback.Media] {
        var seen = Set<String>()
        return (list + entries.map(\.playback.media)).filter {
            $0.poster == nil && $0.backdrop == nil && $0.kind != "file" && $0.provider != "tvmaze" && seen.insert($0.key).inserted
        }
    }

    /// Replaces bare imported title details with full catalogue details, without changing edit times.
    func enrich(_ media: HistoryEntry.Playback.Media) {
        guard media.poster != nil || media.backdrop != nil else { return }
        list = list.map { $0.key == media.key && $0.poster == nil && $0.backdrop == nil ? media : $0 }
        entries = entries.map { entry in
            let old = entry.playback.media
            guard old.key == media.key, old.poster == nil, old.backdrop == nil else { return entry }
            return HistoryEntry(playback: .init(id: entry.playback.id, media: media, label: entry.playback.label, episode: entry.playback.episode),
                                time: entry.time, duration: entry.duration, updated: entry.updated, complete: entry.complete,
                                modified: entry.modified, seriesOverride: entry.seriesOverride, importedFromStremio: entry.importedFromStremio)
        }
        save()
    }

    /// Shows whose most recent entry is a finished catalogue episode, newest first, for "Up next".
    func finishedEpisodes(limit: Int = 12) -> [HistoryEntry.Playback] {
        var shows = Set<String>()
        var result: [HistoryEntry.Playback] = []
        // Marking a season or a Trakt import stamps many episodes with one time; then the furthest episode wins.
        func position(_ entry: HistoryEntry) -> Int {
            guard let episode = entry.playback.episode else { return -1 }
            return episode.season * 100_000 + episode.number
        }
        let ordered = entries.sorted { a, b in a.updated != b.updated ? a.updated > b.updated : position(a) > position(b) }
        for entry in ordered where entry.playback.media.kind == "tv" && shows.insert(entry.playback.media.key).inserted {
            guard result.count < limit else { break }
            if entry.playback.episode != nil, entry.id.hasPrefix("tv:"), isWatched(entry.playback) { result.append(entry.playback) }
        }
        return result
    }

    func remove(_ entry: HistoryEntry) {
        removals[entry.id] = max(RoomInvite.wallClock(), entry.changed + 1)
        entries.removeAll { $0.id == entry.id }
        save()
    }

    func restore(_ entry: HistoryEntry) {
        guard !entries.contains(where: { $0.id == entry.id }) else { return }
        let modified = max(RoomInvite.wallClock(), entry.changed + 1, (removals[entry.id] ?? 0) + 1)
        let restored = HistoryEntry(playback: entry.playback, time: entry.time, duration: entry.duration,
            updated: entry.updated, complete: entry.complete, modified: modified, seriesOverride: entry.seriesOverride,
            importedFromStremio: entry.importedFromStremio)
        merge(HistoryFile(entries: [restored]))
    }

    func record(playback: HistoryEntry.Playback, time: Double, duration: Double, complete: Bool) {
        guard duration.isFinite, duration > 0, time.isFinite, time >= 0 else { return }
        let prior = entries.first { $0.id == playback.id }
        let now = RoomInvite.wallClock()
        let entry = HistoryEntry(playback: playback, time: time, duration: duration, updated: now,
                                 complete: complete || prior?.complete == true,
                                 modified: max(now, (prior?.changed ?? 0) + 1, (removals[playback.id] ?? 0) + 1),
                                 seriesOverride: complete ? nil : prior?.seriesOverride, importedFromStremio: prior?.importedFromStremio)
        if let index = entries.firstIndex(where: { $0.id == playback.id }) { entries.remove(at: index) }
        let index = entries.firstIndex { $0.updated <= now } ?? entries.endIndex
        entries.insert(entry, at: index)
        save()
    }

    private func save() {
        let snapshot = profile
        persistence.async {
            if let data = try? JSONEncoder().encode(snapshot) { UserDefaults.standard.set(data, forKey: "profile-v1") }
        }
    }

    func flush() { persistence.sync {} }
}
