import Foundation

struct RoomSource: Equatable, Sendable {
    let id: String
    let hash: String?
    let filename: String?
    let release: String?
    let url: String?

    var displayName: String { filename ?? release ?? "a new source" }

    struct File {
        let hash: String?
        let filename: String
        let release: String
        let playable: Bool
        let matchesTitle: Bool
    }

    func match(_ files: [File], attached: Bool = false, episode: Bool = false) -> Int? {
        guard hash != nil || filename != nil || release != nil else { return nil }
        let named = filename.map(Self.basename)
        let candidates = files.indices.filter { index in
            let file = files[index]
            if let hash, (file.hash?.lowercased() ?? (attached ? hash : nil)) != hash { return false }
            if let named, Self.basename(file.filename) != named { return false }
            if hash == nil, let release, file.release.caseInsensitiveCompare(release) != .orderedSame { return false }
            return named != nil || file.playable
        }
        if named != nil { return candidates.count == 1 ? candidates.first : nil }
        let titleMatches = candidates.filter { files[$0].matchesTitle }
        if !titleMatches.isEmpty { return titleMatches.count == 1 ? titleMatches.first : nil }
        return !episode && candidates.count == 1 ? candidates.first : nil
    }

    private static func basename(_ filename: String) -> String {
        filename.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last?.lowercased() ?? ""
    }

    var dictionary: [String: Any] {
        var dict: [String: Any] = ["id": id]
        if let hash { dict["hash"] = hash }
        if let filename { dict["filename"] = filename }
        if let release { dict["release"] = release }
        if let url { dict["url"] = url }
        return dict
    }

    static func clean(_ value: String, limit: Int) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return "" }
        return trimmed.utf16.count <= limit ? trimmed : ""
    }

    static func read(_ value: Any?) -> RoomSource? {
        guard let dict = value as? [String: Any],
              let rawID = dict["id"] as? String else { return nil }
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard RoomInvite.isRoomID(id) else { return nil }
        let rawHash = (dict["hash"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hash = rawHash.flatMap { $0.range(of: "^[a-f0-9]{40}$", options: .regularExpression) != nil ? $0 : nil }
        let filename = (dict["filename"] as? String).map { clean($0, limit: 260) }.flatMap { $0.isEmpty ? nil : $0 }
        let release = (dict["release"] as? String).map { clean($0, limit: 260) }.flatMap { $0.isEmpty ? nil : $0 }
        let url: String? = (dict["url"] as? String).flatMap { raw in
            let cleaned = clean(raw, limit: 1024)
            guard !cleaned.isEmpty, let parsed = TorBox.playbackURL(cleaned), let host = parsed.host?.lowercased(),
                  host != "tb-cdn.st", !host.hasSuffix(".tb-cdn.st"), host != "torbox.app", !host.hasSuffix(".torbox.app") else { return nil }
            return parsed.absoluteString
        }
        guard hash != nil || filename != nil || release != nil || url != nil else { return nil }
        return RoomSource(id: id, hash: hash, filename: filename, release: release, url: url)
    }
}

struct RoomSourceChange: Equatable {
    let media: String
    let source: RoomSource
}

struct RoomSourceTracker {
    private var media = ""
    private var seen: [String] = []
    private(set) var source: RoomSource?

    func change(after loadedSourceID: String?) -> RoomSourceChange? {
        guard let source, source.id != loadedSourceID else { return nil }
        return RoomSourceChange(media: media, source: source)
    }

    mutating func record(_ next: RoomSource?, media nextMedia: String) -> Bool {
        if media != nextMedia {
            media = nextMedia
            seen.removeAll(keepingCapacity: true)
            source = nil
        }
        guard source?.id != next?.id else { return false }
        if let next {
            guard !seen.contains(next.id) else { return false }
            if seen.count == 64 { seen.removeFirst() }
            seen.append(next.id)
        }
        source = next
        return true
    }
}
