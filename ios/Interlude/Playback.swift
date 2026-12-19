import AVFoundation
import MediaPlayer
import Observation
import Foundation

enum SleepTimerOption: String, CaseIterable, Identifiable {
    case off, m15, m30, m45, m60, endOfEpisode
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: return "Off"
        case .m15: return "15 minutes"
        case .m30: return "30 minutes"
        case .m45: return "45 minutes"
        case .m60: return "60 minutes"
        case .endOfEpisode: return "End of episode"
        }
    }
    var minutes: Int? {
        switch self {
        case .m15: return 15
        case .m30: return 30
        case .m45: return 45
        case .m60: return 60
        case .off, .endOfEpisode: return nil
        }
    }
}

@MainActor
@Observable
final class Playback {
    private static let startupBudget: Int64 = 30_000
    private struct TrackChoice {
        let language: String?
        let name: String

        func index(in names: [String], languages: [String?]) -> Int? {
            return names.indices.first { index in
                names[index].localizedCaseInsensitiveCompare(name) == .orderedSame
                    && (language == nil || languages[index] == nil || TrackLanguage.matches(language, languages[index]))
            } ?? TrackLanguage.bestMatch(for: language, in: languages)
        }
    }

    private enum SubtitleOverride {
        case off, embedded(TrackChoice), external
    }

