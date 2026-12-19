import AVKit
import MediaPlayer
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
@MainActor
struct InterludeApp: App {
    @State private var playback = Playback()

    var body: some Scene {
        WindowGroup {
            InterludeView(playback: playback, room: playback.room, audio: playback.audio, history: playback.history)
        }
    }
}

@MainActor
private struct InterludeView: View {
    private enum Page: Hashable { case discover, search, library, profile }

    let playback: Playback
    let room: WatchRoom
    @ObservedObject var audio: RoomAudio
    let history: HistoryStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var connections = PlaybackConnections()
    @State private var page: Page = .discover
    @State private var playerOpen = false
    @State private var showConnections = false
    @State private var importProfile = false
    @State private var files = false
    @State private var library = false
    @State private var downloads = false
    @State private var roomPage = false
    @State private var roomSelection: WatchRoom.Snapshot?
    @State private var settings = false
    @State private var episodesSheet = false
    @State private var chosenEpisode: HistoryEntry.Playback?
    @State private var insightSheet = false
    @State private var startsInSubtitles = false
    @State private var changeSourceAfterSettings = false
    @State private var importingCaptions = false
    @State private var subtitleImportGeneration: Int?
    @State private var replaceSource = false
    @State private var replaceDirectPlayback: Int?
    @State private var pendingResume: HistoryEntry.Playback?
    @State private var quickPlayID: UUID?
    @State private var quickPlay: Task<Void, Never>?
    @State private var quickSelection: HistoryEntry.Playback?
    @State private var pendingJoin: String?
    @State private var pendingJoinSource: RoomSource?
    @State private var failedRoomSource: RoomSourceChange?
    @State private var roomSourcePicker: RoomSourceChange?
    @State private var hostAfterOpening = false
    @State private var openRoomAfterLibrary = false
    @State private var openRoomAfterSettings = false
    @State private var nextAfterSettings: HistoryEntry.Playback?
    @State private var fullscreen = false
    @State private var showLink = false
    @StateObject private var pictureInPicture = VideoPictureInPicture()
    @State private var message = ""
    @State private var fileError: String?
    @State private var micBusy = false

    var body: some View {
        withPlaybackSheets(playerLayout)
            .preferredColorScheme(history.themes.active.scheme)
            .tint(ProfileTheme.color(history.themes.active.accent))
            .onAppear {
                pictureInPicture.onRestore = {
                    guard playback.hasVideo else { return false }
                    playerOpen = true
                    return true
                }
            }
    }

