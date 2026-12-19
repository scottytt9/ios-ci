import AVFoundation
import Foundation

@main
enum ProtocolTests {
    static func main() throws {
        for (choice, tier) in [(1, "D"), (2, "B"), (3, "A"), (4, "C"), (5, "S")] {
            precondition(TitleRatings.tier(forThumbs: choice, current: "") == tier)
            precondition(TraktClient.tier(TraktClient.traktRating(tier)) == tier)
        }
        precondition(TraktClient.tier(6) == "C")
        precondition(TitleRatings.tier(forThumbs: 0, current: "S").isEmpty)
        recommendationChecks()
        playbackSessionChecks()
        playbackLanguageChecks()
        try OnlineSubtitleTests.run()
        RoomSourceTests.run()
        try compactInviteChecks()
        var gate = RoomBufferGate()
        precondition(!gate.update(true, at: 0))
        precondition(!gate.update(false, at: 500))
        precondition(!gate.update(true, at: 600))
        precondition(gate.update(true, at: 1_800))
        precondition(gate.update(false, at: 2_000))
        precondition(gate.update(true, at: 2_600))
        precondition(gate.update(false, at: 2_700))
        precondition(!gate.update(false, at: 3_400))
        var drift = RoomDriftCorrection()
        precondition(!drift.shouldSeek(drift: 0.9, playing: true, explicit: false, ready: true, at: 0))
        precondition(!drift.shouldSeek(drift: 2, playing: true, explicit: false, ready: false, at: 0))
        precondition(drift.shouldSeek(drift: 2, playing: true, explicit: false, ready: true, at: 1))
        precondition(!drift.shouldSeek(drift: 2, playing: true, explicit: false, ready: true, at: 1_000))
        precondition(drift.shouldSeek(drift: 2, playing: true, explicit: true, ready: false, at: 1_000))

        precondition(PlaybackFailure.prefersCompatibility("Episode.MKV"))
        precondition(PlaybackFailure.prefersCompatibility("sample.webm"))
        precondition(!PlaybackFailure.prefersCompatibility("sample.mp4"))
        precondition(!PlaybackFailure.prefersCompatibility("playlist.m3u8"))
        let unsupported = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.decoderNotFound.rawValue)
        precondition(PlaybackFailure(error: unsupported, status: nil, local: true).canTryAnotherDecoder)
        precondition(PlaybackFailure(error: unsupported, status: 403, local: false) == .access)
        let offline = NSError(domain: NSURLErrorDomain, code: URLError.notConnectedToInternet.rawValue)
        let wrapped = NSError(domain: AVFoundationErrorDomain, code: unsupported.code, userInfo: [NSUnderlyingErrorKey: offline])
        precondition(PlaybackFailure(error: wrapped, status: nil, local: false) == .connection)
        precondition(PlaybackFailure.startupTimeoutMessage(local: true).contains("Files"))
        precondition(PlaybackFailure.startupTimeoutMessage(local: false).contains("retry"))
        print("Playback format selection, failure classification and startup recovery passed.")

        let now: Int64 = 1_800_000_000_000
        let code = RoomInvite(room: "12345678-1234-1234-1234-123456789012", role: "offer", expires: now + 1000,
                              sdp: "v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n",
                              ice: [.init(mid: "0", index: 0, sdp: "candidate:test")])
        let encoded = try code.encode()
        let decoded = try RoomInvite.decode(encoded, now: now)
        precondition(decoded == code)
        precondition((try? RoomInvite.decode(encoded, now: now + 2000)) == nil)
        precondition((try? RoomInvite.decode(encoded + "!", now: now)) == nil)

        for rate in [8_000.0, 16_000.0, 24_000.0, 44_100.0, 48_000.0] {
            let samples = Array(repeating: Float(-0.5), count: Int(rate / 25))
            let packetizer = VoiceFrames()
            var packets: [Data] = []
            samples.withUnsafeBufferPointer { packetizer.capture($0, rate: rate) { packets.append($0) } }
            precondition(packets.count == 2 && packets.allSatisfy { $0.count == VoiceFrames.bytes })
            var rendered = Array(repeating: Float(0), count: VoiceFrames.samples)
            rendered.withUnsafeMutableBufferPointer { VoiceFrames.render(packets[0], into: $0.baseAddress!) }
            precondition(rendered.allSatisfy { abs($0 + 0.5) < 0.001 })
        }
        print("Room code round-trip, expiry and five PCM sample rates passed.")