    let player = AVPlayer()
    let history = HistoryStore()
    let audio = RoomAudio()
    @ObservationIgnored lazy var room = WatchRoom(audio: audio)
    private(set) var hasVideo = false
    private(set) var title = ""
    private(set) var time = 0.0
    private(set) var bufferedTime = 0.0
    private(set) var duration = 0.0 {
        didSet {
            if oldValue != duration { cachedTimeline = nil }
            // Playback often starts before the length is known; tell Trakt once it is.
            if oldValue <= 0, duration > 0, isPlaying, !finished, let source {
                TraktSync.shared.scrobble(source, action: "start", time: time, duration: duration)
            }
        }
    }
    private(set) var isPlaying = false
    private(set) var videoFill = false
    private(set) var captions: [AVMediaSelectionOption] = []
    private(set) var selectedCaption: AVMediaSelectionOption?
    private(set) var audioTracks: [AVMediaSelectionOption] = []
    private(set) var selectedAudio: AVMediaSelectionOption?
    private(set) var importedCaptionName: String?
    private(set) var captionText = ""
    private(set) var captionOffset = 0.0
    private(set) var findingSubtitles = false
    private(set) var captionStyle = CaptionStyle.load()
    private(set) var filmVolume: Double = 1
    private(set) var chapters: [VideoChapter] = [] { didSet { cachedTimeline = nil } }
    private(set) var nextEpisode: HistoryEntry.Playback?
    private(set) var nextCountdown: Int?
    var autoNext = UserDefaults.standard.object(forKey: "auto-next") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoNext, forKey: "auto-next") }
    }
    var autoSkipIntro = UserDefaults.standard.bool(forKey: "auto-skip-intro") {
        didSet { UserDefaults.standard.set(autoSkipIntro, forKey: "auto-skip-intro") }
    }
    var communityTimings = UserDefaults.standard.object(forKey: "community-timings") as? Bool ?? true {
        didSet {
            cachedTimeline = nil
            UserDefaults.standard.set(communityTimings, forKey: "community-timings")
        }
    }
    var languagePreferences = PlaybackLanguagePreferences.load() {
        didSet {
            guard oldValue != languagePreferences else { return }
            languagePreferences.save()
            if oldValue.subtitleLanguage != languagePreferences.subtitleLanguage
                || oldValue.onlineSubtitles != languagePreferences.onlineSubtitles
                || oldValue.subtitleBehavior != languagePreferences.subtitleBehavior {
                cancelAutomaticSubtitles()
                automaticSubtitleAttempt = nil
            }
            restoreAudio()
            restoreCaptions()
        }
    }
    private(set) var error = ""
    private(set) var compatibility: CompatibilityPlayer?
    private(set) var compatibilityAudio: [CompatibilityPlayer.Track] = []
    private(set) var compatibilityCaptions: [CompatibilityPlayer.Track] = []
    private(set) var compatibilityAudioID: Int32 = -1
    private(set) var compatibilityCaptionID: Int32 = -1
    private(set) var retrying = false
    private(set) var opening = false
    private(set) var boosting = false
    private(set) var speed: Float = 1
    private var captionGroup: AVMediaSelectionGroup?
    private var audioGroup: AVMediaSelectionGroup?
    private var defaultAudio: AVMediaSelectionOption?
    private var importedCaptions: ExternalCaptions?
    private var importedCaptionLanguage: String?
    @ObservationIgnored private var trackMetadataReady = false
    @ObservationIgnored private var defaultCompatibilityAudio: Int32?
    private var manualAudio: TrackChoice?
    private var manualSubtitle: SubtitleOverride?
    @ObservationIgnored private var captionRequest = 0
    @ObservationIgnored private var pendingCaptionRequest: Int?
    @ObservationIgnored private var automaticSubtitleTask: Task<Void, Never>?
    @ObservationIgnored private var automaticSubtitleAttempt: String?
    @ObservationIgnored private var automaticSubtitleTicket = 0
    @ObservationIgnored private var automaticSubtitleResult: (language: String, captions: ExternalCaptions)?
    @ObservationIgnored private var captionObserver: Any?
    @ObservationIgnored private var compatibilityCaptionObserver: NSObjectProtocol?
    @ObservationIgnored private var captionLanding: SubtitleTiming.Landing?
    private var community: PlaybackTimeline.Community? { didSet { cachedTimeline = nil } }
    @ObservationIgnored private var cachedTimeline: PlaybackTimeline?
    private var timingPending = false
    private var automationTask: Task<Void, Never>?
    private var nextJob: Task<Void, Never>?
    private var nextDeadline: Int64?
    private var nextCancelled = false
    private var introSkipped = false
    @ObservationIgnored private var scopedURL: URL?
    private var source: HistoryEntry.Playback?
    private var seekRequest = 0
    var subtitlesEnabled: Bool { importedCaptionName != nil || selectedCaption != nil || compatibilityCaptionID >= 0 }
    var canAdjustSubtitleTiming: Bool { importedCaptionName != nil || compatibilityCaptionID >= 0 }
    var subtitleSelectionLabel: String {
        if let importedCaptionName { return importedCaptionName }
        if let selectedCaption { return selectedCaption.displayName }
        if compatibilityCaptionID >= 0 {
            return compatibilityCaptions.first { $0.id == compatibilityCaptionID }?.name ?? "On"
        }
        return findingSubtitles ? "Finding subtitles…" : "Off"
    }
    private var pendingRoomMedia: String?
    private var pendingRoomSource: RoomSource?
    private var playAfterPeerBuffer: Bool?
    private var guestBuffer = RoomBufferGate()
    private var hostBuffer = RoomBufferGate()
    private var driftCorrection = RoomDriftCorrection()
    private var remoteMedia = ""
    private var remoteSeek: Int?
    private var seekSequence = 0
    private var lastBufferReport: (media: String, waiting: Bool, clock: Int64)?
    private var media = ""
    private var lastPublish: Int64 = 0
    private var lastSave: Int64 = 0
    @ObservationIgnored private var lastSavedProgress: (time: Double, duration: Double, complete: Bool)?
    private var seeking = false
    private(set) var generation = 0
    private(set) var finished = false
    @ObservationIgnored private var endToken: NSObjectProtocol?
    @ObservationIgnored private var failedToken: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var videoURL: URL?
    private var torboxVideo: SourceVideo?
    private var initialPosition: Double?
    private var initialSeekPending = false
    private var wantsPlayback = false
    @ObservationIgnored private var startupDeadline: Int64?
    @ObservationIgnored private var stallWatch = PlaybackStallWatch()
    @ObservationIgnored private var nowPlayingClock = NowPlayingClock()
    @ObservationIgnored private var interruptedGeneration: Int?
    private var compatibilityTrackRefresh: Int64 = 0
    private(set) var sleepOption: SleepTimerOption = .off
    private(set) var sleepDeadline: Int64?
    private(set) var sleepRemainingLabel: String?
    private(set) var resumedFrom: Double?
    private(set) var enhanceDialogue = UserDefaults.standard.bool(forKey: "enhance-dialogue")
    @ObservationIgnored private var tempSubtitleTask: Task<Void, Never>?
    @ObservationIgnored private var imageGenerator: AVAssetImageGenerator?
    @ObservationIgnored private var imageGeneratorAsset: AVAsset?

    init() {
        player.appliesMediaSelectionCriteriaAutomatically = false
        player.allowsExternalPlayback = true
        setupRemoteCommands()
        room.hostedVoice.onLeft = { [weak self] in self?.audio.prepareVideo() }
        room.control = { [weak self] action, time, media in
            guard let self, self.media == media else { return }
            self.perform(action, time: time)
        }
        room.playback = { [weak self] in self?.updateFromHost($0) }
        room.caption = { [weak self] in self?.matchCaption($0) }
        room.onDisconnect = { [weak self] in
            self?.playAfterPeerBuffer = nil
            self?.guestBuffer = RoomBufferGate()
            self?.hostBuffer = RoomBufferGate()
            self?.remoteMedia = ""
            self?.lastBufferReport = nil
            self?.pauseTransport()
            self?.restoreCaptions()
        }
        room.onBuffer = { [weak self] id, waiting in
            guard let self, self.media == id else { return }
            if waiting, self.playAfterPeerBuffer == nil {
                self.playAfterPeerBuffer = self.wantsPlayback && !self.finished
                self.pauseTransport()
            } else if !waiting, let resume = self.playAfterPeerBuffer {
                self.playAfterPeerBuffer = nil
                if resume { self.playTransport() }
            }
            self.publish()
        }
        room.onConnect = { [weak self] in
            guard let self else { return }
            self.endBoost()
            self.setSpeed(1)
            if self.room.hosts {
                self.room.setLocalSourceIfMissing(self.torboxRoomSource)
                self.publish()
            }
            else { self.pauseTransport() }
        }
        audio.headphonesDisconnected = { [weak self] in
            guard let self else { return }
            self.room.leaveHostedVoice()
            if !self.room.hostedVoice.isUsingAudio { self.audio.prepareVideo() }
            self.room.unlink()
            self.pauseTransport()
            self.publish()
        }
        audio.interruptionChanged = { [weak self] began, mayResume in
            self?.audioInterruption(began: began, mayResume: mayResume)
        }
    }

    deinit {
        if let endToken { NotificationCenter.default.removeObserver(endToken) }
        if let failedToken { NotificationCenter.default.removeObserver(failedToken) }
        if let captionObserver { player.removeTimeObserver(captionObserver) }
        if let compatibilityCaptionObserver { NotificationCenter.default.removeObserver(compatibilityCaptionObserver) }
        scopedURL?.stopAccessingSecurityScopedResource()
    }

    var selection: HistoryEntry.Playback? { source }
    private var torboxRoomSource: RoomSource? {
        torboxVideo.map { video in
            RoomSource(id: UUID().uuidString.lowercased(), hash: video.hash, filename: video.title, release: video.collection, url: nil)
        }
    }
    var usesFileSource: Bool { videoURL?.isFileURL == true }
    var sourceDescription: String? {
        if let torboxVideo { return torboxVideo.title }
        if let videoURL { return videoURL.isFileURL ? "From Files" : "HTTPS video" }
        return nil
    }

    func open(_ url: URL, title: String, source: HistoryEntry.Playback? = nil, joinMedia: String? = nil, joinSource: RoomSource? = nil,
              startPaused: Bool = false, replacing: Bool = false, torboxVideo: SourceVideo? = nil) {
        let keptTime = time
        let keptPlaying = wantsPlayback
        let sameSubtitleSource = replacing && (torboxVideo.map { $0.id == self.torboxVideo?.id }
            ?? (self.torboxVideo == nil && url == videoURL))
        let keptAutomaticSubtitles = sameSubtitleSource ? automaticSubtitleResult : nil
        save()
        if !(replacing && source?.id == self.source?.id) { traktStop() }
        endBoost()
        tempSubtitleTask?.cancel(); tempSubtitleTask = nil
        resetTrackRequests()
        automaticSubtitleResult = keptAutomaticSubtitles
        stopCaptionClock()
        captionLanding = nil
        captionText = ""
        imageGenerator = nil; imageGeneratorAsset = nil
        automationTask?.cancel()
        nextJob?.cancel(); nextJob = nil
        player.pause()
        removeItemObservers()
        player.replaceCurrentItem(with: nil)
        compatibility?.stop()
        compatibility = nil
        compatibilityAudio = []
        compatibilityCaptions = []
        compatibilityAudioID = -1
        compatibilityCaptionID = -1
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = url.isFileURL && url.startAccessingSecurityScopedResource() ? url : nil
        videoURL = url
        self.torboxVideo = torboxVideo
        if !replacing {
            room.unlink()
            room.setLocalSource(torboxRoomSource)
        }
        retrying = false
        self.source = source
        pendingRoomMedia = joinMedia
        pendingRoomSource = joinSource
        guestBuffer = RoomBufferGate()
        hostBuffer = RoomBufferGate()
        if !replacing {
            playAfterPeerBuffer = nil
            remoteMedia = ""
            seekSequence = 0
        }
        self.title = title
        if !replacing { media = UUID().uuidString.lowercased() }
        error = ""
        opening = true
        duration = 0
        bufferedTime = 0
        time = replacing ? keptTime : 0
        finished = false
        seeking = false
        initialSeekPending = false
        stallWatch = PlaybackStallWatch()
        interruptedGeneration = nil
        lastSave = 0
        if !replacing { lastSavedProgress = nil }
        captionGroup = nil
        audioGroup = nil
        defaultAudio = nil
        captions = []
        audioTracks = []
        selectedAudio = nil
        selectedCaption = nil
        if !replacing {
            manualAudio = nil
            manualSubtitle = nil
            clearImportedCaptions()
            captionOffset = 0
        } else if manualSubtitle == nil && !sameSubtitleSource {
            clearImportedCaptions()
            captionOffset = 0
        }
        community = nil
        chapters = []
        if !replacing {
            nextEpisode = nil; nextCancelled = false; introSkipped = false
            if sleepOption == .endOfEpisode {
                sleepOption = .off
                sleepDeadline = nil
                sleepRemainingLabel = nil
            }
        }
        nextCountdown = nil
        nextDeadline = nil
        if !room.hostedVoice.isUsingAudio { audio.prepareVideo() }
        generation += 1
        let ticket = generation
        let resume = source.flatMap { selected in
            history.entries.first { $0.id == selected.id && !$0.complete && $0.time > 1 }?.time
        }
        let position = replacing ? keptTime : (joinMedia == nil ? resume ?? 0 : 0)
        if !replacing { resumedFrom = (joinMedia == nil && position >= 5) ? position : nil }
        time = position
        initialPosition = position > 0 ? position : nil
        let followsRoom = room.connected && !room.hosts && (!room.linked.isEmpty || joinMedia != nil)
        wantsPlayback = !audio.interrupted && !startPaused && (!replacing || keptPlaying)
            && playAfterPeerBuffer == nil && !followsRoom
        if PlaybackFailure.prefersCompatibility(torboxVideo?.title ?? url.lastPathComponent) {
            useCompatibility(url, position: position)
            loadAutomation(nil, source: source, ticket: ticket)
            publish()
            return
        }
        let item = AVPlayerItem(url: url)
        startupDeadline = RoomInvite.uptime() + Self.startupBudget
        player.replaceCurrentItem(with: item)
        hasVideo = true
        endToken = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, ticket == self.generation, self.player.currentItem === item else { return }
                self.didFinish()
            }
        }
        failedToken = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] note in
            let cause = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor in
                guard let self, ticket == self.generation, self.player.currentItem === item else { return }
                self.nativeFailed(item, cause: cause)
            }
        }
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, ticket == self.generation, self.player.currentItem === item else { return }
                if item.status == .failed { self.nativeFailed(item, cause: item.error) }
                if item.status == .readyToPlay {
                    if let position = self.initialPosition { self.seek(position) }
                    else if !self.initialSeekPending {
                        self.startupDeadline = nil
                        self.linkReadyVideo()
                        self.refreshCaption()
                    }
                }
            }
        }
        startTransportIfReady()
        publish()
        Task {
            async let subtitles = try? item.asset.loadMediaSelectionGroup(for: .legible)
            async let audio = try? item.asset.loadMediaSelectionGroup(for: .audible)
            let (legible, audible) = await (subtitles, audio)
            guard ticket == generation, player.currentItem === item else { return }
            captionGroup = legible
            captions = legible?.options ?? []
            selectedCaption = legible.flatMap { item.currentMediaSelection.selectedMediaOption(in: $0) }
            audioGroup = audible
            audioTracks = audible?.options ?? []
            selectedAudio = audible.flatMap { item.currentMediaSelection.selectedMediaOption(in: $0) }
            defaultAudio = selectedAudio ?? audible?.defaultOption ?? audioTracks.first
            trackMetadataReady = true
            restoreAudio()
            restoreCaptions()
        }
        loadAutomation(item, source: source, ticket: ticket)
    }

    private func removeItemObservers() {
        startupDeadline = nil
        statusObservation = nil
        if let endToken { NotificationCenter.default.removeObserver(endToken); self.endToken = nil }
        if let failedToken { NotificationCenter.default.removeObserver(failedToken); self.failedToken = nil }
    }

    private func nativeFailed(_ item: AVPlayerItem, cause: Error?) {
        guard let url = videoURL else { return }
        startupDeadline = nil
        let status = item.errorLog()?.events.reversed().map(\.errorStatusCode).first { (400...599).contains($0) }
        let failure = PlaybackFailure(error: cause, status: status, local: url.isFileURL)
        if failure.canTryAnotherDecoder {
            removeItemObservers()
            player.pause()
            player.replaceCurrentItem(with: nil)
            let position = initialPosition ?? time
            initialPosition = nil
            initialSeekPending = false
            seeking = false
            captionGroup = nil
            audioGroup = nil
            stopCaptionClock()
            captionText = ""
            captions = []
            audioTracks = []
            selectedCaption = nil
            selectedAudio = nil
            useCompatibility(url, position: position)
            loadAutomation(nil, source: source, ticket: generation)
        } else {
            error = failure.message(local: url.isFileURL, compatibility: false)
            publish()
        }
    }

    private func useCompatibility(_ url: URL, position: Double) {
        trackMetadataReady = false
        defaultCompatibilityAudio = nil
        let fallback = CompatibilityPlayer(url: url, position: position, play: wantsPlayback, rate: speed, volume: filmVolume)
        compatibility = fallback
        initialPosition = nil
        startupDeadline = RoomInvite.uptime() + Self.startupBudget
        compatibilityTrackRefresh = 0
        hasVideo = true
        fallback.start()
    }

    func retry() async {
        guard hasVideo, !retrying, let previous = videoURL else { return }
        retrying = true
        let ticket = generation
        defer { if ticket == generation { retrying = false } }
        do {
            let url: URL
            if let torboxVideo { url = try await TorBox.url(for: torboxVideo) }
            else { url = previous }
            guard !Task.isCancelled, ticket == generation else { return }
            let shouldPlay = wantsPlayback
            open(url, title: title, source: source, joinMedia: pendingRoomMedia, joinSource: pendingRoomSource,
                 startPaused: !shouldPlay, replacing: true, torboxVideo: torboxVideo)
        } catch {
            guard !Task.isCancelled, ticket == generation else { return }
            self.error = "TorBox couldn’t open this file again. Check that it’s ready or choose another source."
        }
    }

    private func linkReadyVideo() {
        guard let pending = pendingRoomMedia else { return }
        let source = pendingRoomSource
        pendingRoomMedia = nil
        pendingRoomSource = nil
        guard room.snapshot?.media == pending else { return }
        room.link(loadedSource: source)
    }

    private func didFinish() {
        guard !finished else { return }
        finished = true
        if let source, duration > 0 { TraktSync.shared.scrobble(source, action: "stop", time: duration, duration: duration) }
        captionText = ""
        wantsPlayback = false
        if sleepOption == .endOfEpisode {
            sleepOption = .off
            sleepDeadline = nil
            sleepRemainingLabel = nil
            nextCancelled = true
        }
        let length = compatibility?.duration ?? player.currentItem?.duration.seconds ?? 0
        if length.isFinite && length > 0 { duration = length }
        if duration > 0 { time = duration }
        save()
        publish()
    }

    private var transportPlaying: Bool {
        if let compatibility { return compatibility.playing }
        return player.timeControlStatus == .playing
    }

    private var transportPrepared: Bool {
        if let compatibility { return compatibility.ready && !compatibility.seekPending }
        return player.currentItem?.status == .readyToPlay && initialPosition == nil && !initialSeekPending
    }

    private var transportWaiting: Bool {
        compatibility?.waiting ?? (player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
    }

    private func playTransport() {
        guard !audio.interrupted, audio.resumeVideoOnRequest(usingHostedAudio: room.hostedVoice.isUsingAudio) else { return }
        wantsPlayback = true
        startTransportIfReady()
    }

    private func startTransportIfReady() {
        guard wantsPlayback, !audio.interrupted else { return }
        if let compatibility { compatibility.play() }
        else if initialPosition == nil && !initialSeekPending { player.play() }
    }

    private func pauseTransport() {
        wantsPlayback = false
        interruptedGeneration = nil
        pauseEngine()
    }

    private func pauseEngine() {
        if let compatibility { compatibility.pause() }
        else { player.pause() }
    }

    private func audioInterruption(began: Bool, mayResume: Bool) {
        if began { room.leaveHostedVoice() }
        guard hasVideo else { return }
        if began {
            let resume = wantsPlayback && !room.connected && pendingRoomMedia == nil && error.isEmpty && !finished
            playAfterPeerBuffer = nil
            pauseTransport()
            interruptedGeneration = resume ? generation : nil
            endBoost()
            resetStallWatch()
            save()
            publish()
        } else {
            let resume = interruptedGeneration == generation && mayResume && !room.connected
                && pendingRoomMedia == nil && error.isEmpty && !finished
            interruptedGeneration = nil
            if resume { playTransport() }
        }
        updateNowPlayingInfo(at: RoomInvite.uptime())
    }

    func resetStallWatch() {
        stallWatch = PlaybackStallWatch()
    }

    func tick() {
        if room.connected { room.heartbeat() }
        guard hasVideo else { return }
        let now = RoomInvite.uptime()
        let startupExpired = startupDeadline.map { now >= $0 } == true
        if startupExpired, compatibility == nil, error.isEmpty,
           player.currentItem?.status == .unknown || initialSeekPending {
            removeItemObservers()
            player.pause()
            player.replaceCurrentItem(with: nil)
            automationTask?.cancel()
            opening = false
            initialSeekPending = false
            seeking = false
            seekRequest &+= 1
            error = PlaybackFailure.startupTimeoutMessage(local: videoURL?.isFileURL == true)
            publish()
        }
        if let compatibility {
            let wasReady = compatibility.ready
            compatibility.update()
            if !wasReady && compatibility.ready {
                startupDeadline = nil
                let vlcChapters = compatibility.chapters
                if !vlcChapters.isEmpty && chapters.isEmpty { chapters = vlcChapters }
            }
            if compatibility.failed || (startupExpired && !compatibility.ready) {
                if error.isEmpty {
                    let local = videoURL?.isFileURL == true
                    error = compatibility.failed
                        ? PlaybackFailure(error: nil, status: nil, local: local).message(local: local, compatibility: true)
                        : PlaybackFailure.startupTimeoutMessage(local: local)
                    startupDeadline = nil
                    opening = false
                    compatibility.stop()
                }
            } else if compatibility.ended {
                didFinish()
            }
            if compatibility.ready && error.isEmpty && now - compatibilityTrackRefresh >= 1_000 {
                compatibilityTrackRefresh = now
                let tracks = compatibility.trackLists
                let audioChanged = compatibilityAudio != tracks.audio || defaultCompatibilityAudio == nil && compatibility.audioTrack >= 0
                let captionsChanged = compatibilityCaptions != tracks.captions
                if audioChanged { compatibilityAudio = tracks.audio }
                if captionsChanged { compatibilityCaptions = tracks.captions }
                if compatibilityAudioID != compatibility.audioTrack { compatibilityAudioID = compatibility.audioTrack }
                if compatibilityCaptionID != compatibility.captionTrack { compatibilityCaptionID = compatibility.captionTrack }
                if defaultCompatibilityAudio == nil && compatibilityAudioID >= 0 { defaultCompatibilityAudio = compatibilityAudioID }
                if !trackMetadataReady || audioChanged || captionsChanged {
                    trackMetadataReady = true
                    if audioChanged { restoreAudio() }
                    restoreCaptions()
                }
            }
        }
        if pendingRoomMedia != nil, error.isEmpty, transportPrepared { linkReadyVideo() }
        let current = compatibility?.time ?? player.currentTime().seconds
        let length = compatibility?.duration ?? player.currentItem?.duration.seconds ?? 0
        if !finished, error.isEmpty, current.isFinite, !seeking, initialPosition == nil,
           compatibility?.ready != false, compatibility?.seekPending != true, max(0, current) != time { time = max(0, current) }
        let total = length.isFinite ? max(0, length) : 0
        if !finished && error.isEmpty && total != duration { duration = total }
        let preparing = !transportPrepared
        let expectsProgress = wantsPlayback && !finished && !audio.interrupted
        let waiting = expectsProgress && (transportWaiting || !transportPlaying)
        if stallWatch.stalled(at: now, position: time, expectingProgress: expectsProgress && !preparing
                              && !seeking && !retrying && error.isEmpty) {
            save()
            pauseEngine()
            error = "Playback stalled. Retry to continue from here or choose another source."
            publish()
        }
        let loading = error.isEmpty && (preparing || waiting)
        if opening != loading { opening = loading }
        if compatibility == nil, let ranges = player.currentItem?.loadedTimeRanges {
            var furthest = time
            for value in ranges {
                let range = value.timeRangeValue
                let start = range.start.seconds, end = (range.start + range.duration).seconds
                if start.isFinite && end.isFinite && start <= time + 1 && end > furthest { furthest = end }
            }
            if abs(bufferedTime - furthest) > 0.4 { bufferedTime = furthest }
        } else if compatibility != nil {
            if bufferedTime != time { bufferedTime = time }
        }
        // Use the decoder's current time even while paused. The housekeeping tick also
        // handles a compatibility seek that lands on a different keyframe than requested.
        if compatibility != nil && importedCaptions != nil { refreshCaption() }
        let playing = error.isEmpty && (playAfterPeerBuffer ?? wantsPlayback)
        if playing != isPlaying {
            isPlaying = playing
            // isPlaying follows what the viewer asked for, so buffering never reads as a pause.
            if let source, duration > 0, !finished {
                TraktSync.shared.scrobble(source, action: playing ? "start" : "pause", time: time, duration: duration)
            }
        }
        updateNowPlayingInfo(at: now)
        if room.connected, !room.hosts, !room.linked.isEmpty {
            let recovering = room.snapshot?.hold == "guest" && (room.snapshot?.intent ?? wantsPlayback)
            let needsPlayback = room.snapshot?.playing == true || recovering
            let stalled = !finished && needsPlayback && (audio.interrupted || !error.isEmpty || !transportPrepared
                || transportWaiting || (compatibility == nil && !seeking && player.currentItem?.isPlaybackBufferEmpty == true))
            let waiting = guestBuffer.update(stalled, at: now)
            if lastBufferReport?.media != room.linked || lastBufferReport?.waiting != waiting || now - (lastBufferReport?.clock ?? 0) >= 1800 {
                lastBufferReport = (room.linked, waiting, now)
                room.reportBuffer(waiting)
            }
        } else {
            if lastBufferReport != nil { guestBuffer = RoomBufferGate() }
            lastBufferReport = nil
        }
        if room.connected, now - lastPublish >= (isPlaying || playAfterPeerBuffer != nil ? 1500 : 10000) { publish() }
        if error.isEmpty && transportPlaying && now - lastSave >= 5000 { save() }
        if let deadline = sleepDeadline {
            if now >= deadline {
                sleepDeadline = nil
                sleepOption = .off
                sleepRemainingLabel = nil
                pauseTransport()
                publish()
            } else {
                updateSleepLabel(now: now)
            }
        }
        runAutomation(now: now)
    }

    func action(_ action: String, time: Double = 0) {
        endBoost()
        if action == "pause" { interruptedGeneration = nil }
        if action == "play" {
            guard hasVideo, error.isEmpty, audio.resumeVideoOnRequest(usingHostedAudio: room.hostedVoice.isUsingAudio) else { return }
            interruptedGeneration = nil
        }
        if room.connected && !room.hosts {
            if !room.linked.isEmpty { room.request(action, time: time); return }
            if pendingRoomMedia != nil { return }
        }
        perform(action, time: time)
    }

    func setSpeed(_ value: Float) {
        guard !boosting, !room.connected || value == 1 else { return }
        speed = value
        compatibility?.setRate(value)
        player.defaultRate = value
        if player.rate > 0 { player.rate = value }
    }

    func startBoost() {
        guard !boosting, wantsPlayback, !audio.interrupted, !room.connected, !finished, error.isEmpty,
              initialPosition == nil, !initialSeekPending, compatibility?.seekPending != true,
              compatibility?.ready ?? (player.currentItem?.status == .readyToPlay) else { return }
        boosting = true
        if let compatibility { compatibility.setRate(2) }
        else { player.defaultRate = 2; player.play() }
    }

    func endBoost() {
        guard boosting else { return }
        boosting = false
        if let compatibility { compatibility.setRate(speed) }
        else {
            player.defaultRate = speed
            if player.rate > 0 && wantsPlayback && !audio.interrupted { player.rate = speed }
        }
    }

    func selectCaption(_ track: AVMediaSelectionOption?, announce: Bool = true) {
        if announce {
            markManualSubtitle(track.map { .embedded(TrackChoice(language: trackLanguage($0), name: $0.displayName)) } ?? .off)
        }
        clearImportedCaptions()
        if let captionGroup, selectedCaption != track { player.currentItem?.select(track, in: captionGroup) }
        selectedCaption = track
        if announce { announceSubtitles() }
    }

    func selectAudio(_ track: AVMediaSelectionOption) {
        guard let audioGroup else { return }
        manualAudio = TrackChoice(language: trackLanguage(track), name: track.displayName)
        player.currentItem?.select(track, in: audioGroup)
        selectedAudio = track
        restoreCaptions()
    }

    func selectCompatibilityAudio(_ id: Int32) {
        guard let track = compatibilityAudio.first(where: { $0.id == id }) else { return }
        manualAudio = TrackChoice(language: track.language, name: track.name)
        compatibility?.selectAudio(id)
        compatibilityAudioID = id
        restoreCaptions()
    }

    func selectCompatibilityCaption(_ id: Int32, announce: Bool = true) {
        if announce {
            let track = compatibilityCaptions.first { $0.id == id }
            markManualSubtitle(track.map { .embedded(TrackChoice(language: $0.language, name: $0.name)) } ?? .off)
        }
        clearImportedCaptions()
        if compatibilityCaptionID != id { compatibility?.selectCaption(id) }
        compatibilityCaptionID = id
        if id >= 0 { compatibility?.setSubtitleDelay(captionOffset) }
        if announce { announceSubtitles() }
    }

    func turnSubtitlesOff() {
        if compatibility != nil { selectCompatibilityCaption(-1) }
        else { selectCaption(nil) }
    }

    var usingSubtitleDefaults: Bool { manualSubtitle == nil }
    var usingAudioDefaults: Bool { manualAudio == nil }

    func useSubtitleDefaults() {
        pendingCaptionRequest = nil
        captionRequest += 1
        manualSubtitle = nil
        if importedCaptions != nil { clearImportedCaptions() }
        tempSubtitleTask?.cancel(); tempSubtitleTask = nil
        automaticSubtitleAttempt = nil
        restoreCaptions()
    }

    func useAudioDefaults() {
        manualAudio = nil
        restoreAudio()
        restoreCaptions()
    }

    func setVolume(_ value: Double) {
        filmVolume = max(0, min(compatibility != nil ? 2 : 1, value))
        player.volume = Float(min(1, filmVolume))
        compatibility?.setVolume(filmVolume)
    }

    func toggleVideoFill(_ fill: Bool? = nil) {
        videoFill = fill ?? !videoFill
        compatibility?.setFillScreen(videoFill)
    }

    func closeVideo() {
        save()
        traktStop()
        generation += 1
        resetTrackRequests()
        manualAudio = nil
        manualSubtitle = nil
        retrying = false
        wantsPlayback = false
        initialPosition = nil
        initialSeekPending = false
        seeking = false
        resetStallWatch()
        nowPlayingClock = NowPlayingClock()
        interruptedGeneration = nil
        lastSavedProgress = nil
        pendingRoomMedia = nil
        pendingRoomSource = nil
        playAfterPeerBuffer = nil
        videoURL = nil
        torboxVideo = nil
        endBoost()
        tempSubtitleTask?.cancel(); tempSubtitleTask = nil
        imageGenerator = nil; imageGeneratorAsset = nil
        automationTask?.cancel()
        nextJob?.cancel(); nextJob = nil
        player.pause()
        removeItemObservers()
        player.replaceCurrentItem(with: nil)
        compatibility?.stop()
        compatibility = nil
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
        clearImportedCaptions()
        room.unlink()
        room.setLocalSource(nil)
        media = ""
        hasVideo = false
        opening = false
        isPlaying = false
        finished = false
        title = ""
        time = 0
        bufferedTime = 0
        duration = 0
        error = ""
        source = nil
        nextEpisode = nil
        nextCountdown = nil
        sleepOption = .off
        sleepDeadline = nil
        sleepRemainingLabel = nil
        resumedFrom = nil
        publish()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func setupRemoteCommands() {
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.isEnabled = true
        commands.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.action("play") }
            return .success
        }
        commands.pauseCommand.isEnabled = true
        commands.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.action("pause") }
            return .success
        }
        commands.togglePlayPauseCommand.isEnabled = true
        commands.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.action(self.isPlaying ? "pause" : "play")
            }
            return .success
        }
        commands.skipForwardCommand.isEnabled = true
        commands.skipForwardCommand.preferredIntervals = [10]
        commands.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self, self.duration > 0 else { return }
                self.action("seek", time: min(self.duration, self.time + 10))
            }
            return .success
        }
        commands.skipBackwardCommand.isEnabled = true
        commands.skipBackwardCommand.preferredIntervals = [10]
        commands.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self, self.duration > 0 else { return }
                self.action("seek", time: max(0, self.time - 10))
            }
            return .success
        }
        commands.changePlaybackPositionCommand.isEnabled = true
        commands.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let target = positionEvent.positionTime
            Task { @MainActor in self?.action("seek", time: target) }
            return .success
        }
    }

    private func updateNowPlayingInfo(at now: Int64) {
        guard hasVideo, !title.isEmpty else { return }
        let rate: Double
        if !audio.interrupted && error.isEmpty && !finished && !seeking && transportPlaying && !transportWaiting {
            rate = Double(compatibility == nil ? player.rate : (boosting ? 2 : speed))
        } else {
            rate = 0
        }
        guard nowPlayingClock.shouldPublish(generation: generation, at: now, position: time,
                                            duration: duration, rate: rate) else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: selection?.media.title ?? title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: time,
            MPNowPlayingInfoPropertyPlaybackRate: rate,
        ]
        if let label = selection?.label { info[MPMediaItemPropertyArtist] = label }
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func setSleepTimer(_ option: SleepTimerOption) {
        sleepOption = option
        let now = RoomInvite.uptime()
        sleepDeadline = option.minutes.map { now + Int64($0) * 60_000 }
        updateSleepLabel(now: now)
    }

    private func updateSleepLabel(now: Int64) {
        let next: String?
        if sleepOption == .endOfEpisode {
            next = "End"
        } else if let deadline = sleepDeadline {
            let mins = max(1, Int((deadline - now + 59_999) / 60_000))
            next = "\(mins)m"
        } else {
            next = nil
        }
        if sleepRemainingLabel != next { sleepRemainingLabel = next }
    }

    func dismissResumePrompt() {
        resumedFrom = nil
    }

    func startOver() {
        resumedFrom = nil
        action("seek", time: 0)
    }

    func setEnhanceDialogue(_ enabled: Bool) {
        enhanceDialogue = enabled
        UserDefaults.standard.set(enabled, forKey: "enhance-dialogue")
        let session = AVAudioSession.sharedInstance()
        if !room.hostedVoice.isUsingAudio && !room.connected && !audio.interrupted {
            try? session.setCategory(.playback, mode: enabled ? .spokenAudio : .moviePlayback)
            try? session.setActive(true)
        }
        if compatibility != nil {
            let targetVol = enabled ? max(filmVolume, 1.25) : min(filmVolume, 1.0)
            setVolume(targetVol)
        }
    }

    func whatDidTheySay() -> String {
        guard hasVideo else { return "−10s" }
        let target = max(0, time - 10)
        action("seek", time: target)
        guard !subtitlesEnabled else { return "−10s" }

        let preferred = languagePreferences.preferredSubtitleLanguage
        guard let pick = embeddedSubtitle(language: preferred, forced: false)
            ?? embeddedSubtitle(language: preferred, forced: true) ?? subtitleChoices.indices.first else { return "−10s" }
        cancelAutomaticSubtitles()
        applyEmbeddedSubtitle(pick)
        tempSubtitleTask?.cancel()
        tempSubtitleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(14))
            guard let self, !Task.isCancelled else { return }
            self.tempSubtitleTask = nil
            self.applyEmbeddedSubtitle(nil)
            self.restoreCaptions()
        }
        return "−10s · Subtitles on (14s)"
    }

    func recentCaptionContext() -> String {
        guard let importedCaptions else { return captionText }
        var lines: [String] = []
        let now = time - captionOffset
        var probe = max(0, now - 25)
        while probe <= now + 10 {
            let text = importedCaptions.text(at: probe)
            if !text.isEmpty && lines.last != text { lines.append(text) }
            probe += 2.5
        }
        return lines.joined(separator: " ")
    }

    func scrubThumbnail(at seconds: Double) async -> CGImage? {
        guard compatibility == nil, let asset = player.currentItem?.asset, seconds.isFinite else { return nil }
        let generator: AVAssetImageGenerator
        if imageGeneratorAsset === asset, let existing = imageGenerator {
            generator = existing
        } else {
            let fresh = AVAssetImageGenerator(asset: asset)
            fresh.appliesPreferredTrackTransform = true
            fresh.maximumSize = CGSize(width: 320, height: 180)
            fresh.requestedTimeToleranceBefore = CMTime(seconds: 0.6, preferredTimescale: 600)
            fresh.requestedTimeToleranceAfter = CMTime(seconds: 0.6, preferredTimescale: 600)
            imageGenerator = fresh
            imageGeneratorAsset = asset
            generator = fresh
        }
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        return try? await generator.image(at: target).image
    }

    func currentFrameImage() async -> CGImage? {
        guard compatibility == nil, let asset = player.currentItem?.asset else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 360)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.4, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.4, preferredTimescale: 600)
        let target = CMTime(seconds: max(0, time), preferredTimescale: 600)
        return try? await generator.image(at: target).image
    }

    func importCaptions(_ url: URL, for ticket: Int) async throws {
        guard ticket == generation, hasVideo else { return }
        let request = beginCaptionRequest()
        defer { endCaptionRequest(request) }
        let track = try await Task.detached(priority: .userInitiated) { try ExternalCaptions.importFile(url) }.value
        guard pendingCaptionRequest == request, hasVideo, !Task.isCancelled else { return }
        manualSubtitle = .external
        applyExternalCaptions(track, language: nil)
    }

    func loadOnlineCaptions(_ online: OnlineSubtitle, for ticket: Int) async throws -> Bool {
        guard ticket == generation, hasVideo else { return false }
        let request = beginCaptionRequest()
        defer { endCaptionRequest(request) }
        let text = try await OnlineSubtitles.download(online.url)
        guard pendingCaptionRequest == request, !Task.isCancelled else { return false }
        let track = try await Task.detached(priority: .userInitiated) { try ExternalCaptions(name: online.label, text: text) }.value
        guard pendingCaptionRequest == request, !Task.isCancelled else { return false }
        manualSubtitle = .external
        applyExternalCaptions(track, language: TrackLanguage.normalize(online.lang))
        return true
    }

    private func applyExternalCaptions(_ track: ExternalCaptions, language: String?) {
        if let captionGroup { player.currentItem?.select(nil, in: captionGroup) }
        compatibility?.selectCaption(-1)
        compatibilityCaptionID = -1
        selectedCaption = nil
        importedCaptions = track
        importedCaptionLanguage = language
        importedCaptionName = track.name
        captionOffset = 0
        announceSubtitles()
        refreshCaption()
        observeImportedCaptions()
    }

    private func observeImportedCaptions() {
        let ticket = generation
        let changed: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.generation == ticket else { return }
            self.refreshCaption()
        }
        if let compatibility {
            if compatibilityCaptionObserver == nil { compatibilityCaptionObserver = compatibility.observeSubtitleTime(changed) }
        } else if captionObserver == nil {
            captionObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20), queue: .main) { _ in
                Task { @MainActor in changed() }
            }
        }
    }

    func setCaptionOffset(_ value: Double) {
        guard canAdjustSubtitleTiming, value.isFinite else { return }
        captionOffset = min(SubtitleTiming.range.upperBound, max(SubtitleTiming.range.lowerBound, value))
        if importedCaptions == nil { compatibility?.setSubtitleDelay(captionOffset) }
        refreshCaption()
    }

    func setCaptionStyle(_ style: CaptionStyle) {
        captionStyle = style
        style.save()
    }

    private func clearImportedCaptions() {
        guard importedCaptions != nil || captionObserver != nil || compatibilityCaptionObserver != nil else { return }
        importedCaptions = nil
        importedCaptionLanguage = nil
        importedCaptionName = nil
        captionText = ""
        stopCaptionClock()
    }

    private func stopCaptionClock() {
        if let captionObserver { player.removeTimeObserver(captionObserver); self.captionObserver = nil }
        if let compatibilityCaptionObserver {
            NotificationCenter.default.removeObserver(compatibilityCaptionObserver)
            self.compatibilityCaptionObserver = nil
        }
    }

    private func refreshCaption() {
        guard let importedCaptions, transportPrepared, !seeking, !finished, error.isEmpty else {
            if !captionText.isEmpty { captionText = "" }
            return
        }
        let position = compatibility?.time ?? player.currentTime().seconds
        guard position.isFinite, position >= 0 else {
            if !captionText.isEmpty { captionText = "" }
            return
        }
        if captionLanding?.waiting(at: position, now: RoomInvite.uptime()) == true { return }
        captionLanding = nil
        let value = importedCaptions.text(at: position, delay: captionOffset)
        if captionText != value { captionText = value }
    }

    private func trackLanguage(_ track: AVMediaSelectionOption) -> String? {
        TrackLanguage.identify(track.extendedLanguageTag ?? track.locale?.identifier, name: track.displayName)
    }

    private func announceSubtitles() {
        let language = selectedCaption.flatMap(trackLanguage)
            ?? compatibilityCaptions.first { $0.id == compatibilityCaptionID }?.language
            ?? importedCaptionLanguage
        room.announceCaption(language ?? (subtitlesEnabled ? "und" : "off"))
    }

    private func restoreAudio() {
        guard trackMetadataReady else { return }
        let preferred = languagePreferences.audioLanguage
        if let compatibility {
            let tracks = compatibilityAudio
            let index = manualAudio?.index(in: tracks.map(\.name), languages: tracks.map(\.language))
                ?? TrackLanguage.bestMatch(for: preferred, in: tracks.map(\.language))
            let target = index.map { tracks[$0].id } ?? defaultCompatibilityAudio
            if let target, compatibilityAudioID != target {
                compatibility.selectAudio(target)
                compatibilityAudioID = target
            }
        } else if let audioGroup {
            let tracks = audioTracks
            let normal = tracks.filter { !$0.hasMediaCharacteristic(.describesVideoForAccessibility) }
            let manual = manualAudio?.index(in: tracks.map(\.displayName), languages: tracks.map(trackLanguage))
                .map { tracks[$0] }
            let preferredTrack = TrackLanguage.bestMatch(for: preferred, in: normal.map(trackLanguage)).map { normal[$0] }
            let target = manual ?? preferredTrack ?? defaultAudio
            if let target, target != selectedAudio {
                player.currentItem?.select(target, in: audioGroup)
                selectedAudio = target
            }
        }
    }

    func restoreCaptions() {
        guard trackMetadataReady, hasVideo, pendingCaptionRequest == nil, tempSubtitleTask == nil else { return }
        if let manualSubtitle {
            switch manualSubtitle {
            case .off:
                applyEmbeddedSubtitle(nil)
            case .embedded(let selection):
                let tracks = subtitleChoices
                applyEmbeddedSubtitle(selection.index(in: tracks.map(\.name), languages: tracks.map(\.language)))
            case .external:
                if let captionGroup { player.currentItem?.select(nil, in: captionGroup) }
                compatibility?.selectCaption(-1)
                compatibilityCaptionID = -1
                selectedCaption = nil
                observeImportedCaptions()
                refreshCaption()
            }
            announceSubtitles()
            return
        }
        if room.connected && room.followCaptions, let language = room.language, applyRoomSubtitle(language) { return }

        let chosenAudio = selectedAudio.flatMap(trackLanguage) ?? compatibilityAudio.first { $0.id == compatibilityAudioID }?.language
        let plan = languagePreferences.subtitlePlan(audio: chosenAudio)
        let preferred = languagePreferences.preferredSubtitleLanguage
        let forced = plan == .off ? nil : embeddedSubtitle(language: preferred, forced: true)
        let full = plan == .full ? embeddedSubtitle(language: preferred, forced: false) : nil
        if plan == .full, full == nil, languagePreferences.onlineSubtitles {
            if importedCaptions != nil, importedCaptionLanguage == preferred {
                observeImportedCaptions()
                refreshCaption()
                return
            }
            if let result = automaticSubtitleResult, result.language == preferred {
                applyExternalCaptions(result.captions, language: preferred)
                return
            }
            applyEmbeddedSubtitle(forced)
            requestAutomaticSubtitles(preferred)
        } else {
            cancelAutomaticSubtitles()
            applyEmbeddedSubtitle(full ?? forced)
        }
        announceSubtitles()
    }

    private var subtitleChoices: [TrackChoice] {
        if compatibility != nil {
            return compatibilityCaptions.map { TrackChoice(language: $0.language, name: $0.name) }
        }
        return captions.map { TrackChoice(language: trackLanguage($0), name: $0.displayName) }
    }

    private func embeddedSubtitle(language: String, forced: Bool) -> Int? {
        let tags = subtitleChoices.enumerated().map { index, track in
            let onlyForced = compatibility == nil
                ? captions[index].hasMediaCharacteristic(.containsOnlyForcedSubtitles)
                : TrackLanguage.looksForced(track.name)
            return onlyForced == forced ? track.language : nil
        }
        return TrackLanguage.bestMatch(for: language, in: tags)
    }

    private func applyEmbeddedSubtitle(_ index: Int?) {
        if compatibility != nil {
            selectCompatibilityCaption(index.map { compatibilityCaptions[$0].id } ?? -1, announce: false)
        } else {
            selectCaption(index.map { captions[$0] }, announce: false)
        }
    }

    func matchCaption(_ language: String) {
        guard trackMetadataReady, manualSubtitle == nil, pendingCaptionRequest == nil, tempSubtitleTask == nil else { return }
        if !applyRoomSubtitle(language) { restoreCaptions() }
    }

    private func applyRoomSubtitle(_ language: String) -> Bool {
        if language == "off" {
            cancelAutomaticSubtitles()
            applyEmbeddedSubtitle(nil)
        } else {
            guard let choice = embeddedSubtitle(language: language, forced: false) ?? embeddedSubtitle(language: language, forced: true) else {
                return false
            }
            cancelAutomaticSubtitles()
            applyEmbeddedSubtitle(choice)
        }
        return true
    }

    private func markManualSubtitle(_ choice: SubtitleOverride) {
        captionRequest += 1
        pendingCaptionRequest = nil
        cancelAutomaticSubtitles()
        tempSubtitleTask?.cancel(); tempSubtitleTask = nil
        manualSubtitle = choice
    }

    private func beginCaptionRequest() -> Int {
        captionRequest += 1
        pendingCaptionRequest = captionRequest
        cancelAutomaticSubtitles()
        tempSubtitleTask?.cancel(); tempSubtitleTask = nil
        return captionRequest
    }

    private func endCaptionRequest(_ request: Int) {
        guard pendingCaptionRequest == request else { return }
        pendingCaptionRequest = nil
        restoreCaptions()
    }

    private func resetTrackRequests() {
        captionRequest += 1
        pendingCaptionRequest = nil
        trackMetadataReady = false
        defaultCompatibilityAudio = nil
        cancelAutomaticSubtitles()
        automaticSubtitleAttempt = nil
        automaticSubtitleResult = nil
    }

    private func cancelAutomaticSubtitles() {
        guard let task = automaticSubtitleTask else { return }
        task.cancel()
        automaticSubtitleTask = nil
        findingSubtitles = false
        automaticSubtitleAttempt = nil
        automaticSubtitleTicket += 1
    }

    private func requestAutomaticSubtitles(_ language: String) {
        guard error.isEmpty, automaticSubtitleAttempt != language, let source, source.media.kind == "movie"
                || (source.media.kind == "tv" && source.episode != nil) else { return }
        cancelAutomaticSubtitles()
        automaticSubtitleAttempt = language
        automaticSubtitleTicket += 1
        findingSubtitles = true
        let ticket = automaticSubtitleTicket
        automaticSubtitleTask = Task { [weak self] in
            defer {
                if let self, self.automaticSubtitleTicket == ticket {
                    self.automaticSubtitleTask = nil
                    self.findingSubtitles = false
                }
            }
            do {
                // Some compatibility streams report their embedded tracks after playback starts.
                try await Task.sleep(for: .seconds(2))
                guard self?.error.isEmpty == true,
                      let captions = try await OnlineSubtitles.preferredCaptions(for: source, language: language),
                      let self, !Task.isCancelled, self.automaticSubtitleTicket == ticket, self.error.isEmpty else { return }
                self.automaticSubtitleResult = (language, captions)
                self.restoreCaptions()
            } catch {
                // Manual search stays available when the provider has no usable match.
            }
        }
    }

    private var timeline: PlaybackTimeline {
        let duration = duration, chapters = chapters
        let markers = communityTimings ? community : nil
        if let cachedTimeline { return cachedTimeline }
        let resolved = PlaybackTimeline(chapters: chapters, duration: duration, community: markers)
        cachedTimeline = resolved
        return resolved
    }
    var timelineSegments: PlaybackTimeline { timeline }
    var introTarget: Double? {
        recapTarget == nil ? target(in: timeline.intro) : nil
    }

    var recapTarget: Double? { target(in: timeline.recap) }

    private func target(in segment: PlaybackTimeline.Segment?) -> Double? {
        guard let segment, time >= segment.start, time < segment.end - 0.5, !finished else { return nil }
        return segment.end
    }

    var offersNextEpisode: Bool {
        guard nextEpisode != nil, sleepOption != .endOfEpisode, (!room.connected || room.hosts) else { return false }
        if finished { return true }
        guard !nextCancelled, let credits = timeline.credits else { return false }
        return time >= credits.start && (timeline.advanceAtCredits || time < credits.end)
    }

    func skipSegment() {
        if let target = recapTarget { action("seek", time: target) }
        else { skipIntro() }
    }

    func skipIntro() {
        if let at = introTarget {
            introSkipped = true
            action("seek", time: at)
        }
    }

    func cancelNext() {
        nextCancelled = true
        nextJob?.cancel(); nextJob = nil
        nextCountdown = nil
        nextDeadline = nil
    }

    func updateCommunityTimings(_ enabled: Bool) {
        communityTimings = enabled
        if hasVideo { loadAutomation(player.currentItem, source: source, ticket: generation) }
    }

    private func loadAutomation(_ item: AVPlayerItem?, source: HistoryEntry.Playback?, ticket: Int) {
        automationTask?.cancel()
        timingPending = communityTimings && source != nil
        automationTask = Task {
            let groups: [AVTimedMetadataGroup]
            if let item {
                groups = (try? await item.asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages)) ?? []
            } else { groups = [] }
            var markers: [VideoChapter] = []
            for group in groups {
                let name = group.items.first { $0.commonKey == .commonKeyTitle }
                let title = try? await name?.load(.stringValue)
                let seconds = group.timeRange.start.seconds
                if seconds.isFinite, !markers.contains(where: { $0.start == seconds }) {
                    markers.append(.init(title: title ?? "Chapter \(markers.count + 1)", start: seconds))
                }
            }
            guard !Task.isCancelled, ticket == generation else { return }
            chapters = markers.sorted { $0.start < $1.start }
            if let source {
                if communityTimings, let imdb = try? await Catalogue.imdb(source.media) {
                    let fetched = try? await PlaybackTimeline.lookup(imdb: imdb, season: source.episode?.season, episode: source.episode?.number)
                    if !Task.isCancelled, ticket == generation { community = fetched }
                }
                guard !Task.isCancelled, ticket == generation else { return }
                timingPending = false
                let following = try? await Catalogue.nextEpisode(after: source)
                if !Task.isCancelled, ticket == generation { nextEpisode = following }
            } else { timingPending = false }
        }
    }

    private func runAutomation(now: Int64) {
        guard !room.connected || room.hosts else { return }
        let advancing = error.isEmpty && transportPlaying && !seeking && playAfterPeerBuffer == nil
        if autoSkipIntro, !introSkipped, advancing, introTarget != nil { skipIntro() }
        let plan = timeline
        let atCredits = !timingPending && plan.advanceAtCredits && plan.credits.map { time >= $0.start } == true
        guard autoNext, sleepOption != .endOfEpisode, !nextCancelled, let episode = nextEpisode, finished || (advancing && atCredits) else {
            nextDeadline = nil
            if nextCountdown != nil { nextCountdown = nil }
            nextJob?.cancel(); nextJob = nil
            return
        }
        guard nextJob == nil else { return }
        let deadline = nextDeadline ?? now + 5000
        nextDeadline = deadline
        let seconds = Int(max(0, deadline - now + 999) / 1000)
        if nextCountdown != seconds { nextCountdown = seconds }
        guard seconds == 0 else { return }
        nextJob = Task {
            let ticket = generation
            let resolved = try? await SourceSelection.resolve(episode, maySearch: TorBox.key(account: TorrentSources.account) != nil)
            guard !Task.isCancelled, ticket == generation, !nextCancelled else { return }
            nextJob = nil
            nextCountdown = nil
            nextCancelled = true
            guard let (file, url) = resolved, !Task.isCancelled,
                  ticket == generation, autoNext, finished || (timeline.credits.map { time >= $0.start } == true && transportPlaying) else { return }
            if !finished { history.record(playback: source ?? episode, time: time, duration: duration, complete: true) }
            open(url, title: episode.label ?? episode.media.title, source: episode, torboxVideo: file)
        }
    }

    private func readySources(for episode: HistoryEntry.Playback) async -> [SourceVideo] {
        guard let key = TorBox.key(), let files = try? await TorBox.library(key: key) else { return [] }
        return files.filter { $0.matches(episode) }
    }

    /// Leaving a title: past 90% (the credits) it counts as finished, so Trakt is told to stop and mark it watched.
    /// Earlier it's a pause, so Trakt keeps the position and a later sync can't wipe the resume point.
    private func traktStop() {
        guard let source, duration > 0, !finished else { return }
        let position = min(time, duration)
        TraktSync.shared.scrobble(source, action: position >= duration * 0.9 ? "stop" : "pause", time: position, duration: duration)
    }

    func save() {
        guard let source, time > 0 || finished else { return }
        lastSave = RoomInvite.uptime()
        guard duration.isFinite, duration > 0, time.isFinite, time >= 0 else { return }
        if let lastSavedProgress, lastSavedProgress.time == time, lastSavedProgress.duration == duration,
           lastSavedProgress.complete == finished { return }
        lastSavedProgress = (time, duration, finished)
        history.record(playback: source, time: time, duration: duration, complete: finished)
    }

    func shareableVideo(for requestedMedia: String) -> URL? {
        guard room.hosts, requestedMedia == media, torboxVideo != nil, let url = videoURL,
              let key = TorBox.key(), !key.isEmpty, let decoded = url.absoluteString.removingPercentEncoding,
              !decoded.contains(key), !url.absoluteString.contains(key) else { return nil }
        return WatchRoom.allowedVideo(url.absoluteString)
    }

    func publish() {
        guard room.connected, room.hosts else { return }
        lastPublish = RoomInvite.uptime()
        let intent = hasVideo && !audio.interrupted && !finished && error.isEmpty && (playAfterPeerBuffer ?? wantsPlayback)
        let preparing = !transportPrepared
        let waiting = hostBuffer.update(intent && (preparing || transportWaiting), at: lastPublish)
        let hold = playAfterPeerBuffer != nil ? "guest" : intent && (preparing || waiting) ? "host" : nil
        room.publish(media: media, time: time, playing: hold == nil && intent, title: source.flatMap(RoomTitle.init),
                     hold: hold, intent: intent, seek: seekSequence)
    }

    private func perform(_ action: String, time: Double) {
        guard hasVideo else { return }
        if action == "play" && (audio.interrupted || !error.isEmpty) { return }
        if playAfterPeerBuffer != nil, action == "play" || action == "pause" {
            playAfterPeerBuffer = action == "play"
            publish()
            return
        }
        switch action {
        case "play":
            if finished { seek(0) }
            finished = false
            playTransport()
        case "pause":
            pauseTransport()
            save()
        case "seek":
            seek(time)
        default: return
        }
        publish()
    }

    private func updateFromHost(_ snapshot: WatchRoom.Snapshot?) {
        guard hasVideo else { return }
        guard let snapshot else {
            remoteMedia = ""
            pauseTransport()
            return
        }
        let newMedia = remoteMedia != snapshot.media
        let explicit = newMedia || (snapshot.seek != nil && snapshot.seek != remoteSeek)
        if newMedia { driftCorrection = RoomDriftCorrection() }
        remoteMedia = snapshot.media
        remoteSeek = snapshot.seek
        let target = room.target(snapshot)
        let recovering = snapshot.hold == "guest" && (snapshot.intent ?? wantsPlayback)
        if (explicit || snapshot.hold == nil), !seeking || explicit {
            let ready = compatibility.map { $0.ready && !$0.waiting && !$0.seekPending } ??
                (player.currentItem?.status == .readyToPlay && !transportWaiting)
            if driftCorrection.shouldSeek(drift: abs(time - target), playing: snapshot.playing,
                                          explicit: explicit, ready: ready, at: RoomInvite.uptime()) { seek(target) }
        }
        let shouldPlay = snapshot.playing || recovering
        if shouldPlay != wantsPlayback {
            if shouldPlay {
                finished = false
                playTransport()
            } else { pauseTransport() }
        }
    }

    private func seek(_ target: Double) {
        guard target.isFinite else { return }
        let value = max(0, duration > 0 ? min(target, duration) : target)
        resetStallWatch()
        nowPlayingClock = NowPlayingClock()
        if room.connected && room.hosts { seekSequence = (seekSequence + 1) % 2_147_483_647 }
        time = value
        if !captionText.isEmpty { captionText = "" }
        if let compatibility {
            captionLanding = .init(target: value, waitUntil: RoomInvite.uptime() + 750)
            compatibility.seek(value)
            refreshCaption()
            return
        }
        if player.currentItem?.status != .readyToPlay { initialPosition = value; return }
        if initialPosition != nil {
            initialPosition = nil
            initialSeekPending = true
        }
        let when = CMTime(seconds: value, preferredTimescale: 1000)
        seeking = true
        seekRequest &+= 1
        let ticket = generation
        let request = seekRequest
        let tolerance = room.connected ? CMTime.zero : CMTime(seconds: 0.18, preferredTimescale: 1000)
        player.seek(to: when, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            Task { @MainActor in
                guard let self, ticket == self.generation, request == self.seekRequest else { return }
                self.seeking = false
                if self.initialSeekPending {
                    self.initialSeekPending = false
                    self.startupDeadline = nil
                    self.startTransportIfReady()
                    self.linkReadyVideo()
                }
                self.refreshCaption()
            }
        }
    }
}
