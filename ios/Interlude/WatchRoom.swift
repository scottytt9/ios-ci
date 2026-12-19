import Observation
import Foundation

@MainActor
@Observable
final class WatchRoom: NSObject {
    struct Snapshot {
        let media: String
        let time: Double
        let playing: Bool
        let clock: Int64
        let title: RoomTitle?
        let source: RoomSource?
        let hold: String?
        let intent: Bool?
        let seek: Int?
    }

    struct Activity: Identifiable {
        let id = UUID()
        let author: String?
        let text: String
        let own: Bool
    }

    enum State: Equatable {
        case idle, connecting, waiting, connected, disconnected
    }

    private(set) var roomNotice = ""

    struct ReactionBurst: Identifiable, Equatable {
        let id = UUID()
        let emoji: String
        let author: String
        let own: Bool
    }

    struct ChatToast: Identifiable, Equatable {
        let id = UUID()
        let author: String
        let text: String
    }

    static let reactionEmojis = ["🔥", "😂", "😱", "😭", "❤️", "👏"]

    private(set) var friend = ""
    private(set) var activity: [Activity] = []
    private(set) var latestReaction: ReactionBurst?
    private(set) var latestChat: ChatToast?
    private(set) var suggestion: Snapshot?
    private(set) var incomingSource: RoomSourceChange?
    private var localSource: RoomSource?
    private var sourceTracker = RoomSourceTracker()
    private var linkedSourceID: String?
    private var dismissed = ""
    private var publishedMedia = ""
    var displayName = UserDefaults.standard.string(forKey: "interlude-room-name") ?? "" {
        didSet { UserDefaults.standard.set(displayName, forKey: "interlude-room-name") }
    }
    var offer: Snapshot? {
        guard connected, let value = hosts ? suggestion : snapshot, value.title != nil || value.source != nil,
              !value.media.isEmpty, value.media != linked, value.media != dismissed else { return nil }
        return value
    }
    func dismissOffer(_ media: String) { dismissed = media }

    func acknowledgeSource(_ change: RoomSourceChange, exact: Bool = true) {
        guard connected, incomingSource == change else { return }
        incomingSource = nil
        if hosts {
            if exact { localSource = change.source }
        } else {
            linkedSourceID = change.source.id
            if let snapshot, snapshot.media == change.media { playback?(snapshot) }
        }
    }

    func setLocalSource(_ source: RoomSource?) {
        localSource = source
        if hosts { incomingSource = nil }
    }

    func setLocalSourceIfMissing(_ source: RoomSource?) {
        if localSource == nil { setLocalSource(source) }
    }

    func shareSource(hash: String?, filename: String?, release: String?, url: String?) {
        let id = UUID().uuidString.lowercased()
        let raw: [String: Any] = [
            "id": id,
            "hash": hash ?? "",
            "filename": filename ?? "",
            "release": release ?? "",
            "url": url ?? "",
        ]
        guard let built = RoomSource.read(raw), url == nil || built.url != nil else {
            setLocalSource(nil)
            return
        }
        localSource = built
        guard connected, hosts || !linked.isEmpty else { return }
        incomingSource = nil
        addActivity("You switched source to \(built.displayName).")
        if hosts {
            _ = sourceTracker.record(built, media: publishedMedia)
        } else {
            linkedSourceID = built.id
            guard !hostOnly else { roomNotice = "Only the host can control playback."; return }
        send(["kind": "control", "action": "source", "media": linked, "time": 0, "source": built.dictionary])
        }
    }

    private func queueSource(_ change: RoomSourceChange) {
        guard incomingSource != change else { return }
        if !hosts {
            reportBuffer(false)
            playback?(nil)
        }
        addActivity("\(friend.isEmpty ? "Your friend" : friend) switched source to \(change.source.displayName).")
        incomingSource = change
    }

