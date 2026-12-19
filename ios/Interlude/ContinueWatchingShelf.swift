import SwiftUI

@MainActor
struct ContinueWatchingShelf: View {
    let history: HistoryStore
    let play: (HistoryEntry.Playback) -> Void
    @ScaledMetric(relativeTo: .body) private var cardWidth = 232.0
    @State private var removed: String?
    /// Finished episode id to the episode after it, looked up from the catalogue.
    @State private var upNext: [String: HistoryEntry.Playback] = [:]


    /// Up next: the episode after the last one finished, unless that show already has something to resume.
    private var nextEpisodes: [HistoryEntry.Playback] {
        let resuming = Set(history.unfinished.map(\.playback.media.key))
        return history.finishedEpisodes().compactMap { upNext[$0.id] }.filter { next in
            !resuming.contains(next.media.key) && !history.hiddenCards.contains(next.id) && !history.isWatched(next)
                && !history.entries.contains { entry in entry.id == next.id && entry.time > 0 }
        }
    }

    var body: some View {
        let entries = history.unfinished.filter { !history.hiddenCards.contains($0.id + "@" + String($0.changed)) }
        let next = nextEpisodes
        // A stack that always exists, so the lookup runs even before anything is shown.
        VStack(spacing: 0) { content(entries: entries, next: next) }
            .task(id: history.finishedEpisodes().map(\.id)) {
                for finished in history.finishedEpisodes() where upNext[finished.id] == nil {
                    guard let following = try? await Catalogue.nextEpisode(after: finished) else { continue }
                    upNext[finished.id] = following
                }
            }
    }

    @ViewBuilder
    private func content(entries: [HistoryEntry], next: [HistoryEntry.Playback]) -> some View {
        if !entries.isEmpty || !next.isEmpty || removed != nil {
            VStack(alignment: .leading, spacing: 10) {
                Text("Continue Watching").font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal)
                if let removed {
                    HStack {
                        Text("Removed from Continue Watching").font(.subheadline)
                        Spacer()
                        Button("Undo") {
                            history.hideCard(removed, hidden:false)
                            self.removed = nil
                        }.font(.subheadline.weight(.semibold))
                        Button("Dismiss", systemImage: "xmark") { self.removed = nil }
                            .labelStyle(.iconOnly)
                    }
                    .padding(.horizontal)
                }
                if !entries.isEmpty || !next.isEmpty {
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 12) {
                            ForEach(entries) { entry in
                                Button { play(entry.playback) } label: { card(entry) }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button("Resume", systemImage: "play.fill") { play(entry.playback) }
                                        Button("Mark watched", systemImage: "checkmark.circle") {
                                            history.setWatched(entry.playback, complete: true)
                                        }
                                        let media = entry.playback.media
                                        let saved = history.list.contains { $0.key == media.key }
                                        Button(saved ? "Remove from My List" : "Add to My List",
                                               systemImage: saved ? "bookmark.slash" : "bookmark") {
                                            history.toggleSaved(media)
                                        }
                                        Button("Remove from Continue Watching", systemImage: "xmark") {
                                            let key = entry.id + "@" + String(entry.changed)
                                            history.hideCard(key, hidden:true)
                                            removed = key
                                        }
                                    }
                                    .accessibilityLabel("Resume \(entry.playback.media.title)")
                                    .accessibilityValue([entry.playback.label, remaining(entry)].compactMap { $0 }.joined(separator: ", "))
                            }
                            ForEach(next, id: \.id) { playback in
                                Button { play(playback) } label: { nextCard(playback) }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button("Play", systemImage: "play.fill") { play(playback) }
                                        Button("Remove from Continue Watching", systemImage: "xmark", role: .destructive) {
                                            history.hideCard(playback.id, hidden:true)
                                            removed = playback.id
                                        }
                                    }
                                    .accessibilityLabel("Play \(playback.media.title)")
                                    .accessibilityValue(["Up next", playback.label].compactMap { $0 }.joined(separator: ", "))
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .contentMargins(.horizontal, 16, for: .scrollContent)
                    .scrollTargetBehavior(.viewAligned)
                    .scrollIndicators(.hidden)
                }
            }
        }
    }

    private func card(_ entry: HistoryEntry) -> some View {
        let media = entry.playback.media
        return VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottom) {
                CatalogueImage(media.backdrop ?? media.poster)
                LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .center, endPoint: .bottom)
                Image(systemName: "play.fill").font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(.black.opacity(0.72), in: .circle)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(12)
                GeometryReader { bounds in
                    Capsule().fill(.white.opacity(0.35))
                        .overlay(alignment: .leading) {
                            Capsule().fill(Color.accentColor)
                                .frame(width: bounds.size.width * entry.time / entry.duration)
                        }
                }.frame(height: 4).padding(.horizontal, 10).padding(.bottom, 6)
            }
            .aspectRatio(16.0 / 9, contentMode: .fit)
            .clipShape(.rect(cornerRadius: 10))
            Text(media.title).font(.headline).lineLimit(1)
            Text([entry.playback.label, remaining(entry)].compactMap { $0 }.joined(separator: " · "))
                .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
        }.frame(width: min(cardWidth, 300), alignment: .leading)
    }

    private func nextCard(_ playback: HistoryEntry.Playback) -> some View {
        let media = playback.media
        return VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottom) {
                CatalogueImage(media.backdrop ?? media.poster)
                LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .center, endPoint: .bottom)
                Image(systemName: "play.fill").font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(.black.opacity(0.72), in: .circle)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(12)
            }
            .aspectRatio(16.0 / 9, contentMode: .fit)
            .clipShape(.rect(cornerRadius: 10))
            Text(media.title).font(.headline).lineLimit(1)
            Text(["Up next", playback.label].compactMap { $0 }.joined(separator: " · "))
                .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
        }.frame(width: min(cardWidth, 300), alignment: .leading)
    }

    private func remaining(_ entry: HistoryEntry) -> String {
        let minutes = max(1.0, ((entry.duration - entry.time) / 60).rounded(.up))
        return "\(minutes.formatted(.number.precision(.fractionLength(0)))) min left"
    }
}