    private var playerLayout: some View {
        ZStack {
            tabs
                .opacity(playerOpen && playback.hasVideo ? 0 : 1)
                .allowsHitTesting(!(playerOpen && playback.hasVideo))
                .accessibilityHidden(playerOpen && playback.hasVideo)

            if playback.hasVideo {
                Group {
                    if fullscreen {
                        videoPlayer
                            .background(Color.black.ignoresSafeArea())
                            .persistentSystemOverlays(.hidden)
                    } else {
                        playerSheet
                    }
                }
                .opacity(playerOpen ? 1 : 0)
                .scaleEffect(playerOpen ? 1 : 0.985)
                .allowsHitTesting(playerOpen)
                .accessibilityHidden(!playerOpen)
                .zIndex(playerOpen ? 2 : -1)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: playerOpen)
        .overlay(alignment:.bottom) {
            if let removed = history.removedFromList, !playerOpen {
                HStack {
                    Text("Removed " + removed.title).lineLimit(1)
                    Button("Undo") { history.undoListRemoval() }
                }.padding().background(.regularMaterial, in:Capsule()).padding(.bottom,62)
                    .task(id:removed.key) {
                        try? await Task.sleep(for:.seconds(7))
                        if !Task.isCancelled && history.removedFromList?.key == removed.key { history.removedFromList = nil }
                    }
            }
        }
        .overlay(alignment: .top) {
            if quickPlayID != nil {
                sourceProgress(quickSelection)
            } else if let failedRoomSource, room.incomingSource == failedRoomSource, !library, !settings, !roomPage {
                roomSourceUnavailable(failedRoomSource)
            } else if !roomPage, let offer = room.offer, !library, !settings {
                let name = offer.title?.name ?? offer.source?.displayName ?? "a shared video"
                let episode = offer.title.flatMap { title in title.episode.map { " · S\(title.season ?? 0) E\($0)" } } ?? ""
                VStack(alignment: .leading, spacing: 8) {
                    Label("\(room.friend.isEmpty ? "Your friend" : room.friend) \(room.hosts ? "suggested" : "started") \(name)\(episode)",
                          systemImage: "person.2.wave.2")
                        .font(.subheadline.weight(.semibold)).lineLimit(3)
                    HStack {
                        Button("Watch together") { room.dismissOffer(offer.media); openShared(offer) }.buttonStyle(.borderedProminent)
                        Button("Not now") { room.dismissOffer(offer.media) }.buttonStyle(.bordered)
                    }
                }
                .padding(12).background(.regularMaterial, in: .rect(cornerRadius: 16))
                .padding(.horizontal, 12).padding(.top, 5)
                .shadow(color: .black.opacity(0.25), radius: 9, y: 4)
            }
        }
        .onAppear { connections.refresh() }
    }

    private var tabs: some View {
        TabView(selection: $page) {
            browsing(CataloguePage(history: history, connected: connections.connected.contains(.tmdb),
                                   openConnections: openConnections, openRoom: showRoom,
                                   openFile: chooseVideoFile, openLink: chooseVideoLink,
                                   importProfile: { showConnections = false; page = .profile; importProfile = true }, play: openSelection)
                .id(connections.revisions[.tmdb, default: 0]))
                .tabItem { Label("Home", systemImage: "house") }.tag(Page.discover)

            browsing(CataloguePage(history: history, connected: connections.connected.contains(.tmdb), searchOnly: true,
                                   openConnections: openConnections, openRoom: showRoom,
                                   openFile: chooseVideoFile, openLink: chooseVideoLink,
                                   importProfile: { showConnections = false; page = .profile; importProfile = true }, play: openSelection)
                .id(connections.revisions[.tmdb, default: 0]))
                .tabItem { Label("Search", systemImage: "magnifyingglass") }.tag(Page.search)

            browsing(HistoryPage(store: history, play: openSelection, downloads: showDownloads,
                                 openFile: chooseVideoFile,
                                 openLink: chooseVideoLink, live: { openLinkedVideo($0, shareLink:false, live:true) }))
                .tabItem { Label("Library", systemImage: "books.vertical") }.tag(Page.library)

            browsing(ProfilePage(store: history, playback: playback, connections: connections, showConnections: $showConnections, importing: $importProfile))
                .tabItem { Label("Profile", systemImage: "person.crop.circle") }.tag(Page.profile)
        }
        .onChange(of: page) { _, _ in abandonQuickPlay() }
        .onChange(of: connections.revisions[.torbox, default: 0]) { _, _ in abandonQuickPlay() }
    }

    private func sourceProgress(_ selection: HistoryEntry.Playback?) -> some View {
        HStack(spacing: 10) {
            ProgressView()
            VStack(alignment: .leading) {
                Text("Finding a source").font(.subheadline.weight(.medium))
                Text(selection?.label ?? selection?.media.title ?? pendingJoinSource?.displayName ?? "Shared video")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button("Sources") {
                pendingResume = selection
                cancelQuickPlay()
                library = true
            }
            Button("Cancel", systemImage: "xmark", action: abandonQuickPlay)
                .labelStyle(.iconOnly)
        }.padding(12).background(.regularMaterial, in: .rect(cornerRadius: 16)).padding(.horizontal)
    }

    private func roomSourceUnavailable(_ change: RoomSourceChange) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Couldn’t open your friend’s source").font(.subheadline.weight(.semibold))
            Text(change.source.displayName).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            Button("Choose a source") {
                abandonQuickPlay()
                pendingResume = playback.selection
                replaceSource = true
                roomSourcePicker = change
                library = true
            }.buttonStyle(.borderedProminent)
        }
        .padding(12).background(.regularMaterial, in: .rect(cornerRadius: 16)).padding(.horizontal)
    }