        let wire: [String: Any] = ["kind": "tv", "id": 1396, "name": "Breaking Bad", "year": "2008", "season": 2, "episode": 3]
        let shared = RoomTitle.read(wire)
        precondition(shared?.playback.id == "tv:1396:2:3")
        precondition(shared?.playback.episode?.number == 3)
        precondition(RoomTitle.read(wire.merging(["episode": 0]) { _, new in new }) == nil)
        precondition(RoomTitle.read(wire.merging(["kind": "file"]) { _, new in new }) == nil)
        print("Shared movie and episode identifiers validated.")

        let srt = "1\r\n00:00:01,000 --> 00:00:08,000\r\n<i>First</i>\r\n\r\n2\r\n00:00:03,000 --> 00:00:06,000\r\nSecond\r\n"
        let captions = try ExternalCaptions(name: "sample.srt", text: srt)
        precondition(captions.text(at: 0.9).isEmpty)
        precondition(captions.text(at: 3) == "First\nSecond")
        precondition(captions.text(at: 6) == "First" && captions.text(at: 8).isEmpty)
        let webVTT = try ExternalCaptions(name: "sample.vtt", text: "WEBVTT\n\n00:01.000 --> 00:02.000 align:center\nReady.\n")
        precondition(webVTT.text(at: 1.5) == "Ready.")
        try subtitleTimingChecks()

        let chapters: [VideoChapter] = [.init(title: "Opening credits", start: 20), .init(title: "Part 1", start: 60), .init(title: "End credits", start: 3_450)]
        let timeline = PlaybackTimeline(chapters: chapters, duration: 3_600, community: nil)
        precondition(timeline.intro?.end == 60 && timeline.advanceAtCredits)
        let withStinger = PlaybackTimeline(chapters: chapters + [.init(title: "Epilogue", start: 3_540)], duration: 3_600, community: nil)
        precondition(withStinger.credits?.end == 3_540 && !withStinger.advanceAtCredits)
        let otherCut = PlaybackTimeline.Community(intro: .init(start: 30, end: 70), recap: .init(start: 0, end: 40),
                                                  outro: .init(start: 3_150, end: 3_300), postCredits: nil)
        let mismatched = PlaybackTimeline(duration: 3_600, community: otherCut)
        precondition(mismatched.intro == nil && mismatched.recap == nil)
        let recap = PlaybackTimeline.Community(intro: nil, recap: .init(start: 0, end: 28), outro: nil, postCredits: nil)
        precondition(PlaybackTimeline(chapters: chapters, duration: 3_600, community: recap).recap?.end == 20)
        let chapterRecap = PlaybackTimeline(chapters: chapters + [.init(title: "Previously on Interlude", start: 0)], duration: 3_600, community: nil)
        precondition(chapterRecap.recap?.end == 20)
        print("SRT, WebVTT, overlapping captions, intro and credits safeguards passed.")

