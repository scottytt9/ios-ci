import Foundation

enum RoomSourceTests {
    static func run() {
        let first = "aba70290-a46b-4ebd-8fa1-f68e6be7abfc"
        let second = "e46218c4-bcdd-4891-9bc7-33bf026a8926"
        let third = "986380a2-cddf-4be2-b9a5-990f5e3fe209"
        let media = "296fd680-f5a4-40d1-8378-dc7fd895d62f"
        let nextMedia = "4b517a11-558f-4c62-ac13-c57b5c44f729"
        let hash = String(repeating: "a", count: 40)
        let otherHash = String(repeating: "b", count: 40)
        let source = RoomSource.read(["id": first, "hash": hash, "filename": "Season 1\\Show.S01E02.MKV"])!
        let updatedSource = RoomSource.read(["id": second, "hash": hash, "filename": "Show.S01E03.MKV"])!
        let sharedLink = RoomSource.read(["id": third, "url": "https://video.example.com/current.m3u8"])!

        var tracker = RoomSourceTracker()
        precondition(tracker.record(source, media: media))
        let original = tracker.change(after: nil)
        precondition(original == RoomSourceChange(media: media, source: source))
        precondition(!tracker.record(source, media: media))
        precondition(tracker.change(after: source.id) == nil)

        precondition(tracker.record(updatedSource, media: media))
        precondition(!tracker.record(source, media: media))
        precondition(tracker.change(after: source.id) == RoomSourceChange(media: media, source: updatedSource))
        precondition(tracker.change(after: source.id) != original)
        precondition(tracker.change(after: updatedSource.id) == nil)

        precondition(tracker.record(nil, media: media))
        precondition(tracker.change(after: nil) == nil)
        precondition(!tracker.record(updatedSource, media: media))
        precondition(tracker.record(sharedLink, media: nextMedia))
        precondition(tracker.change(after: updatedSource.id) == RoomSourceChange(media: nextMedia, source: sharedLink))
        precondition(sharedLink.url == "https://video.example.com/current.m3u8")
        precondition(RoomSource.read(["id": first, "url": "https://assets.tb-cdn.st/private.mp4"]) == nil)
        precondition(RoomSource.read(["id": first, "url": "https://torbox.app/private.mp4"]) == nil)

        func file(_ filename: String, hash: String?, matching: Bool = false) -> RoomSource.File {
            RoomSource.File(hash: hash, filename: filename, release: "Season 1", playable: true, matchesTitle: matching)
        }
        let differentEpisode = file("Show.S01E03.MKV", hash: hash, matching: true)
        let sameNameDifferentHash = file("Show.S01E02.MKV", hash: otherHash, matching: true)
        let exact = file("show.s01e02.mkv", hash: hash, matching: true)
        let unknownHash = file("Show.S01E02.MKV", hash: nil, matching: true)
        precondition(source.match([differentEpisode, sameNameDifferentHash, exact], episode: true) == 2)
        precondition(source.match([differentEpisode, sameNameDifferentHash], episode: true) == nil)
        precondition(source.match([differentEpisode], attached: true, episode: true) == nil)
        precondition(source.match([exact, exact], episode: true) == nil)
        precondition(source.match([unknownHash], episode: true) == nil)
        precondition(source.match([unknownHash], attached: true, episode: true) == 0)
        precondition(source.match([sameNameDifferentHash], attached: true, episode: true) == nil)
        precondition(sharedLink.match([exact]) == nil)

        let pack = RoomSource.read(["id": first, "hash": hash])!
        let unrelated = file("Show.S01E04.MKV", hash: hash)
        precondition(pack.match([unrelated], episode: true) == nil)
        precondition(pack.match([unrelated, exact], episode: true) == 1)
        precondition(pack.match([differentEpisode, exact], episode: true) == nil)
        print("Room source checks passed for duplicate announcements, late joins, shared links, and exact files.")
    }
}