    private func browsing<Content: View>(_ content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if playback.hasVideo && !playerOpen {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        Button {
                            playerOpen = true
                        } label: {
                            HStack(spacing: 10) {
                                let media = playback.selection?.media
                                CatalogueImage(media?.backdrop ?? media?.poster, cornerRadius: 7).frame(width: 54, height: 34)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(playback.selection?.media.title ?? playback.title)
                                        .font(.subheadline.weight(.semibold)).lineLimit(1)
                                    if let label = playback.selection?.label {
                                        Text(label).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 0)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityHint("Opens the player")
                        Button {
                            playback.action(playback.isPlaying ? "pause" : "play")
                        } label: {
                            Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel(playback.isPlaying ? "Pause" : "Play").disabled(!playback.error.isEmpty)
                        Button {
                            abandonQuickPlay()
                            pictureInPicture.stop()
                            playback.closeVideo()
                        } label: {
                            Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Close player")
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    if playback.duration > 0 {
                        GeometryReader { geo in
                            let ratio = max(0, min(1, playback.time / playback.duration))
                            ZStack(alignment: .leading) {
                                Rectangle().fill(.secondary.opacity(0.25))
                                Rectangle().fill(Color.accentColor).frame(width: geo.size.width * ratio)
                            }
                        }.frame(height: 2.5)
                    }
                }
                .background(.regularMaterial, in: .rect(cornerRadius: 14))
                .clipShape(.rect(cornerRadius: 14))
                .shadow(color: .black.opacity(0.22), radius: 8, y: 3)
                .padding(.horizontal, 10).padding(.vertical, 4)
            }
        }
    }

    private var playerSheet: some View {
        let media = playback.selection?.media
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    videoPlayer
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .background(.black)
                        .clipShape(.rect(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(media?.title ?? playback.title).font(.title2.bold()).lineLimit(2)
                        if let episode = playback.selection?.label {
                            Text(episode).font(.subheadline.weight(.semibold)).foregroundStyle(Color.accentColor).lineLimit(2)
                        }
                        let metaParts: [String] = [
                            media?.year,
                            media?.rating.flatMap { $0 > 0 ? String(format: "★ %.1f", $0) : nil },
                            media?.runtimeLabel
                        ].compactMap { $0 }.filter { !$0.isEmpty }
                        if !metaParts.isEmpty {
                            Text(metaParts.joined(separator: "  ·  "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if let description = media?.description, !description.isEmpty {
                        Text(description)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                    if media?.kind == "tv" && media?.provider != "tvmaze" {
                        Button("Episodes", systemImage: "list.bullet.rectangle") {
                            playback.endBoost()
                            episodesSheet = true
                        }.buttonStyle(.bordered)
                    }
                    PlayerRoomControls(room: room, audio: audio, playback: playback, showRoom: { roomPage = true }, openShared: openShared)
                    if !message.isEmpty { Text(message).foregroundStyle(.orange).font(.callout) }
                }
                .padding()
            }
            .background(ProfileTheme.color(history.themes.active.background))
            .navigationTitle("Now Playing")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Minimize", systemImage: "chevron.down") {
                        setFullscreen(false)
                        playerOpen = false
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("Open video", systemImage: "folder") { openVideoActions }
                }
            }
        }
    }

    /// Change source, settings and close live in the player's own options menu (the ellipsis on the video).
    private func closePlayer() {
        playerOpen = false
        if fullscreen { setFullscreen(false) }
        abandonQuickPlay()
        pictureInPicture.stop()
        playback.closeVideo()
    }

    private func cancelQuickPlay() {
        quickPlay?.cancel()
        quickPlay = nil
        quickPlayID = nil
        quickSelection = nil
    }

    private func abandonQuickPlay() {
        guard quickPlayID != nil else { return }
        cancelQuickPlay()
        pendingJoin = nil
        pendingJoinSource = nil
        hostAfterOpening = false
    }

    private func chooseVideoFile() {
        abandonQuickPlay()
        replaceDirectPlayback = nil
        importingCaptions = false
        files = true
    }

    private func chooseVideoLink() {
        abandonQuickPlay()
        replaceDirectPlayback = nil
        showLink = true
    }

    private func showDownloads() {
        abandonQuickPlay()
        downloads = true
    }

    private func openSelection(_ selection: HistoryEntry.Playback, _ together: Bool) {
        if !together, !room.connected, playback.hasVideo, playback.error.isEmpty, playback.selection?.id == selection.id {
            abandonQuickPlay()
            playerOpen = true
            playback.action("play")
            return
        }
        openAutomatically(selection, together: together)
    }

    private func openShared(_ share: WatchRoom.Snapshot) {
        roomPage = false
        if room.hosts {
            guard let selection = share.title?.playback else { return }
            if playback.selection?.id == selection.id, playback.hasVideo, playback.error.isEmpty { playerOpen = true }
            else { openAutomatically(selection) }
            return
        }
        guard room.connected, let latest = room.snapshot, !latest.media.isEmpty, latest.media == share.media else { return }
        let selection = latest.title?.playback
        if playback.hasVideo, playback.error.isEmpty, room.linked == latest.media {
            playerOpen = true
            return
        }
        if let source = latest.source, let rawURL = source.url, let url = TorBox.playbackURL(rawURL) {
            abandonQuickPlay()
            playback.open(url, title: latest.title?.name ?? source.displayName, source: selection, joinMedia: latest.media, joinSource: source)
            playerOpen = true
            return
        }
        if TorBox.key() == nil && (latest.source != nil || latest.title != nil) {
            room.askForVideo()
            roomPage = true
            return
        }
        if latest.source == nil {
            cancelQuickPlay()
            hostAfterOpening = false
            pendingJoin = latest.media
            pendingJoinSource = nil
            pendingResume = selection
            library = true
            return
        }
        openAutomatically(selection, join: latest.media, preferredSource: latest.source)
    }

    private func refreshRoomQuickPlay() {
        guard quickPlayID != nil, let pendingJoin else { return }
        guard room.connected, let latest = room.snapshot, latest.media == pendingJoin else {
            abandonQuickPlay()
            return
        }
        if latest.source != pendingJoinSource { openShared(latest) }
    }

    private func openAutomatically(_ selection: HistoryEntry.Playback?, together: Bool = false, join: String? = nil, preferredSource: RoomSource? = nil) {
        guard selection != nil || preferredSource != nil else { return }
        cancelQuickPlay()
        hostAfterOpening = together
        pendingJoin = join
        pendingJoinSource = preferredSource
        guard connections.connected.contains(.torbox) else {
            pendingResume = selection
            library = true
            return
        }
        let ticket = UUID()
        let generation = playback.generation
        quickPlayID = ticket
        quickSelection = selection
        quickPlay = Task {
            let result: (SourceVideo, URL)?
            if let preferredSource { result = try? await SourceSelection.resolve(source: preferredSource, for: selection) }
            else if let selection { result = try? await SourceSelection.resolve(selection, maySearch: connections.connected.contains(.addon)) }
            else { result = nil }
            guard !Task.isCancelled, quickPlayID == ticket else { return }
            guard playback.generation == generation else { abandonQuickPlay(); return }
            if let join {
                refreshRoomQuickPlay()
                guard quickPlayID == ticket, room.connected, room.snapshot?.media == join, room.snapshot?.source == preferredSource else { return }
            }
            quickPlayID = nil
            quickPlay = nil
            quickSelection = nil
            if let (video, url) = result {
                selectVideo(video, url, selection: selection ?? video.playback, fromPicker: false)
            } else {
                pendingResume = selection
                library = true
            }
        }
    }

    private var openVideoActions: some View {
        Group {
            Button("Files", systemImage: "folder", action: chooseVideoFile)
            Button("Downloads", systemImage: "tray.full", action: showDownloads)
            Button("Video link", systemImage: "link", action: chooseVideoLink)
        }
    }

    private func setFullscreen(_ next: Bool) {
        playback.endBoost()
        fullscreen = next
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            let mask: UIInterfaceOrientationMask = next ? .landscape : .allButUpsideDown
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
        }
    }

    private var videoPlayer: some View {
        VideoPlayerView(
            playback: playback,
            pictureInPicture: pictureInPicture,
            fullscreen: fullscreen,
            toggleFullscreen: { setFullscreen(!fullscreen) },
            minimize: {
                if fullscreen { setFullscreen(false) }
                else { playerOpen = false }
            },
            openSettings: { showPlaybackSettings() },
            openSubtitles: { showPlaybackSettings(subtitles: true) },
            playNext: openNext,
            roomControls: room.connected,
            voiceAvailable: room.voiceReady,
            voiceJoined: room.relayed ? room.hostedVoice.joined : audio.listening,
            microphoneOn: room.relayed ? room.hostedVoice.microphone : audio.microphone,
            microphoneBusy: micBusy || room.hostedVoice.changingMicrophone,
            toggleMicrophone: togglePlayerMicrophone,
            openRoom: showRoom,
            changeSource: changeSource,
            closeVideo: closePlayer,
            openEpisodes: playback.selection?.media.kind == "tv" && playback.selection?.media.provider != "tvmaze" ? {
                playback.endBoost()
                episodesSheet = true
            } : nil,
            openInSight: (playback.selection?.media.id != nil && playback.selection?.media.provider != "tvmaze" && (playback.selection?.media.kind == "movie" || playback.selection?.media.kind == "tv")) ? {
                playback.endBoost()
                insightSheet = true
            } : nil
        )
    }

    private func showPlaybackSettings(subtitles: Bool = false) {
        playback.endBoost()
        importingCaptions = false
        startsInSubtitles = subtitles
        settings = true
    }

    private func togglePlayerMicrophone() {
        guard room.connected, room.voiceReady, !micBusy else { return }
        guard room.relayed ? room.hostedVoice.joined : audio.listening else { showRoom(); return }
        micBusy = true
        Task {
            defer { micBusy = false }
            do {
                if room.relayed {
                    try await room.hostedVoice.setMicrophone(!room.hostedVoice.microphone)
                } else if audio.microphone { audio.muteMicrophone() }
                else {
                    await audio.enableMicrophone { scenePhase != .background && room.connected && room.voiceReady && audio.listening }
                }
            } catch {
                message = error.localizedDescription
                showRoom()
            }
        }
    }

    private func openNext() {
        guard let following = playback.nextEpisode, !room.connected || room.hosts else { return }
        playback.cancelNext()
        openAutomatically(following)
    }

    private func openConnections() {
        playerOpen = false
        page = .profile
        showConnections = true
    }

    private func showRoom() {
        abandonQuickPlay()
        roomPage = true
    }

    private func changeSource() {
        if playback.selection == nil {
            replaceDirectPlayback = playback.generation
            if playback.usesFileSource {
                importingCaptions = false
                files = true
            } else {
                setFullscreen(false)
                playerOpen = true
                showLink = true
            }
            return
        }
        pendingResume = playback.selection
        replaceSource = true
        library = true
    }

    private func selectVideo(_ video: SourceVideo, _ url: URL) {
        selectVideo(video, url, selection: pendingResume ?? video.playback, fromPicker: library)
    }

    private func selectVideo(_ video: SourceVideo, _ url: URL, selection: HistoryEntry.Playback, fromPicker: Bool) {
        if roomSourcePicker != nil || pendingJoin != nil {
            guard room.connected, roomSourcePicker == nil || room.incomingSource == roomSourcePicker,
                  pendingJoin == nil || (room.snapshot?.media == pendingJoin && room.snapshot?.source == pendingJoinSource) else { return }
        }
        let replacing = replaceSource
        let associated = replacing ? playback.selection : selection
        if let roomSourcePicker, room.hosts {
            room.acknowledgeSource(roomSourcePicker, exact: false)
            room.shareSource(hash: video.hash, filename: video.title, release: video.collection, url: nil)
        }
        if let associated { video.remember(for: associated.id) }
        playback.open(url, title: replacing ? playback.title : selection.label ?? selection.media.title,
                      source: replacing ? playback.selection : selection, joinMedia: pendingJoin, joinSource: pendingJoinSource,
                      startPaused: hostAfterOpening && !room.connected, replacing: replacing, torboxVideo: video)
        if replacing {
            if let roomSourcePicker {
                if !room.hosts { room.acknowledgeSource(roomSourcePicker, exact: false) }
                failedRoomSource = nil
            } else if room.connected {
                room.shareSource(hash: video.hash, filename: video.title, release: video.collection, url: nil)
                playback.publish()
            }
        }
        if !replacing, pendingJoin == nil, let title = associated.flatMap(RoomTitle.init) { room.suggest(title) }
        message = ""
        roomPage = false
        playerOpen = true
        if fromPicker {
            openRoomAfterLibrary = hostAfterOpening
            library = false
        } else {
            downloads = false
            if hostAfterOpening { showRoom() }
            pendingResume = nil
            pendingJoin = nil
            pendingJoinSource = nil
            hostAfterOpening = false
        }
    }

    private func withRoomSourceTracking<V: View>(_ view: V) -> some View {
        view
            .task(id: room.incomingSource) {
                guard let incoming = room.incomingSource else { return }
                await followRoomSource(incoming)
            }
            .onChange(of: room.snapshot?.media) { _, _ in refreshRoomQuickPlay() }
            .onChange(of: room.snapshot?.source) { _, _ in refreshRoomQuickPlay() }
    }

    private func withPlaybackSheets<V: View>(_ view: V) -> some View {
        withRoomSourceTracking(view)
        .task(id: playback.hasVideo || room.connected) {
            guard playback.hasVideo || room.connected else { return }
            while !Task.isCancelled {
                playback.tick()
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        .task {
            if room.state == .idle && RoomRelay.valid(room.recentCode) { roomPage = true }
            await TraktSync.shared.sync()
        }
        .onChange(of: room.requests.first?.id) { _, value in
            if value != nil { roomPage = true }
        }
        .onChange(of: room.approvedVideo) { _, value in
            guard let url = value, let latest = room.snapshot, room.connected, !room.hosts else { return }
            room.approvedVideo = nil
            roomPage = false
            abandonQuickPlay()
            playback.open(url, title: latest.title?.name ?? "Shared video", source: latest.title?.playback,
                          joinMedia: latest.media, joinSource: latest.source)
            playerOpen = true
        }
        .onChange(of: scenePhase) { _, phase in
            playback.resetStallWatch()
            if phase != .active { playback.endBoost() }
            if phase == .active { Task { await TraktSync.shared.sync() } }
            if phase == .background {
                playback.save()
                history.flush()
                audio.muteMicrophone()
                room.hostedVoice.suspendMicrophone()
            }
        }
        .onChange(of: playback.compatibility != nil) { _, usingCompatibility in
            if usingCompatibility { pictureInPicture.stop() }
        }
        .sheet(isPresented: $roomPage, onDismiss: {
            if let share = roomSelection {
                roomSelection = nil
                openShared(share)
            }
        }) {
            NavigationStack {
                RoomPage(room: room, audio: audio, playback: playback) { share in
                    roomSelection = share
                    roomPage = false
                }
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { roomPage = false } } }
            }
            .presentationDragIndicator(.visible)
        }
        .fileImporter(isPresented: $files, allowedContentTypes: importingCaptions ? [.data] : [.movie, .mpeg4Movie, .quickTimeMovie, .data]) { result in
            let subtitle = importingCaptions
            let subtitleTicket = subtitleImportGeneration
            let replacing = replaceDirectPlayback == playback.generation
            replaceDirectPlayback = nil
            importingCaptions = false
            subtitleImportGeneration = nil
            switch result {
            case .success(let url):
                message = ""
                if subtitle {
                    guard let subtitleTicket, subtitleTicket == playback.generation else { return }
                    Task {
                        do { try await playback.importCaptions(url, for: subtitleTicket) }
                        catch {
                            if subtitleTicket == playback.generation { fileError = error.localizedDescription }
                        }
                    }
                } else {
                    playback.open(url, title: replacing ? playback.title : url.deletingPathExtension().lastPathComponent,
                                  source: replacing ? playback.selection : nil, replacing: replacing)
                    playerOpen = true
                }
            case .failure(let error):
                let cause = error as NSError
                if cause.domain != NSCocoaErrorDomain || cause.code != NSUserCancelledError {
                    fileError = subtitle ? "Couldn’t open this subtitle file." : "Couldn’t open this video from Files."
                }
            }
        }
        .alert("File unavailable", isPresented: Binding(get: { fileError != nil }, set: { if !$0 { fileError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(fileError ?? "") }
        .sheet(isPresented: $library, onDismiss: {
            pendingResume = nil
            pendingJoin = nil
            pendingJoinSource = nil
            roomSourcePicker = nil
            hostAfterOpening = false
            replaceSource = false
            if openRoomAfterLibrary { openRoomAfterLibrary = false; showRoom() }
        }) {
            TorBoxLibrary(store: history, connections: connections, resume: pendingResume, sourcePicker: true,
                          roomSourceHint: roomSourcePickerHint, select: selectVideo)
        }
        .sheet(isPresented: $downloads) {
            TorBoxLibrary(store: history, connections: connections, resume: nil, sourcePicker: false, modal: true,
                          openConnections: { downloads = false; openConnections() }, select: selectVideo)
        }
        .sheet(isPresented: $showLink, onDismiss: { replaceDirectPlayback = nil }) {
            VideoLinkSheet(inRoom: room.connected && (room.hosts || !room.linked.isEmpty), open: { openLinkedVideo($0, shareLink:$1) })
        }
        .sheet(isPresented: $settings, onDismiss: {
            if openRoomAfterSettings { openRoomAfterSettings = false; showRoom() }
            else if importingCaptions { files = true }
            else if let next = nextAfterSettings {
                nextAfterSettings = nil
                openAutomatically(next)
            }
            else if changeSourceAfterSettings { changeSourceAfterSettings = false; changeSource() }
        }) {
            PlayerSettings(playback: playback, room: room, watchTogether: {
                openRoomAfterSettings = true
                settings = false
            }, playNext: {
                settings = false
                if let following = playback.nextEpisode {
                    playback.cancelNext()
                    nextAfterSettings = following
                }
            }, importCaptions: {
                subtitleImportGeneration = playback.generation
                importingCaptions = true
                settings = false
            }, sources: {
                changeSourceAfterSettings = true
                settings = false
            }, startsInSubtitles: startsInSubtitles)
        }
        .sheet(isPresented: $episodesSheet, onDismiss: {
            if let chosenEpisode {
                self.chosenEpisode = nil
                openSelection(chosenEpisode, false)
            }
        }) {
            if let selection = playback.selection, selection.media.kind == "tv" {
                InPlayerEpisodesSheet(
                    media: selection.media,
                    currentSeason: selection.episode?.season,
                    currentNumber: selection.episode?.number
                ) { chosen in
                    chosenEpisode = chosen
                    episodesSheet = false
                }
            }
        }
        .sheet(isPresented: $insightSheet) {
            InSightSheet(playback: playback)
        }
    }

    private var roomSourcePickerHint: String? {
        if let roomSourcePicker {
            guard room.connected, room.incomingSource == roomSourcePicker else { return "The room changed. Close this list to see the latest source." }
            return "Your friend switched to \(roomSourcePicker.source.displayName). Choose the same file to sync."
        }
        guard let pendingJoin else { return nil }
        guard room.connected, room.snapshot?.media == pendingJoin, room.snapshot?.source == pendingJoinSource else {
            return "The room changed. Close this list and open the latest share."
        }
        return pendingJoinSource.map { "Your friend is using \($0.displayName). Choose the same file to sync." }
            ?? "Your friend hasn’t shared a source. Choose a matching file to sync."
    }

    private func followRoomSource(_ change: RoomSourceChange) async {
        guard !Task.isCancelled, playback.hasVideo, room.connected, room.incomingSource == change else { return }
        let source = change.source
        let currentSelection = playback.selection
        let currentTitle = playback.title.isEmpty ? source.displayName : playback.title
        let ticket = playback.generation
        let match: (SourceVideo?, URL)?
        if let rawURL = source.url, let url = TorBox.playbackURL(rawURL) { match = (nil, url) }
        else { match = try? await SourceSelection.resolve(source: source, for: currentSelection) }
        guard !Task.isCancelled, playback.generation == ticket, room.connected, room.incomingSource == change else { return }
        guard let (video, url) = match else {
            failedRoomSource = change
            return
        }
        if let currentSelection { video?.remember(for: currentSelection.id) }
        failedRoomSource = nil
        message = ""
        if room.hosts { room.acknowledgeSource(change) }
        playback.open(url, title: currentTitle, source: currentSelection, replacing: true, torboxVideo: video)
        if !room.hosts { room.acknowledgeSource(change) }
    }

    private func openLinkedVideo(_ url: URL, shareLink: Bool, live: Bool = false) {
        abandonQuickPlay()
        let synchronized = room.connected && (room.hosts || !room.linked.isEmpty)
        let switching = playback.hasVideo && synchronized
        let replacing = !live && (switching || replaceDirectPlayback == playback.generation)
        let label = live ? "Live TV" : (url.lastPathComponent.isEmpty ? "Online video" : url.lastPathComponent)
        message = ""
        showLink = false
        if switching, !room.hosts, !shareLink { room.unlink() }
        playback.open(url, title: replacing && !playback.title.isEmpty ? playback.title : label,
                      source: replacing ? playback.selection : nil, replacing: replacing)
        if synchronized, shareLink {
            room.shareSource(hash: nil, filename: label, release: nil, url: url.absoluteString)
            playback.publish()
        } else if switching {
            room.setLocalSource(nil)
            playback.publish()
        }
        playerOpen = true
    }
}

private struct VideoLinkSheet: View {
    let inRoom: Bool
    let open: (URL, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var share = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://…", text: $link)
                        .accessibilityLabel("HTTPS video link")
                        .textContentType(.URL).keyboardType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($focused).submitLabel(.go).onSubmit(submit)
                } footer: {
                    Text(link.isEmpty || TorBox.playbackURL(link) != nil ? "Use a direct HTTPS video or HLS stream link." : "Enter a valid HTTPS address without a username or password.")
                }
                if inRoom { Toggle("Share this link with the room", isOn: $share) }
            }
            .navigationTitle("Open video link").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Open", action: submit).disabled(TorBox.playbackURL(link) == nil) }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }

    private func submit() {
        if let url = TorBox.playbackURL(link) { open(url, inRoom && share) }
    }
}

@MainActor
private struct PlayerRoomControls: View {
    let room: WatchRoom
    @ObservedObject var audio: RoomAudio
    let playback: Playback
    let showRoom: () -> Void
    let openShared: (WatchRoom.Snapshot) -> Void

    var body: some View {
        Button(action: showRoom) {
            HStack {
                Label("Watch Together", systemImage: "person.2.wave.2")
                Spacer()
                if room.connected { Text("Connected").foregroundStyle(.secondary) }
                Image(systemName: "chevron.right").font(.caption)
            }
            .padding(12)
            .background(.thinMaterial, in: .rect(cornerRadius: 11))
        }.buttonStyle(.plain)

        if room.connected, !room.hosts, room.linked.isEmpty, let share = room.snapshot {
            if playback.hasVideo, !share.media.isEmpty, share.source == nil {
                Button("Sync this video") { room.link() }.buttonStyle(.borderedProminent)
            }
            if let name = share.title?.name ?? share.source?.displayName {
                Button("Open \(name)") { openShared(share) }.buttonStyle(.borderedProminent)
            }
        }
        if room.state == .disconnected {
            Text(room.roomNotice).foregroundStyle(.secondary).font(.callout)
        } else if room.connected, room.waitingMedia != nil || (!room.linked.isEmpty && room.snapshot?.hold != nil) {
            Text("Waiting for playback to buffer…").foregroundStyle(.secondary).font(.callout)
        }
        if !audio.notice.isEmpty { Text(audio.notice).foregroundStyle(.secondary).font(.callout) }
    }
}

struct AudioRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView(frame: .zero)
        picker.prioritizesVideoDevices = true
        picker.accessibilityLabel = "Audio output"
        return picker
    }
    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

@MainActor
private struct InPlayerEpisodesSheet: View {
    private struct EpisodeRequest: Equatable { let season: Int?; let retry: Int }

    let media: HistoryEntry.Playback.Media
    let currentSeason: Int?
    let currentNumber: Int?
    let choose: (HistoryEntry.Playback) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var details: CatalogueTitle?
    @State private var season: Int?
    @State private var loadedSeason: Int?
    @State private var retry = 0
    @State private var episodes: [CatalogueEpisode] = []
    @State private var loading = true
    @State private var error = ""

    var body: some View {
        NavigationStack {
            List {
                if let seasons = details?.seasons, seasons.count > 1 {
                    Picker("Season", selection: $season) {
                        ForEach(seasons, id: \.self) { number in
                            Text(number == 0 ? "Specials" : "Season \(number)").tag(Optional(number))
                        }
                    }
                }
                if loading || (error.isEmpty && season != loadedSeason) {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Loading episodes…").foregroundStyle(.secondary)
                    }
                } else if !error.isEmpty {
                    Section {
                        Text(error).foregroundStyle(.orange)
                        Button("Try again") { retry += 1 }
                    }
                } else if episodes.isEmpty {
                    ContentUnavailableView("No episodes available", systemImage: "tv",
                                           description: Text("Episode listings aren’t available for this video."))
                } else if let season {
                    ForEach(episodes) { episode in
                        let playing = season == currentSeason && episode.id == currentNumber
                        Button {
                            guard let details else { return }
                            choose(details.playback(season: season, episode: episode))
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("E\(episode.id) · \(episode.name)")
                                        .font(.body.weight(playing ? .bold : .medium))
                                        .foregroundStyle(playing ? Color.accentColor : .primary)
                                    if !episode.overview.isEmpty {
                                        Text(episode.overview)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer(minLength: 8)
                                if playing {
                                    Image(systemName: "speaker.wave.2.fill")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(media.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .presentationDragIndicator(.visible)
        .task(id: retry) {
            if details == nil { await load() }
        }
        .task(id: EpisodeRequest(season: season, retry: retry)) {
            if let season { await loadEpisodes(season: season) }
        }
    }

    private func load() async {
        loading = true
        error = ""
        do {
            let loaded = try await Catalogue.details(CatalogueTitle(snapshot: media))
            guard !Task.isCancelled else { return }
            details = loaded
            if let currentSeason, loaded.seasons.contains(currentSeason) { season = currentSeason }
            else { season = loaded.seasons.first(where: { $0 > 0 }) ?? loaded.seasons.first }
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
        loading = false
    }

    private func loadEpisodes(season number: Int) async {
        guard let details else { return }
        loading = true
        error = ""
        do {
            let rows = try await Catalogue.episodes(details, season: number)
            guard !Task.isCancelled, season == number else { return }
            episodes = rows
            loadedSeason = number
        } catch {
            guard !Task.isCancelled, season == number else { return }
            self.error = error.localizedDescription
        }
        loading = false
    }
}