        if let path = CommandLine.arguments.dropFirst().first {
            let code = try String(contentsOfFile: path, encoding: .utf8)
            let profile = try ProfileFile.decode(code)
            precondition(profile.history.entries.first?.time == 123.5)
            precondition(profile.history.removals?["movie:40"] == 1_777_000_000_001)
            precondition(profile.list.first?.title == "Épisode test")
            precondition(profile.themes.active.accent == "#fbe44a")
            let importedFile = try ProfileFile.read(from: URL(fileURLWithPath: path))
            precondition(importedFile.history.entries.first?.time == 123.5)
            let roundTrip = try ProfileFile.decode(profile.encode())
            precondition(roundTrip.history.entries.first?.playback.episode?.number == 3)
            print("Windows profile code, resume, list, theme, and re-export passed.")
        }
        let poster = "https://image.tmdb.org/t/p/w500/qJ2tW6WMUDux911r6m7haRef0WH.jpg"
        let card = ArtworkRequest(poster, size: CGSize(width: 110, height: 165), scale: 3)
        precondition(card?.fetchURL.absoluteString == "https://image.tmdb.org/t/p/w342/qJ2tW6WMUDux911r6m7haRef0WH.jpg")
        precondition(card?.url.absoluteString == poster)
        precondition(card?.smallerURL?.absoluteString == "https://image.tmdb.org/t/p/w185/qJ2tW6WMUDux911r6m7haRef0WH.jpg")
        let hero = ArtworkRequest("https://image.tmdb.org/t/p/original/b.jpg", size: CGSize(width: 430, height: 600), scale: 3)
        precondition(hero?.fetchURL.absoluteString == "https://image.tmdb.org/t/p/w1280/b.jpg")
        let tvmaze = "https://static.tvmaze.com/uploads/images/medium_portrait/610/1525272.jpg"
        precondition(ArtworkRequest(tvmaze, size: CGSize(width: 100, height: 150), scale: 2)?.fetchURL.absoluteString == tvmaze)
        precondition(ArtworkRequest("http://image.tmdb.org/t/p/w500/a.jpg", size: CGSize(width: 100, height: 150), scale: 2) == nil)
        precondition(ArtworkRequest(poster, size: .zero, scale: 2) == nil)
        print("Artwork renditions passed.")
    }

    private static func subtitleTimingChecks() throws {
        let timed = try ExternalCaptions(name: "timed.srt", text: """
        1
        00:00:01,000 --> 00:00:02,000
        Before

        2
        00:00:07,000 --> 00:00:08,000
        After
        """)
        precondition(timed.text(at: 1) == "Before")
        precondition(timed.text(at: 7) == "After" && timed.text(at: 0.9).isEmpty)
        precondition(timed.text(at: 1.1, delay: SubtitleTiming.step).isEmpty)
        precondition(timed.text(at: 1.25, delay: SubtitleTiming.step) == "Before")
        precondition(timed.text(at: 0.75, delay: -SubtitleTiming.step) == "Before")
        precondition(timed.text(at: 2.25, delay: SubtitleTiming.step).isEmpty)
        precondition(timed.text(at: .nan).isEmpty && timed.text(at: 1, delay: .infinity).isEmpty)
        let landing = SubtitleTiming.Landing(target: 7, waitUntil: 750)
        precondition(landing.waiting(at: 1, now: 0))
        precondition(!landing.waiting(at: 7.1, now: 100))
        precondition(!landing.waiting(at: 6.5, now: 751))

        let withHeader = """
        \u{FEFF}WEBVTT


        NOTE
        00:01.000 --> 00:02.000
        Ignored

        actual-cue
        00:01.000 --> 00:03.000 align:left
        Piñata
        """
        let paragraph = try ExternalCaptions(name: "bom.vtt", text: withHeader)
        precondition(paragraph.text(at: 1) == "Piñata")
        for encoding in [String.Encoding.utf16, .utf16BigEndian, .utf16LittleEndian] {
            let raw = withHeader.dropFirst().data(using: encoding)!
            let decoded = ExternalCaptions.decode(raw)!
            let file = try ExternalCaptions(name: "unicode.vtt", text: decoded)
            precondition(file.text(at: 2) == "Piñata")
        }
        let legacy = Data("1\n00:00:01,000 --> 00:00:02,000\n".utf8) + Data([0x93]) + Data("Caf".utf8) + Data([0xE9, 0x94])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".srt")
        defer { try? FileManager.default.removeItem(at: url) }
        try legacy.write(to: url)
        let local = try ExternalCaptions.importFile(url)
        precondition(local.text(at: 1.25) == "“Café”")
        let large = Data(count: 8 * 1024 * 1024 + 1)
        try large.write(to: url)
        do {
            _ = try ExternalCaptions.importFile(url)
            preconditionFailure("Oversize subtitle file loaded")
        } catch ExternalCaptions.CaptionError.size {}
        print("Timed SRT, Unicode and legacy subtitle files, VTT comments, seek landing and delay passed.")
    }

    private static func playbackSessionChecks() {
        var stall = PlaybackStallWatch()
        precondition(!stall.stalled(at: 1_000, position: 18, expectingProgress: true))
        precondition(!stall.stalled(at: 20_999, position: 18, expectingProgress: true))
        precondition(stall.stalled(at: 21_000, position: 18, expectingProgress: true))
        precondition(!stall.stalled(at: 21_100, position: 18.4, expectingProgress: true))
        precondition(!stall.stalled(at: 35_000, position: 18.4, expectingProgress: false))
        precondition(!stall.stalled(at: 90_000, position: 18.4, expectingProgress: true))
        precondition(stall.stalled(at: 110_000, position: 18.4, expectingProgress: true))

        var clock = NowPlayingClock()
        precondition(clock.shouldPublish(generation: 1, at: 0, position: 15, duration: 120, rate: 1))
        for tick in 1...120 {
            let now = Int64(tick * 300)
            precondition(!clock.shouldPublish(generation: 1, at: now, position: 15 + Double(now) / 1_000,
                                              duration: 120, rate: 1))
        }
        precondition(clock.shouldPublish(generation: 1, at: 36_300, position: 51, duration: 120, rate: 0))
        precondition(!clock.shouldPublish(generation: 1, at: 39_000, position: 51, duration: 120, rate: 0))
        precondition(clock.shouldPublish(generation: 1, at: 39_300, position: 70, duration: 120, rate: 0))
        precondition(clock.shouldPublish(generation: 1, at: 39_600, position: 70, duration: 120, rate: 2))
        precondition(!clock.shouldPublish(generation: 1, at: 39_900, position: 70.6, duration: 120, rate: 2))
        precondition(clock.shouldPublish(generation: 1, at: 40_200, position: 83, duration: 120, rate: 2))
        precondition(clock.shouldPublish(generation: 1, at: 40_500, position: 84, duration: 180, rate: 2))
        precondition(clock.shouldPublish(generation: 2, at: 40_800, position: 84.6, duration: 180, rate: 2))
        print("Playback stalls, progress changes and system media clock passed.")
    }

    private static func playbackLanguageChecks() {
        precondition(TrackLanguage.normalize("ENG") == "en")
        precondition(TrackLanguage.normalize("off") == nil)
        precondition(TrackLanguage.normalize("pob") == "pt-br")
        precondition(TrackLanguage.identify(nil, name: "Track 2: Japanese (Stereo)") == "ja")
        precondition(TrackLanguage.identify(nil, name: "Unknown track 4") == nil)
        precondition(TrackLanguage.identify(nil, name: "English commentary") == "en")
        precondition(TrackLanguage.bestMatch(for: "pt-BR", in: ["pt-PT", "por", "pob"]) == 2)
        precondition(TrackLanguage.bestMatch(for: "pt-BR", in: ["pt-PT", "por"]) == 1)
        precondition(TrackLanguage.bestMatch(for: "en-GB", in: ["en-US", "eng"]) == 1)
        precondition(TrackLanguage.matches("es-419", "spa"))
        precondition(!TrackLanguage.matches("zh-Hans", "zh-TW"))
        precondition(!TrackLanguage.matches("sr-Latn", "sr-Cyrl"))
        precondition(TrackLanguage.looksForced("English (Forced)"))
        precondition(!TrackLanguage.looksForced("enforced"))

        let suite = "interlude-language-tests-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var preferences = PlaybackLanguagePreferences.load(from: defaults)
        precondition(preferences.audioLanguage == "" && preferences.subtitleBehavior == .automatic && !preferences.onlineSubtitles)
        defaults.set("English (UK)", forKey: "audio-language")
        defaults.set("spa", forKey: "subtitle-language")
        preferences = PlaybackLanguagePreferences.load(from: defaults)
        precondition(preferences.audioLanguage == "en-gb" && preferences.subtitleBehavior == .on && preferences.subtitleLanguage == "es")
        precondition(preferences.subtitlePlan(audio: "spa") == .full)
        defaults.set("off", forKey: "subtitle-language")
        precondition(PlaybackLanguagePreferences.load(from: defaults).subtitleBehavior == .off)
        preferences.subtitleBehavior = .automatic
        preferences.subtitleLanguage = "es-419"
        preferences.onlineSubtitles = true
        preferences.save(to: defaults)
        precondition(PlaybackLanguagePreferences.load(from: defaults) == preferences)
        precondition(preferences.subtitlePlan(audio: "en") == .full)
        precondition(preferences.subtitlePlan(audio: "spa") == .forced)
        precondition(preferences.subtitlePlan(audio: nil) == .forced)
        preferences.subtitleBehavior = .off
        precondition(preferences.subtitlePlan(audio: "ja") == .off)
        print("Audio and subtitle language matching, defaults and migration passed.")
    }

    private static func compactInviteChecks() throws {
        for hostingKey in ["", String(repeating: "a", count: 64)] {
            let host = try RoomRelay(endpoint: "room.account.workers.dev", incoming: nil, hostingKey: hostingKey)
            precondition(host.code.hasPrefix("INTERLUDE-R3:room.account:"))
            let legacy = try RoomRelay.compatibleInvite(host.code)
            let compact = try RoomRelay(endpoint: "", incoming: host.code)
            let compatible = try RoomRelay(endpoint: "", incoming: legacy)
            precondition(compact.url == compatible.url && compact.voiceKey == host.voiceKey && compact.voiceKey == compatible.voiceKey)
            precondition(compact.code.isEmpty && host.code.count + 30 < legacy.count)
            precondition((try? RoomRelay(endpoint: "", incoming: host.code + "=")) == nil)
        }
        print("Compact and compatible relay invites matched for both voice modes.")
    }

    private static func recommendationChecks() {
        typealias Media = HistoryEntry.Playback.Media
        func title(_ kind: String, _ id: Int, _ name: String, _ genre: String, imdb: String? = nil, date: String? = nil) -> Media {
            .init(key: "\(kind):\(id)", kind: kind, title: name, year: "2020", id: id, description: nil, genres: [genre],
                  poster: nil, backdrop: nil, imdbId: imdb, runtime: nil, rating: 8, releaseDate: date)
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func watched(_ media: Media, position: Double = 1500, complete: Bool = true, episode: Int? = nil) -> HistoryEntry {
            let playback = HistoryEntry.Playback(id: episode.map { "\(media.key):1:\($0)" } ?? media.key, media: media, label: nil,
                episode: episode.map { .init(season: 1, number: $0, title: nil) })
            return .init(playback: playback, time: position, duration: 1800, updated: 1_800_000_000_000,
                         complete: complete, modified: nil, seriesOverride: nil)
        }

        let film = title("movie", 1, "Night Train", "Crime", imdb: "tt123")
        let accidental = title("movie", 2, "Wrong Tap", "Western")
        let show = title("tv", 3, "Orbit", "Science Fiction")
        let saved = title("movie", 4, "Saved Film", "Drama", imdb: "tt124")
        let history = [watched(film), watched(accidental, position: 5, complete: false)]
            + (1...20).map { watched(show, episode: $0) }
        let profile = RecommendationProfile(entries: history, saved: [saved], now: now)
        precondition(profile.plan(for: .movie).seeds.map(\.key) == [film.key, saved.key])
        precondition(profile.plan(for: .movie).genreQueries.first == "80|9648")
        precondition(profile.plan(for: .tv).seeds.map(\.key) == [show.key])
        precondition(profile.plan(for: .tv).genreQueries.first == "10765")

        let similar = title("movie", 5, "Second Train", "Crime")
        let unseen = title("movie", 6, "Fresh Drama", "Drama")
        let duplicate = title("movie", 7, "Night Train", "Crime", imdb: "tt123")
        let savedAlias = title("movie", 8, "Saved Film", "Drama", imdb: "tt124")
        let future = title("movie", 9, "Future Film", "Crime", date: "2100-01-01")
        let others = [film, saved, duplicate, savedAlias, show, future, unseen, accidental].map {
            RecommendationProfile.Candidate(media: $0, votes: 5)
        }
        let candidates: [RecommendationProfile.Candidate] = [.init(media: similar, votes: 1000, seed: film.key)] + others
        let ranked = profile.rank(for: .movie, candidates: candidates, hidden: [])
        precondition(ranked.first?.id == similar.key)
        // Watch history explains the genre. Only an explicit positive rating names a title.
        precondition(ranked.first?.reason == "Matches your interest in crime and mystery")
        for (tier, verb) in [("S", "loved"), ("A", "loved"), ("B", "liked")] {
            let rated = RecommendationProfile(entries: [], saved: [], ratings: [(film, tier)], now: now)
            let picks = rated.rank(for: .movie, candidates: candidates, hidden: [])
            precondition(picks.first?.id == similar.key && picks.first?.reason == "Because you \(verb) Night Train")
        }
        for tier in ["C", "D"] {
            let passed = RecommendationProfile(entries: [watched(film)], saved: [film], ratings: [(film, tier)], now: now)
            precondition(passed.plan(for: .movie).seeds.isEmpty)
        }
        precondition(Set(ranked.map(\.id)) == Set([similar.key, unseen.key, accidental.key]))
        let hidden = RecommendationProfile.identities(similar)
        precondition(!profile.rank(for: .movie, candidates: candidates, hidden: hidden).contains { $0.id == similar.key })
        precondition(profile.rank(for: .movie, candidates: [.init(media: unseen, votes: 30)], hidden: []).first?.id == unseen.key)
        print("Movie and TV recommendation ranking, fallback, deduplication and hides passed.")
    }
}
