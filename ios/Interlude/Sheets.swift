import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
struct RoomPage: View {
    @Bindable var room: WatchRoom
    @ObservedObject var audio: RoomAudio
    let playback: Playback
    var openTitle: (WatchRoom.Snapshot) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var code = ""
    @State private var draft = ""
    @State private var joining = false
    @State private var copied = false
    @FocusState private var enteringCode: Bool
    @AppStorage("interlude-friend-volume") private var friendVolume = 1.0
    @State private var working = false
    @State private var error = ""

    var body: some View {
        Form {
                if room.state == .idle || room.state == .disconnected {
                    Section {
                        VStack(spacing: 18) {
                            Image(systemName: "person.2.fill").font(.largeTitle).foregroundStyle(Color.accentColor)
                            if !joining, RoomRelay.valid(room.recentCode) {
                                Button("Rejoin " + room.recentCode) { room.begin(invitation: room.recentCode) }.buttonStyle(.borderedProminent)
                                Button("Forget this room") { room.forgetRoom() }.buttonStyle(.borderless)
                            }
                            if joining {
                                Text("Enter room code").font(.title2.bold())
                                TextField("ABCD", text: $code)
                                    .font(.system(size: 36, weight: .bold, design: .monospaced))
                                    .tracking(8).multilineTextAlignment(.center)
                                    .keyboardType(.asciiCapable).textInputAutocapitalization(.characters)
                                    .autocorrectionDisabled().focused($enteringCode)
                                    .padding(.vertical, 12).background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                                    .accessibilityLabel("Four-character room code")
                                    .onChange(of: code) { _, value in code = String(RoomRelay.normalize(value).prefix(4)) }
                                    .submitLabel(.join).onSubmit { join() }
                                    .onAppear { enteringCode = true }
                                Button { join() } label: { Text("Join room").frame(maxWidth: .infinity) }
                                    .buttonStyle(.borderedProminent).disabled(!RoomRelay.valid(code))
                                Button("Back") { joining = false; code = ""; room.close() }.buttonStyle(.borderless)
                            } else {
                                Text("Watch with friends").font(.title2.bold())
                                Text("Play, pause and chat in sync.").foregroundStyle(.secondary)
                                Button { copied = false; room.begin() } label: {
                                    Label("Create room", systemImage: "plus").frame(maxWidth: .infinity)
                                }.buttonStyle(.borderedProminent)
                                Button { joining = true } label: {
                                    Text("Join room").frame(maxWidth: .infinity)
                                }.buttonStyle(.bordered)
                            }
                            if room.state == .disconnected {
                                Text(room.roomNotice).font(.footnote).foregroundStyle(.secondary)
                            }
                        }.frame(maxWidth: .infinity).multilineTextAlignment(.center).controlSize(.large).padding(.vertical, 18)
                    }
                } else if room.state == .connecting {
                    Section { ProgressView(room.hosts ? "Creating room…" : "Joining room…").frame(maxWidth: .infinity) }
                } else if room.state == .waiting {
                    Section {
                        VStack(spacing: 18) {
                            Text("Your room code").font(.headline)
                            Text(room.code).font(.system(size: 50, weight: .bold, design: .monospaced))
                                .tracking(8).textSelection(.enabled).minimumScaleFactor(0.6).lineLimit(1)
                            Text(room.hosts ? "Waiting for friends…" : "Waiting for the host to return…").foregroundStyle(.secondary)
                            HStack {
                                ShareLink(item: room.code) { Label("Share", systemImage: "square.and.arrow.up") }
                                    .buttonStyle(.borderedProminent)
                                Button {
                                    UIPasteboard.general.string = room.code
                                    copied = true
                                } label: { Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") }
                                    .buttonStyle(.bordered)
                            }.controlSize(.large)
                            Text("Friends can reuse this code while the room is open.").font(.footnote).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity).padding(.vertical, 18)
                    }
                }
                if room.connected {
                    if let request = room.requests.first {
                        Section("Share this video?") {
                            Text(request.name + " wants to watch " + playback.title + ". Confirm their number is " + request.pin + ".")
                            if playback.shareableVideo(for: request.media) != nil {
                                Text("They’ll get a direct playback link. It may keep working after they leave. Your TorBox key stays here.").font(.footnote)
                                Button("Share video") { room.answer(request, url: playback.shareableVideo(for: request.media)) }
                                    .buttonStyle(.borderedProminent)
                            } else { Text("This video has no shareable TorBox link.") }
                            Button("Deny", role: .destructive) { room.answer(request, url: nil) }
                        }
                    }
                    Section {
                        ShareLink(item: room.code) { Label("Room " + room.code + " · Invite friends", systemImage: "square.and.arrow.up") }
                        if !room.roomNotice.isEmpty { Text(room.roomNotice).font(.footnote) }
                    }
                    voiceSection
                    if !room.friend.isEmpty { activityFeed }
                    if room.hosts, let share = room.offer, let title = share.title {
                        Section { Button("Watch \(title.name) together") { room.dismissOffer(share.media); openTitle(share) } }
                    }
                    if !room.hosts, room.linked.isEmpty, let share = room.snapshot, share.title != nil || share.source != nil {
                        Section { Button(share.title.map { "Open \($0.name)" } ?? "Open shared video") { openTitle(share) } }
                    }
                    if !room.hosts, playback.hasVideo, let snapshot = room.snapshot, snapshot.source == nil,
                       !snapshot.media.isEmpty, room.linked.isEmpty {
                        Section { Button("Sync this video") { room.link(); dismiss() } }
                    }
                    Section {
                        Toggle("Follow friend’s subtitle language", isOn: $room.followCaptions)
                            .onChange(of: room.followCaptions) { _, follow in
                                if follow { playback.useSubtitleDefaults() }
                                else { playback.restoreCaptions() }
                            }
                    }
                }
                if room.state != .idle && room.state != .disconnected {
                    Section { Button(room.hosts ? "End room" : "Leave room", role: .destructive) { room.close(); joining = false; code = ""; error = "" } }
                }
                if !error.isEmpty { Section { Text(error).foregroundStyle(.orange) } }
        }
        .navigationTitle("Watch Together")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { applyVoiceVolume(friendVolume) }
        .onChange(of: room.connected) { _, connected in
            if connected { joining = false; code = ""; error = "" }
        }
        .onChange(of: friendVolume) { _, value in applyVoiceVolume(value) }
    }

    private var voiceSection: some View {
        let joined = room.relayed ? room.hostedVoice.joined : audio.listening
        let microphone = room.relayed ? room.hostedVoice.microphone : audio.microphone
        return Section("Voice chat") {
            if room.voiceReady {
                if joined {
                    LabeledContent("Microphone", value: microphone ? "On" : "Muted")
                    Button(microphone ? "Mute microphone" : "Turn on microphone",
                           systemImage: microphone ? "mic.slash" : "mic") {
                        if room.relayed {
                            run { try await room.hostedVoice.setMicrophone(!microphone) }
                        } else if microphone {
                            audio.muteMicrophone()
                        } else {
                            run { await audio.enableMicrophone { scenePhase != .background && room.connected && room.voiceReady && audio.listening } }
                        }
                    }.disabled(working || room.hostedVoice.changingMicrophone)
                    Slider(value: $friendVolume, in: 0...1, step: 0.05) {
                        Text("Friend’s volume")
                    }.accessibilityValue(Text(friendVolume.formatted(.percent.precision(.fractionLength(0)))))
                    HStack {
                        LabeledContent("Output", value: audio.output)
                        AudioRoutePicker().frame(width: 44, height: 44)
                    }
                    if !audio.input.isEmpty, microphone { LabeledContent("Input", value: audio.input) }
                    Button("Leave voice", systemImage: "phone.down") {
                        if room.relayed { room.leaveHostedVoice() } else { audio.stop() }
                    }
                } else {
                    Button("Join voice", systemImage: "headphones") {
                        if room.relayed { run { try await room.joinHostedVoice() } } else { audio.listen() }
                    }.disabled(working)
                    Text("You’ll join with your microphone muted.").font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                Text(room.relayed ? "Voice is unavailable in this room. Playback sync is connected." : "Connecting voice chat…")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !audio.notice.isEmpty { Text(audio.notice).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    private func applyVoiceVolume(_ value: Double) {
        let volume = min(1, max(0, value))
        audio.voiceVolume = volume
        room.hostedVoice.volume = volume
    }

    private var activityFeed: some View {
        Section("Room with \(room.friend)") {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(room.activity) { item in
                            VStack(alignment: item.own ? .trailing : .leading, spacing: 3) {
                                if let author = item.author { Text(author).font(.caption.bold()).foregroundStyle(.secondary) }
                                Text(item.text).font(item.author == nil ? .footnote : .body)
                            }
                            .padding(item.author == nil ? 2 : 8)
                            .background(item.author == nil ? Color.clear : Color.accentColor.opacity(item.own ? 0.18 : 0.09),
                                        in: .rect(cornerRadius: 10))
                            .frame(maxWidth: .infinity, alignment: item.author == nil ? .center : item.own ? .trailing : .leading)
                            .id(item.id)
                        }
                    }
                }
                .frame(height: 156)
                .onAppear { if let id = room.activity.last?.id { proxy.scrollTo(id, anchor: .bottom) } }
                .onChange(of: room.activity.last?.id) { _, id in if let id { proxy.scrollTo(id, anchor: .bottom) } }
            }
            HStack(spacing: 6) {
                ForEach(WatchRoom.reactionEmojis, id: \.self) { emoji in
                    Button(emoji) { room.react(emoji) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            HStack {
                TextField("Message", text: $draft).submitLabel(.send).onSubmit(sendMessage)
                Button("Send", action: sendMessage).buttonStyle(.borderedProminent)
                    .disabled(WatchRoom.clean(draft, limit: 240).isEmpty)
            }
        }
    }

    private func sendMessage() {
        if room.chat(draft) { draft = "" }
    }

    private func join() {
        guard RoomRelay.valid(code) else { return }
        enteringCode = false
        room.begin(invitation: code)
    }

    private func run(_ operation: @escaping () async throws -> Void) {
        guard !working else { return }
        working = true
        error = ""
        Task {
            defer { working = false }
            do { try await operation() }
            catch { self.error = error.localizedDescription }
        }
    }
}

@MainActor
struct TorBoxLibrary: View {
    let store: HistoryStore
    @ObservedObject var connections: PlaybackConnections
    let resume: HistoryEntry.Playback?
    let sourcePicker: Bool
    var modal = false
    var roomSourceHint: String? = nil
    var openConnections: () -> Void = {}
    var select: (SourceVideo, URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var videos: [SourceVideo] = []
    @State private var enteredKey = ""
    @State private var working = false
    @State private var operationTask: Task<Void, Never>?
    @State private var message = ""
    @State private var showAll = false
    @State private var refreshing = false
    @State private var refreshID = UUID()
    @State private var query = ""

    private var matches: [SourceVideo] { resume.map { selection in videos.filter { $0.matches(selection) } } ?? [] }

    var body: some View {
        let matching = matches
        let pool = resume == nil || showAll || matching.isEmpty ? videos : matching
        let filtered = query.isEmpty ? pool : pool.filter {
            $0.title.localizedCaseInsensitiveContains(query) || $0.collection.localizedCaseInsensitiveContains(query)
        }
        NavigationStack {
            List {
                if let roomSourceHint { Text(roomSourceHint).foregroundStyle(.secondary) }
                if connections.connected.contains(.torbox) {
                    if let resume { Text("Choose the video for \(resume.label ?? resume.media.title).").foregroundStyle(.secondary) }
                    if let resume, resume.media.kind == "movie" || resume.episode != nil {
                        NavigationLink("Find torrents") { TorrentSourceList(selection: resume, play: select) }
                    }
                    if working || refreshing { ProgressView() }
                    if !working && !refreshing && message.isEmpty && videos.isEmpty {
                        Text("No ready videos in your TorBox library.").foregroundStyle(.secondary)
                    }
                    if resume != nil && !videos.isEmpty {
                        if matching.isEmpty { Text("No clear match. Choose the correct cut from your library.").foregroundStyle(.secondary) }
                        else { Toggle("Show all videos", isOn: $showAll) }
                    }
                    if !query.isEmpty && filtered.isEmpty { ContentUnavailableView.search(text: query) }
                    ForEach(filtered) { item in
                        let meta = SourceSelection.parseMeta(item.title)
                        HStack {
                            Button {
                                openDownload(item)
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(meta.cleanTitle).font(.headline).lineLimit(2)
                                    if !meta.badges.isEmpty {
                                        Text(meta.badges.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                                    }
                                    if !item.collection.isEmpty { Text(item.collection).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(sourcePicker ? "Use this source" : "Play", systemImage: "play.fill") { openDownload(item) }
                                let saved = store.list.contains { $0.key == item.id }
                                Button(saved ? "Remove from My List" : "Add to My List",
                                       systemImage: saved ? "bookmark.slash" : "bookmark") {
                                    store.toggleSaved(item.playback.media)
                                }
                                Button("Copy filename", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.title }
                            }
                            let saved = store.list.contains(where: { $0.key == item.id })
                            Button { store.toggleSaved(item.playback.media) } label: { Image(systemName: saved ? "bookmark.fill" : "bookmark") }
                                .buttonStyle(.borderless).accessibilityLabel(saved ? "Remove from My List" : "Save to My List")
                        }
                    }
                } else if sourcePicker {
                    Text("Interlude plays titles and downloads from your TorBox account. Connect it once and you'll continue from here. Your key stays on this phone.")
                        .foregroundStyle(.secondary)
                    SecureField("TorBox API key", text: $enteredKey).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Connect TorBox") {
                        perform {
                            try await connections.connect(.torbox, input: enteredKey)
                            enteredKey = ""
                        }
                    }.disabled(enteredKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } else {
                    Text("Connect TorBox to browse your ready downloads.").foregroundStyle(.secondary)
                    Button("Open Connections", action: openConnections)
                }
                if !message.isEmpty { Text(message).foregroundStyle(.orange) }
            }
            .disabled(working)
            .navigationTitle(sourcePicker ? "Playback sources" : "Downloads")
            .searchable(text: $query, prompt: "Filter files")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if sourcePicker || modal { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            }
            .task(id: connections.revisions[.torbox, default: 0]) {
                await refresh()
            }
            .refreshable { await refresh() }
        }
        .onDisappear { operationTask?.cancel() }
    }

    private func refresh() async {
        let ticket = UUID()
        refreshID = ticket
        guard let key = TorBox.key() else { videos = []; message = ""; refreshing = false; return }
        refreshing = true
        defer { if refreshID == ticket { refreshing = false } }
        do {
            let files = try await TorBox.library(key: key)
            guard !Task.isCancelled, refreshID == ticket else { return }
            let profile = QualityProfile.current
            videos = files.map { (video: $0, score: SourceSelection.rank($0.title, profile: profile)) }
                .sorted { $0.score > $1.score }.map { $0.video }
            message = ""
        } catch {
            if !Task.isCancelled, refreshID == ticket { message = error.localizedDescription }
        }
    }

    private func perform(_ operation: @escaping () async throws -> Void) {
        guard !working else { return }
        working = true
        message = ""
        operationTask = Task {
            defer { working = false }
            do { try await operation() }
            catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }

    private func openDownload(_ item: SourceVideo) {
        perform {
            let url = try await TorBox.url(for: item)
            try Task.checkCancellation()
            select(item, url)
        }
    }
}

@MainActor
struct HistoryPage: View {
    let store: HistoryStore
    let play: (HistoryEntry.Playback, Bool) -> Void
    let downloads: () -> Void
    var openFile: (() -> Void)? = nil
    var openLink: (() -> Void)? = nil
    private enum ViewMode: String, CaseIterable { case saved = "My List", history = "History" }
    @State private var mode = ViewMode.saved
    @State private var importing = false
    @State private var exporting = false
    @State private var message = ""
    @State private var removed: HistoryEntry?

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ContinueWatchingShelf(history: store) { play($0, false) }
                    HStack(spacing: 10) {
                        Picker("Library view", selection: $mode) {
                            ForEach(ViewMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }.pickerStyle(.segmented)
                        Button("Downloads", systemImage: "tray.full", action: downloads)
                            .labelStyle(.iconOnly).buttonStyle(.bordered)
                    }.padding(.horizontal)
                    if let removed {
                        HStack {
                            Text("Removed from history").font(.subheadline)
                            Spacer()
                            Button("Undo") {
                                store.restore(removed)
                                self.removed = nil
                            }.font(.subheadline.weight(.semibold))
                            Button("Dismiss", systemImage: "xmark") { self.removed = nil }.labelStyle(.iconOnly)
                        }.padding(.horizontal)
                    }
                    if mode == .saved { savedGrid }
                    else { historyList }
                    if !message.isEmpty { Text(message).font(.footnote).foregroundStyle(.secondary).padding(.horizontal) }
                }.padding(.vertical)
            }
            .navigationTitle("Library")
            .background(ProfileTheme.color(store.themes.active.background))
            .toolbar {
                Menu {
                    Button("Downloads", systemImage: "tray.full", action: downloads)
                    if let openFile { Button("Open from Files", systemImage: "folder", action: openFile) }
                    if let openLink { Button("Open video link", systemImage: "link", action: openLink) }
                    Divider()
                    Button("Import history", systemImage: "square.and.arrow.down") { importing = true }
                    Button("Export history", systemImage: "square.and.arrow.up") { exporting = true }
                } label: { Label("Library options", systemImage: "ellipsis.circle") }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json], onCompletion: importHistory)
        .fileExporter(isPresented: $exporting, document: store.document, contentType: .json, defaultFilename: "interlude-history.json") { result in
            switch result {
            case .success: message = "Watch history exported."
            case .failure: message = "Couldn’t export watch history."
            }
        }
    }

    private var savedGrid: some View {
        Group {
            if store.list.isEmpty {
                ContentUnavailableView("Your list is empty", systemImage: "bookmark", description: Text("Save a title from its details page."))
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 12)], alignment: .leading, spacing: 18) {
                    ForEach(store.list, id: \.key) { item in
                        if item.id != nil && item.provider != "tvmaze" && (item.kind == "movie" || item.kind == "tv") {
                            NavigationLink {
                                CatalogueDetail(item: CatalogueTitle(snapshot: item), history: store, play: play)
                            } label: { poster(item) }
                            .buttonStyle(.plain)
                            .contextMenu {
                                CatalogueTitleActions(item: CatalogueTitle(snapshot: item), history: store, play: play)
                            }
                        } else {
                            Button { play(.init(id: item.key, media: item, label: nil, episode: nil), false) } label: { poster(item) }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("Remove from My List", systemImage: "bookmark.slash", role: .destructive) { store.toggleSaved(item) }
                                    Button("Copy title", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.title }
                                }
                        }
                    }
                }
            }
        }.padding(.horizontal)
    }

    private func poster(_ item: HistoryEntry.Playback.Media) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            CatalogueImage(item.poster).aspectRatio(2.0 / 3, contentMode: .fit)
            Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var historyList: some View {
        Group {
            if store.entries.isEmpty {
                ContentUnavailableView("No watch history", systemImage: "clock")
            } else {
                ForEach(store.entries) { entry in
                    let pct: Double = (!entry.complete && entry.duration > 0 && entry.time > 2)
                        ? min(1, max(0.03, entry.time / entry.duration)) : 0
                    HStack(spacing: 12) {
                        Button { play(entry.playback, false) } label: {
                            HStack(spacing: 12) {
                                ZStack(alignment: .bottom) {
                                    CatalogueImage(entry.playback.media.backdrop ?? entry.playback.media.poster, cornerRadius: 8)
                                        .frame(width: 92, height: 54)
                                    if pct > 0 {
                                        GeometryReader { g in
                                            ZStack(alignment: .leading) {
                                                Rectangle().fill(.white.opacity(0.3))
                                                Rectangle().fill(Color.accentColor).frame(width: g.size.width * pct)
                                            }
                                        }.frame(height: 3)
                                    }
                                }
                                .frame(width: 92, height: 54)
                                .clipShape(.rect(cornerRadius: 8))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(entry.playback.media.title).font(.headline).lineLimit(1)
                                    Text(entry.playback.label ?? (entry.complete ? "Watched" : "In progress"))
                                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu { historyActions(entry) }
                        Menu {
                            historyActions(entry)
                        } label: { Label("History actions", systemImage: "ellipsis.circle").labelStyle(.iconOnly).frame(width: 40, height: 44) }
                    }.padding(.horizontal)
                }
            }
        }
    }

    @ViewBuilder
    private func historyActions(_ entry: HistoryEntry) -> some View {
        let complete = store.isWatched(entry.playback)
        Button(complete ? "Play again" : "Resume", systemImage: "play.fill") { play(entry.playback, false) }
        Button(complete ? "Mark unwatched" : "Mark watched", systemImage: complete ? "circle" : "checkmark.circle") {
            store.setWatched(entry.playback, complete: !complete)
        }
        Button("Copy title", systemImage: "doc.on.doc") { UIPasteboard.general.string = entry.playback.media.title }
        Button("Remove from history", systemImage: "trash", role: .destructive) {
            store.remove(entry)
            removed = entry
        }
    }

    private func importHistory(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= 8 * 1024 * 1024 else { throw LibraryError.history }
                let data = try Data(contentsOf: url)
                let file = try JSONDecoder().decode(HistoryFile.self, from: data)
                guard file.isValid else { throw LibraryError.history }
                store.merge(file)
                message = "Watch history imported."
            } catch { message = "Choose a watch-history JSON file exported by Interlude." }
        case .failure: message = "Couldn’t open this watch-history file."
        }
    }
}