    static func clean(_ value: String, limit: Int) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return "" }
        return trimmed.utf16.count <= limit ? trimmed : ""
    }

    private func addActivity(_ text: String, author: String? = nil, own: Bool = false) {
        activity = Array(activity.suffix(39)) + [.init(author: author, text: text, own: own)]
    }

    func chat(_ value: String) -> Bool {
        let text = Self.clean(value, limit: 240)
        guard connected, !text.isEmpty else { return false }
        send(["kind": "party-chat", "text": text])
        let author = displayName.isEmpty ? (hosts ? "Host" : "You") : displayName
        addActivity(text, author: author, own: true)
        return true
    }

    @discardableResult
    func react(_ emoji: String) -> Bool {
        let clean = String(emoji.trimmingCharacters(in: .whitespacesAndNewlines).prefix(8))
        guard connected, !clean.isEmpty else { return false }
        send(["kind": "party-chat", "text": "[react:\(clean)]"])
        let author = displayName.isEmpty ? (hosts ? "Host" : "You") : displayName
        latestReaction = ReactionBurst(emoji: clean, author: author, own: true)
        return true
    }

    func suggest(_ title: RoomTitle) {
        guard connected, !hosts, snapshot?.title?.playback.id != title.playback.id,
              let bytes = try? JSONEncoder().encode(title), let object = try? JSONSerialization.jsonObject(with: bytes) else { return }
        send(["kind": "party-suggest", "media": UUID().uuidString.lowercased(), "title": object])
        addActivity("You suggested \(title.name).")
    }

    private(set) var state: State = .idle
    private(set) var code = ""
    private(set) var hosts = false
    private(set) var voiceReady = false
    private(set) var snapshot: Snapshot?
    private(set) var linked = ""
    private(set) var waitingMedia: String?
    private(set) var language: String?
    var followCaptions = false
    let audio: RoomAudio
    let hostedVoice = HostedVoice()
    var control: ((String, Double, String) -> Void)?
    var playback: ((Snapshot?) -> Void)?
    var caption: ((String) -> Void)?
    var onConnect: (() -> Void)?
    var onDisconnect: (() -> Void)?
    var onBuffer: ((String, Bool) -> Void)?

    private var lastPing: Int64 = 0
    private var bestRoundTrip: Int64 = .max
    private var clockOffset: Int64 = 0
    private var lastCaption = "off"
    private var connectionTimer: Task<Void, Never>?
    private var relaySocket: URLSessionWebSocketTask?
    private var relayReader: Task<Void, Never>?
    private var relayPing: Task<Void, Never>?
    private var hostedVoiceKey: String?
    private var hostedVoiceAttempt = 0
    private var voiceRequest: String?
    private var voiceReply: CheckedContinuation<(String, String), Error>?
    private var voiceTimeout: Task<Void, Never>?
    private static let relaySession = URLSession(configuration: .ephemeral)
    var relayed: Bool { relaySocket != nil }

    init(audio: RoomAudio) {
        self.audio = audio
        super.init()
    }

    var connected: Bool { state == .connected }

    struct VideoRequest: Identifiable {
        let id: String
        let media: String
        let name: String
        let pin: String
    }
    private(set) var requests: [VideoRequest] = []
    private(set) var pendingVideo = ""
    var approvedVideo: URL?
    private(set) var recentCode = UserDefaults.standard.string(forKey: "recent-room") ?? ""

    func askForVideo() {
        guard connected, !hosts, let snapshot else { return }
        pendingVideo = snapshot.media
        roomNotice = "Asking the host to share this video…"
        send(["kind": "ask-video", "media": snapshot.media])
    }

    func answer(_ request: VideoRequest, url: URL?) {
        guard requests.contains(where: { $0.id == request.id }) else { return }
        requests.removeAll { $0.id == request.id }
        send(["kind": "video-answer", "request": request.id, "url": url?.absoluteString ?? ""])
    }

    static func allowedVideo(_ value: String) -> URL? {
        guard value.utf8.count <= 3072, let url = TorBox.playbackURL(value),
              let host = url.host?.lowercased(), host != "api.torbox.app",
              host == "tb-cdn.st" || host.hasSuffix(".tb-cdn.st") || host.hasSuffix(".torbox.app"),
              url.port == nil || url.port == 443 else { return nil }
        return url
    }

    struct Member: Decodable, Identifiable {
        let id, name: String
        let host, buffering: Bool
    }
    private(set) var members: [Member] = []
    private(set) var locked = false
    private(set) var hostOnly = false
    private(set) var pausedBy = ""
    func manage(_ action: String, enabled: Bool = false, id: String = "") {
        guard hosts else { return }
        send(["kind":"moderate", "action":action, "enabled":enabled, "id":id])
    }
    func updateName() {
        let name = Self.clean(displayName, limit: 32)
        send(["kind":"party-profile", "name":name.isEmpty ? (hosts ? "Host" : "Friend") : name])
    }
    func checkRecent() async {
        let saved = recentCode
        guard !saved.isEmpty, let proof = UserDefaults.standard.string(forKey:"recent-proof") else { return }
        var request = URLRequest(url: URL(string:"https://192.0.2.1/room-check")!, timeoutInterval:5)
        request.httpMethod = "POST"
        request.httpBody = try? JSONEncoder().encode(["code":saved, "proof":proof])
        if let (data, _) = try? await Self.relaySession.data(for:request),
           let reply = try? JSONDecoder().decode([String:Bool].self, from:data),
           reply["active"] == false, saved == recentCode, relaySocket == nil { forgetRoom() }
    }

    private func remember() {
        recentCode = code
        UserDefaults.standard.set(code, forKey: "recent-room")
    }

    func forgetRoom() {
        recentCode = ""
        UserDefaults.standard.removeObject(forKey:"recent-proof")
        UserDefaults.standard.removeObject(forKey: "recent-room")
        TorBox.remove(account: "Room host")
    }

    func begin(invitation: String? = nil) {
        let value = invitation.map(RoomRelay.normalize)
        if let value, !RoomRelay.valid(value) { return }
        let resume = value == recentCode ? TorBox.key(account: "Room host") : nil
        close(forget: false)
        if resume == nil { TorBox.remove(account: "Room host") }
        roomNotice = ""
        code = value ?? ""
        hosts = value == nil || resume != nil
        var path = value.map { "join/" + $0 } ?? "create"
        if let resume { path += "?resume=" + resume }
        openRoom(URL(string: "wss://192.0.2.1/" + path)!)
    }

    func close(forget: Bool = true) {
        members = []; locked = false; hostOnly = false; pausedBy = ""
        if forget {
            forgetRoom()
            if let socket = relaySocket {
                relaySocket = nil
                socket.send(.string("{\"kind\":\"leave\"}")) { _ in
                    socket.cancel(with: .normalClosure, reason: nil)
                }
            }
        }
        requests.removeAll()
        pendingVideo = ""
        approvedVideo = nil
        roomNotice = ""
        leaveHostedVoice()
        hostedVoiceKey = nil
        connectionTimer?.cancel()
        relayPing?.cancel()
        relayPing = nil
        relayReader?.cancel()
        relayReader = nil
        relaySocket?.cancel(with: .normalClosure, reason: nil)
        relaySocket = nil
        voiceReady = false
        code = ""
        snapshot = nil
        friend = ""
        activity = []
        latestReaction = nil
        suggestion = nil
        incomingSource = nil
        localSource = nil
        sourceTracker = RoomSourceTracker()
        linkedSourceID = nil
        dismissed = ""
        publishedMedia = ""
        linked = ""
        waitingMedia = nil
        language = nil
        hosts = false
        lastPing = 0
        clockOffset = 0
        bestRoundTrip = .max
        state = .idle
        audio.stop(restoreVideo: !hostedVoice.isUsingAudio)
    }

    func heartbeat() {
        guard connected, !hosts, RoomInvite.uptime() - lastPing > 4_000 else { return }
        lastPing = RoomInvite.uptime()
        send(["kind": "ping", "ping": lastPing])
    }

    func publish(media: String, time: Double, playing: Bool, title: RoomTitle?, hold: String?, intent: Bool, seek: Int) {
        guard connected, hosts else { return }
        if media != publishedMedia {
            incomingSource = nil
            _ = sourceTracker.record(localSource, media: media)
            if !media.isEmpty, let title { addActivity("You opened \(title.name).") }
        }
        publishedMedia = media
        var message: [String: Any] = ["kind": "state", "media": media, "time": Int64(max(0, time) * 1000),
                                      "playing": playing, "clock": RoomInvite.uptime(), "intent": intent, "seek": seek]
        if let title, let bytes = try? JSONEncoder().encode(title), let object = try? JSONSerialization.jsonObject(with: bytes) { message["title"] = object }
        if !media.isEmpty, let localSource { message["source"] = localSource.dictionary }
        if let hold { message["hold"] = hold }
        send(message)
    }

    func request(_ action: String, time: Double = 0) {
        guard connected, !hosts, !linked.isEmpty, linked == snapshot?.media, incomingSource == nil else { return }
        guard !hostOnly else { roomNotice = "Only the host can control playback."; return }
        send(["kind": "control", "action": action, "media": linked, "time": Int64(max(0, time) * 1000)])
    }

    func link(loadedSource: RoomSource? = nil) {
        guard connected, !hosts, let snapshot, !snapshot.media.isEmpty else { return }
        if linked == snapshot.media, loadedSource == nil { return }
        linked = snapshot.media
        linkedSourceID = loadedSource?.id
        if let change = sourceTracker.change(after: linkedSourceID) {
            queueSource(change)
            return
        }
        incomingSource = nil
        playback?(snapshot)
    }

    func reportBuffer(_ waiting: Bool) {
        guard connected, !hosts, !linked.isEmpty, !waiting || incomingSource == nil else { return }
        send(["kind": "buffer", "media": linked, "waiting": waiting])
    }

    func unlink() {
        reportBuffer(false)
        linked = ""
        linkedSourceID = nil
        incomingSource = nil
    }

    func target(_ snapshot: Snapshot) -> Double {
        guard snapshot.playing, bestRoundTrip != .max else { return snapshot.time }
        return snapshot.time + min(2.5, max(0, Double(RoomInvite.uptime() + clockOffset - snapshot.clock) / 1000))
    }

    func announceCaption(_ value: String) {
        guard value != lastCaption else { return }
        lastCaption = value
        send(["kind": "subtitles", "lang": value])
    }

    private func didConnect() {
        guard !connected else { return }
        connectionTimer?.cancel()
        remember()
        roomNotice = ""
        state = .connected
        send(["kind": "subtitles", "lang": lastCaption])
        let name = Self.clean(displayName, limit: 32)
        send(["kind": "party-profile", "name": name.isEmpty ? (hosts ? "Host" : "Friend") : name])
        publishedMedia = ""
        heartbeat()
        onConnect?()
    }

    private func openRoom(_ url: URL) {
        connectionTimer?.cancel()
        relayPing?.cancel()
        relayPing = nil
        relayReader?.cancel()
        relayReader = nil
        relaySocket?.cancel(with: .normalClosure, reason: nil)
        lastPing = 0
        state = .connecting
        let socket = Self.relaySession.webSocketTask(with: url)
        socket.maximumMessageSize = 4096
        relaySocket = socket
        socket.resume()
        connectionTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            if !Task.isCancelled, self?.relaySocket === socket { socket.cancel(with: .goingAway, reason: nil) }
        }
        relayPing = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                guard !Task.isCancelled, let self, self.relaySocket === socket else { return }
                let failed: Bool = await withCheckedContinuation { continuation in
                    socket.sendPing { error in continuation.resume(returning: error != nil) }
                }
                if failed, self.relaySocket === socket {
                    socket.cancel(with: .goingAway, reason: nil)
                    return
                }
            }
        }
        relayReader = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    guard let self, relaySocket === socket else { return }
                    guard case .string(let text) = message else { continue }
                    switch text {
                    case "{\"kind\":\"host-away\"}", "{\"kind\":\"room-empty\"}":
                        disconnect()
                        state = .waiting
                        roomNotice = hosts ? "Waiting for friends…" : "Waiting for the host to return…"

                    case "{\"kind\":\"relay-ready\"}":
                        didConnect()
                    case "{\"kind\":\"relay-ended\"}":
                        forgetRoom()
                        roomNotice = "The host ended the room."
                        relayPing?.cancel()
                        relayPing = nil
                        socket.cancel(with: .normalClosure, reason: nil)
                        code = ""
                        disconnect()
                        return
                    default:
                        let data = Data(text.utf8)
                        if hosts && state == .connecting,
                           let packet = try? JSONSerialization.jsonObject(with: data) as? [String: String],
                           packet["kind"] == "room-code", let value = packet["code"], RoomRelay.valid(value) {
                            connectionTimer?.cancel()
                            UserDefaults.standard.set(packet["proof"], forKey:"recent-proof")
                            code = value
                            if let resume = packet["resume"] { try? TorBox.save(resume, account: "Room host") }
                            remember()
                            state = .waiting
                        } else if connected || state == .waiting {
                            if !receiveVoice(data) { receive(data) }
                        }
                    }
                }
            } catch {
                guard let self, relaySocket === socket else { return }
                relayPing?.cancel()
                relayPing = nil
                connectionTimer?.cancel()
                relaySocket = nil
                if state == .waiting { roomNotice = "Connection lost. Try rejoining." }
                else if state == .connecting && !hosts { roomNotice = "Couldn’t join. Check the code or ask for a new one." }
                else { roomNotice = "Connection lost. Please try again." }
                code = ""
                disconnect()
            }
        }
    }

    private func disconnect() {
        requests.removeAll()
        pendingVideo = ""
        let wasConnected = connected
        if !friend.isEmpty { addActivity("\(friend) left the room.") }
        friend = ""
        suggestion = nil
        incomingSource = nil
        dismissed = ""
        resetRemoteSources()
        leaveHostedVoice()
        if relayed { voiceReady = false }
        waitingMedia = nil
        state = .disconnected
        audio.stop(restoreVideo: !hostedVoice.isUsingAudio)
        if wasConnected { onDisconnect?() }
    }

    private func resetRemoteSources() {
        guard !hosts else { return }
        snapshot = nil
        incomingSource = nil
        sourceTracker = RoomSourceTracker()
        bestRoundTrip = .max
        clockOffset = 0
    }

    func joinHostedVoice() async throws {
        guard connected, voiceReady, let key = hostedVoiceKey, let socket = relaySocket, !hostedVoice.joined else { return }
        hostedVoiceAttempt += 1
        let ticket = hostedVoiceAttempt
        let access: (String, String) = try await withCheckedThrowingContinuation { continuation in
            finishVoiceRequest(nil)
            let request = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            voiceReply = continuation
            voiceRequest = request
            send(["kind": "voice-token-request", "request": request])
            voiceTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                if !Task.isCancelled { self?.finishVoiceRequest(nil) }
            }
        }
        guard hostedVoiceAttempt == ticket, relaySocket === socket, connected else { return }
        try await hostedVoice.join(url: access.0, token: access.1, key: key)
    }

    func leaveHostedVoice() {
        hostedVoiceAttempt += 1
        finishVoiceRequest(nil)
        hostedVoice.leave()
    }

    private func receiveVoice(_ data: Data) -> Bool {
        guard data.count <= 4096, let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let kind = message["kind"] as? String else { return false }
        if kind == "relay-features" {
            if relaySocket?.originalRequest?.url?.host == "192.0.2.1",
               let key = message["voiceKey"] as? String, key.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil {
                hostedVoiceKey = key
            }
            voiceReady = hostedVoiceKey != nil && message["voice"] as? Bool == true
            return true
        }
        guard kind == "voice-token" || kind == "voice-unavailable" else { return false }
        guard let request = voiceRequest, message["request"] as? String == request else { return true }
        if let url = message["url"] as? String,
           url == "wss://192.0.2.1" || url.range(of: "^wss://[a-z0-9-]+\\.livekit\\.cloud$", options: .regularExpression) != nil,
           let token = message["token"] as? String, token.utf8.count <= 2048 {
            finishVoiceRequest((url, token))
        } else { finishVoiceRequest(nil) }
        return true
    }

    private func finishVoiceRequest(_ access: (String, String)?) {
        let reply = voiceReply
        voiceReply = nil
        voiceRequest = nil
        voiceTimeout?.cancel()
        voiceTimeout = nil
        if let access { reply?.resume(returning: access) }
        else { reply?.resume(throwing: HostedVoice.Failure.unavailable) }
    }

    private func send(_ value: [String: Any]) {
        guard let payload = try? JSONSerialization.data(withJSONObject: value), payload.count <= 4096 else { return }
        if let relaySocket {
            relaySocket.send(.string(String(decoding: payload, as: UTF8.self))) { _ in }
            return
        }
    }

    private func receive(_ payload: Data) {
        guard payload.count <= 4096,
              let message = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let kind = message["kind"] as? String else { return }
        let media = message["media"] as? String ?? ""
        let millis = (message["time"] as? NSNumber)?.doubleValue ?? 0
        let time = min(86_400, max(0, millis.isFinite ? millis / 1000 : 0))
        switch kind {
        case "roster":
            struct Roster: Decodable { let members: [Member]; let locked, hostOnly: Bool; let pausedBy, code, proof: String }
            guard let list = try? JSONDecoder().decode(Roster.self, from:payload), RoomRelay.valid(list.code) else { return }
            members = list.members
            locked = list.locked
            hostOnly = list.hostOnly
            pausedBy = list.pausedBy
            code = list.code
            UserDefaults.standard.set(list.proof, forKey:"recent-proof")
            remember()
        case "ask-video" where hosts && connected:
            guard let id = message["request"] as? String, let pin = message["pin"] as? String,
                  let name = message["name"] as? String, requests.count < 16 else { return }
            requests.append(VideoRequest(id: id, media: media, name: name, pin: pin))
        case "video-pending" where !hosts:
            if let pin = message["pin"] as? String { roomNotice = "Waiting for approval · Tell the host your number is " + pin }
        case "video-answer" where !hosts && !media.isEmpty && media == pendingVideo && media == snapshot?.media:
            pendingVideo = ""
            approvedVideo = Self.allowedVideo(message["url"] as? String ?? "")
            roomNotice = approvedVideo == nil ? "Video not shared. You can still chat or use your own copy." : ""
        case "party-profile" where connected:
            let name = Self.clean(message["name"] as? String ?? "", limit: 32)
            guard !name.isEmpty else { return }
            if friend.isEmpty { addActivity("\(name) joined the room.") }
            friend = name
        case "party-chat" where connected:
            let text = Self.clean(message["text"] as? String ?? "", limit: 240)
            let author = message["author"] as? String ?? (friend.isEmpty ? "Friend" : friend)
            if text.hasPrefix("[react:") && text.hasSuffix("]") {
                let start = text.index(text.startIndex, offsetBy: 7)
                let end = text.index(before: text.endIndex)
                let emoji = start < end ? String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
                if !emoji.isEmpty, emoji.count <= 8 {
                    latestReaction = ReactionBurst(emoji: emoji, author: author, own: false)
                }
            } else if !text.isEmpty {
                addActivity(text, author: author)
                latestChat = ChatToast(author: author, text: text)
            }
        case "party-suggest" where connected && hosts:
            guard RoomInvite.isRoomID(media), suggestion?.media != media, let title = RoomTitle.read(message["title"]) else { return }
            suggestion = Snapshot(media: media, time: 0, playing: false, clock: 0, title: title, source: nil, hold: nil, intent: nil, seek: nil)
            addActivity("\(friend.isEmpty ? "Your friend" : friend) suggested \(title.name).")
        case "ping" where hosts:
            if let ping = message["ping"] as? Int64 {
                send(["kind": "pong", "ping": ping, "clock": RoomInvite.uptime()])
            }
        case "pong" where !hosts:
            let roundTrip = RoomInvite.uptime() - lastPing
            if let ping = message["ping"] as? Int64, ping == lastPing, let clock = message["clock"] as? Int64,
               (0..<2500).contains(roundTrip), clock >= 0, clock < Int64.max / 2,
               bestRoundTrip == .max || roundTrip <= bestRoundTrip + 150 {
                let firstSync = bestRoundTrip == .max
                let estimate = clock - lastPing - roundTrip / 2
                clockOffset = firstSync ? estimate : clockOffset + (estimate - clockOffset) / 4
                bestRoundTrip = min(bestRoundTrip, roundTrip)
                if firstSync, !linked.isEmpty, let snapshot, linked == snapshot.media, incomingSource == nil {
                    playback?(snapshot)
                }
            }
        case "state" where !hosts:
            guard media.isEmpty || RoomInvite.isRoomID(media),
                  let playing = message["playing"] as? Bool, let clock = message["clock"] as? Int64,
                  clock >= (snapshot?.clock ?? 0), clock < Int64.max / 2 else { return }
            let hold = message["hold"] as? String
            let source = media.isEmpty ? nil : RoomSource.read(message["source"])
            let previous = snapshot
            let sourceChanged = sourceTracker.record(source, media: media)
            guard source?.id == sourceTracker.source?.id else { return }
            let value = Snapshot(media: media, time: time, playing: playing, clock: clock, title: RoomTitle.read(message["title"]),
                                 source: sourceTracker.source,
                                 hold: hold == "host" || hold == "guest" ? hold : nil,
                                 intent: message["intent"] as? Bool, seek: (message["seek"] as? Int).flatMap { (0...2_147_483_647).contains($0) ? $0 : nil })
            if !linked.isEmpty, linked != media || (previous?.source != nil && value.source == nil) {
                unlink()
                dismissed = ""
                playback?(nil)
            }
            if !media.isEmpty, previous?.media != media, let title = value.title {
                addActivity("\(friend.isEmpty ? "Your friend" : friend) opened \(title.name).")
            }
            snapshot = value
            guard !linked.isEmpty, linked == media else { return }
            if sourceChanged {
                if let change = sourceTracker.change(after: linkedSourceID) { queueSource(change) }
                else { incomingSource = nil }
            }
            if incomingSource == nil { playback?(value) }
        case "buffer" where hosts:
            guard RoomInvite.isRoomID(media), media == publishedMedia, let waiting = message["waiting"] as? Bool else { return }
            if waiting && waitingMedia != media { waitingMedia = media; onBuffer?(media, true) }
            else if !waiting && waitingMedia == media { waitingMedia = nil; onBuffer?(media, false) }
        case "control" where hosts:
            if RoomInvite.isRoomID(media), media == publishedMedia, let action = message["action"] as? String {
                if action == "source", let source = RoomSource.read(message["source"]), sourceTracker.record(source, media: media),
                   let change = sourceTracker.change(after: localSource?.id) {
                    queueSource(change)
                } else if ["play", "pause", "seek"].contains(action) {
                    control?(action, time, media)
                }
            }
        case "subtitles":
            if let value = message["lang"] as? String,
               value.range(of: "^[A-Za-z0-9-]{1,32}$", options: .regularExpression) != nil {
                language = value
                if followCaptions { caption?(value) }
            }
        default: break
        }
    }

}
