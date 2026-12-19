import SwiftUI
import UIKit

@MainActor
struct CataloguePage: View {
    let history: HistoryStore
    let connected: Bool
    var searchOnly = false
    let openConnections: () -> Void
    let openRoom: () -> Void
    let openFile: () -> Void
    let openLink: () -> Void
    let importProfile: () -> Void
    let play: (HistoryEntry.Playback, Bool) -> Void
    @State private var shelf: Catalogue.Shelf = .trending
    @State private var query = ""
    @State private var submittedShortQuery = ""
    @State private var genre: Int?
    @State private var genres: [CatalogueGenre] = []
    @State private var titles: [CatalogueTitle] = []
    @State private var people: [CatalogueActor] = []
    @State private var page = 1
    @State private var more = false
    @State private var error = ""
    @State private var failedRequest: Request?
    @State private var retryFirstPage = true
    @State private var busy = false
    @State private var loadedRequest: Request?
    @State private var loadID: UUID?
    @State private var loadingRequest: Request?
    @State private var requestTask: Task<Catalogue.Page, Error>?
    @State private var surprise: CatalogueTitle?
    @State private var homePicks: [Catalogue.Shelf: [CatalogueTitle]] = [:]
    @State private var failedHomeShelves: Set<Catalogue.Shelf> = []
    @State private var homeLoadID: UUID?
    @State private var recommendationCandidates: [RecommendationKind: [RecommendationProfile.Candidate]] = [:]
    @State private var recommendationKind: RecommendationKind = .movie
    @State private var recommendationGenres: [RecommendationKind: Set<Int>] = [:]
    @State private var moreRecommendationVariety = false
    @State private var visibleRecommendationCount: [RecommendationKind: Int] = [:]
    @State private var recommendationLoad: UUID?
    @State private var loadedRecommendationSignature: [[String]]?
    @State private var recentlyHidden: HistoryEntry.Playback.Media?
    @ScaledMetric(relativeTo: .subheadline) private var posterWidth = 118.0
    @State private var recentSearches: [String] = UserDefaults.standard.stringArray(forKey: "recent-searches") ?? []

    private struct Request: Equatable {
        let shelf: Catalogue.Shelf
        let query: String
        let genre: Int?
        let canFetch: Bool
    }
    private static let homeShelves: [(Catalogue.Shelf, String)] = [
        (.movies, "Popular Movies"), (.shows, "Popular TV Shows"), (.topRated, "Top Rated Movies"),
    ]
    private var recommendationProfile: RecommendationProfile {
        let _ = TraktSync.shared.ratingRevision
        return RecommendationProfile(entries: history.entries, saved: history.list, ratings: TitleRatings.all())
    }
    private var recommendationSignature: [[String]] {
        guard !searchOnly else { return [] }
        let profile = recommendationProfile
        guard profile.hasSignals else { return [] }
        return RecommendationKind.allCases.map { profile.plan(for: $0).signature }
    }

    var body: some View {
        NavigationStack {
            Group {
                if connected {
                    if searchOnly {
                        browse.searchable(text: $query, prompt: "Movies, TV shows, or actors")
                            .onChange(of: query) { _, value in
                                if !submittedShortQuery.isEmpty, normalizedQuery != submittedShortQuery { submittedShortQuery = "" }
                                if value.count > 140 { query = String(value.prefix(140)) }
                            }
                            .onSubmit(of: .search) {
                                if normalizedQuery.count == 1 { submittedShortQuery = normalizedQuery }
                                rememberSearch(normalizedQuery)
                            }
                    } else { browse }
                } else {
                    ScrollView {
                        if !searchOnly { ContinueWatchingShelf(history: history) { play($0, false) } }
                        ContentUnavailableView {
                            Label(searchOnly ? "Search the catalogue" : "What would you like to watch?", systemImage: "film.stack")
                        } description: {
                            Text(searchOnly ? "Connect TMDB to search movies, shows, and people." : "Play your own video or join friends without an account. TMDB adds the catalogue and personalised picks.")
                        } actions: {
                            VStack(spacing: 12) {
                                if !searchOnly {
                                    Menu("Open video", systemImage:"play.fill") {
                                        Button("Open file", systemImage: "folder", action: openFile)
                                        Button("Video link", systemImage: "link", action: openLink)
                                    }.buttonStyle(.borderedProminent)
                                    Button("Join or create a room", systemImage:"person.2", action:openRoom).buttonStyle(.bordered)
                                }
                                Button("Browse with TMDB", action:openConnections)
                            }
                        }
                    }
                    .navigationTitle(searchOnly ? "Search" : "Interlude")
                }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Watch Together", systemImage: "person.2.wave.2", action: openRoom)
                }
            }
            .onChange(of: connected) { _, active in
                guard !active else { return }
                requestTask?.cancel()
                requestTask = nil
                loadID = nil
                loadingRequest = nil
                loadedRequest = nil
                busy = false
                titles = []
                people = []
                homeLoadID = nil
                homePicks = [:]
                failedHomeShelves = []
                recommendationLoad = nil
                loadedRecommendationSignature = nil
                recommendationCandidates = [:]
                visibleRecommendationCount = [:]
            }
        }
    }

    private func recentMovies(_ movies: [CatalogueTitle]) -> [CatalogueTitle] {
        let today = String(Date().ISO8601Format().prefix(10))
        let cutoff = String(Date().addingTimeInterval(-90 * 86400).ISO8601Format().prefix(10))
        let recent = movies.filter {
            guard let date = $0.media.releaseDate else { return false }
            return date >= cutoff && date <= today
        }.sorted { ($0.media.releaseDate ?? "") > ($1.media.releaseDate ?? "") }
        return recent.count >= 3 ? recent : []
    }

    private var favourites: [CatalogueTitle] {
        let _ = TraktSync.shared.ratingRevision
        let saved = Set(history.list.map { $0.key })
        let watched = Set(history.entries.filter { $0.complete }.map { $0.playback.media.key })
        return TitleRatings.all().filter { ($0.tier == "A" || $0.tier == "S") && watched.contains($0.media.key) && !saved.contains($0.media.key) }
            .prefix(12).map { CatalogueTitle(snapshot: $0.media) }
    }

    private var browse: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    catalogueControls.id("catalogue-controls")
                    if !searchOnly && shelf == .recommended { allRecommendations }
                    else { catalogueSections }
                    Text("Movie and TV data by TMDB.").foregroundStyle(.secondary).font(.caption).padding(.horizontal)
                }.padding(.vertical, 10)
            }
            .onChange(of: shelf) { _, _ in scroll.scrollTo("catalogue-controls", anchor: .top) }
        }
        .background(ProfileTheme.color(history.themes.active.background))
        .navigationTitle(searchOnly ? "Search" : "Interlude")
        .navigationBarTitleDisplayMode(searchOnly ? .large : .inline)
        .task(id: shelf == .trending) { await loadHomeShelves() }
        .task(id: recommendationSignature) {
            guard !searchOnly else { return }
            await loadRecommendations()
        }
        .task(id: request.query.isEmpty ? shelf.kind : nil) {
            genres = []
            if request.query.isEmpty, let kind = shelf.kind, let loaded = try? await Catalogue.genres(kind: kind), !Task.isCancelled {
                genres = loaded
            }
        }
        .task(id: request) {
            guard shelf != .recommended, request.canFetch else { requestTask?.cancel(); return }
            guard loadedRequest != request else { return }
            await load(reset: true, debounce: !request.query.isEmpty)
        }
        .navigationDestination(isPresented: Binding(get: { surprise != nil }, set: { if !$0 { surprise = nil } })) {
            if let surprise { CatalogueDetail(item: surprise, history: history, play: play) }
        }
        .onDisappear { requestTask?.cancel() }
        .refreshable {
            if shelf == .recommended { await loadRecommendations(force: true); return }
            async let recommendations: Void = loadRecommendations(force: true)
            async let shelves: Void = loadHomeShelves(force: true)
            await load(reset: true)
            _ = await (shelves, recommendations)
        }
        .safeAreaInset(edge: .bottom) {
            if let recentlyHidden {
                HStack {
                    Text("Recommendation hidden").font(.subheadline)
                    Spacer(minLength: 4)
                    Button("Undo") {
                        history.setRecommendationHidden(recentlyHidden, hidden: false)
                        self.recentlyHidden = nil
                    }.font(.subheadline.weight(.semibold))
                    Button("Dismiss", systemImage: "xmark") { self.recentlyHidden = nil }
                        .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                }
                .padding(.horizontal)
                .background(.regularMaterial)
            }
        }
    }

    private var catalogueControls: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(visibleShelves) { item in
                    let active = item == shelf
                    Button(searchOnly && item == .trending ? "All" : item.rawValue) { shelf = item; genre = nil }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(active ? Color.accentColor : Color.primary.opacity(0.09), in: .capsule)
                        .foregroundStyle(active ? accentForeground : .primary)
                        .buttonStyle(CinemaPressStyle())
                        .accessibilityAddTraits(active ? [.isSelected] : [])
                }
            }
            .padding(.horizontal)
        }
    }

    @ViewBuilder
    private var catalogueSections: some View {
        let current = loadedRequest == request
        let displayedError = failedRequest == request ? error : ""
        let hasHomeTitles = !searchOnly && shelf == .trending && homePicks.values.contains(where: { !$0.isEmpty })
        if !searchOnly && shelf == .trending {
            if current, let feature = titles.first(where: { $0.media.backdrop != nil }) ?? titles.first {
                featured(feature)
            }
            ContinueWatchingShelf(history: history) { play($0, false) }
            posterShelf("My List", items: history.list.filter { TitleRatings.key($0) != nil }.prefix(16).map { CatalogueTitle(snapshot: $0) })
            ForEach(RecommendationKind.allCases) { kind in
                recommendationShelf(kind)
            }
            posterShelf("Rediscover favourites", items: favourites)
            if current { posterShelf("Trending now", items: Array(titles.prefix(10)), ranked: true) }
            ForEach(Self.homeShelves, id: \.0) { section in
                let items = homePicks[section.0] ?? []
                if section.0 == .movies {
                    let recent = recentMovies(items)
                    let keys = Set(recent.map { $0.id })
                    posterShelf("New releases", items: recent)
                    posterShelf(section.1, items: items.filter { !keys.contains($0.id) })
                } else {
                    posterShelf(section.1, items: items)
                }
            }
            if !failedHomeShelves.isEmpty {
                HStack {
                    Text("Some shelves couldn’t load.").font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    Button("Retry shelves") { Task { await loadHomeShelves() } }
                        .font(.subheadline.weight(.semibold))
                        .disabled(homeLoadID != nil)
                }
                .padding(.horizontal)
            }
        }

        if searchOnly && request.query.isEmpty && !recentSearches.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Recent searches").font(.headline)
                    Spacer()
                    Button("Clear") {
                        recentSearches = []
                        UserDefaults.standard.removeObject(forKey: "recent-searches")
                    }.font(.subheadline)
                }.padding(.horizontal)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(recentSearches, id: \.self) { term in
                            Button { query = term } label: {
                                Label(term, systemImage: "magnifyingglass")
                                    .font(.subheadline)
                                    .padding(.horizontal, 12).padding(.vertical, 7)
                                    .background(Color.primary.opacity(0.08), in: .capsule)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Remove recent search", systemImage: "xmark.circle") {
                                    recentSearches.removeAll { $0 == term }
                                    UserDefaults.standard.set(recentSearches, forKey: "recent-searches")
                                }
                            }
                        }
                    }.padding(.horizontal)
                }
            }
        }

        if shelf.kind != nil && request.query.isEmpty && !genres.isEmpty {
            Picker("Genre", selection: $genre) {
                Text("All genres").tag(Int?.none)
                ForEach(genres) { Text($0.name).tag(Optional($0.id)) }
            }.padding(.horizontal)
        }

        if searchOnly && current && !people.isEmpty {
            VStack(alignment: .leading, spacing: 9) {
                Text("People").font(.title3.bold()).padding(.horizontal)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(people) { person in
                            NavigationLink { ActorCredits(actor: person, history: history, play: play).onAppear { rememberSearch(query) } } label: {
                                HStack(spacing: 8) {
                                    CatalogueImage(person.photo, cornerRadius: 20).frame(width: 40, height: 40).clipShape(.circle)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(person.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                                        if let role = person.role, !role.isEmpty {
                                            Text(role).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                    }
                                }
                                .padding(.trailing, 12).padding(.leading, 4).padding(.vertical, 4)
                                .background(Color.primary.opacity(0.08), in: .capsule)
                            }.buttonStyle(.plain)
                        }
                    }.padding(.horizontal)
                }
            }
        }

        if !request.canFetch {
            Text("Enter at least two characters, or tap Search.").font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
        } else if !current && displayedError.isEmpty && !hasHomeTitles {
            if !searchOnly && shelf == .trending { HomeSkeletonView() }
            else { ProgressView().frame(maxWidth: .infinity) }
        }
        if !displayedError.isEmpty {
            if hasHomeTitles || (current && (!titles.isEmpty || !people.isEmpty)) {
                HStack {
                    Text(displayedError).font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    Button("Try again") { Task { await load(reset: retryFirstPage) } }.font(.subheadline.weight(.semibold))
                }.padding(.horizontal)
            } else {
                ContentUnavailableView {
                    Label("Catalogue unavailable", systemImage: "wifi.exclamationmark")
                } description: { Text(displayedError) } actions: {
                    Button("Try again") { Task { await load(reset: retryFirstPage) } }.buttonStyle(.bordered)
                }
            }
        }
        if current && !busy && titles.isEmpty && people.isEmpty && displayedError.isEmpty && !hasHomeTitles {
            if request.query.isEmpty { ContentUnavailableView("No titles found", systemImage: "film.stack") }
            else { ContentUnavailableView.search(text: request.query) }
        }

        if current && !titles.isEmpty && (searchOnly || shelf != .trending) {
            Text(request.query.isEmpty ? (shelf == .trending ? "Trending now" : shelf.rawValue) : "Results").font(.title2.bold()).padding(.horizontal)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 12)], alignment: .leading, spacing: 18) {
                ForEach(titles) { item in
                    poster(item)
                        .onAppear {
                            if item.id == titles.last?.id, more, !busy, displayedError.isEmpty, loadedRequest == request {
                                Task { await load(reset: false) }
                            }
                        }
                }
            }
            .padding(.horizontal)
        }
        if more && displayedError.isEmpty && current && (searchOnly || shelf != .trending) {
            if busy { ProgressView().frame(maxWidth: .infinity) }
            else { Button("Load more") { Task { await load(reset: false) } }.frame(maxWidth: .infinity) }
        }
    }

    private func loadHomeShelves(force: Bool = false) async {
        guard !searchOnly, shelf == .trending else { return }
        let wanted = Self.homeShelves.map(\.0).filter { force || homePicks[$0] == nil || failedHomeShelves.contains($0) }
        guard !wanted.isEmpty else { return }
        let ticket = UUID()
        homeLoadID = ticket
        defer { if homeLoadID == ticket { homeLoadID = nil } }
        await withTaskGroup(of: (Catalogue.Shelf, Catalogue.Page?).self) { group in
            for section in wanted {
                group.addTask { (section, try? await Catalogue.feed(shelf: section, query: "", genre: nil, page: 1)) }
            }
            for await (section, result) in group {
                guard !Task.isCancelled, homeLoadID == ticket else { return }
                if let result {
                    homePicks[section] = Array(result.titles.prefix(14))
                    failedHomeShelves.remove(section)
                } else {
                    failedHomeShelves.insert(section)
                }
            }
        }
    }

    private func loadRecommendations(force: Bool = false) async {
        guard !searchOnly else { return }
        let signature = recommendationSignature
        guard !signature.isEmpty else {
            recommendationLoad = nil
            loadedRecommendationSignature = nil
            recommendationCandidates = [:]
            return
        }
        guard force || loadedRecommendationSignature != signature else { return }
        if loadedRecommendationSignature != signature { visibleRecommendationCount = [:] }
        let ticket = UUID()
        recommendationLoad = ticket
        defer { if recommendationLoad == ticket { recommendationLoad = nil } }
        let profile = recommendationProfile
        await withTaskGroup(of: (RecommendationKind, [RecommendationProfile.Candidate]).self) { group in
            for kind in RecommendationKind.allCases {
                let plan = profile.plan(for: kind)
                group.addTask { (plan.kind, await Catalogue.recommendationCandidates(for: plan)) }
            }
            for await (kind, candidates) in group {
                guard !Task.isCancelled, recommendationLoad == ticket, recommendationSignature == signature else {
                    group.cancelAll()
                    return
                }
                // Keep the last healthy results if a refresh loses its connection.
                if !candidates.isEmpty || recommendationCandidates[kind] == nil {
                    recommendationCandidates[kind] = candidates
                }
            }
        }
        if !Task.isCancelled, recommendationLoad == ticket, recommendationSignature == signature {
            loadedRecommendationSignature = signature
        }
    }

    private func picks(for kind: RecommendationKind, limit: Int = 30, filtered: Bool = false) -> [RecommendationProfile.Pick] {
        recommendationProfile.rank(for: kind, candidates: recommendationCandidates[kind] ?? [],
            hidden: history.hiddenRecommendations, limit: limit,
            selectedGenres: filtered ? recommendationGenres[kind, default: []] : [],
            moreVariety: filtered && moreRecommendationVariety)
    }

    @ViewBuilder
    private func recommendationShelf(_ kind: RecommendationKind) -> some View {
        let picks = self.picks(for: kind, limit: 14)
        let reason = picks.compactMap { $0.reason }.first { value in
            value.hasPrefix("Because you loved ") && picks.filter { $0.reason == value }.count >= 3
        }
        let items = picks.filter { reason == nil || $0.reason != reason }
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(kind.shelfTitle).font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("See all") {
                        recommendationKind = kind
                        shelf = .recommended
                        genre = nil
                    }
                    .font(.subheadline.weight(.semibold))
                    .accessibilityLabel("See all \(kind.shelfTitle)")
                    .frame(minHeight: 44)
                }
                .padding(.horizontal)
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(items) { pick in
                            poster(CatalogueTitle(snapshot: pick.media), recommendation: true)
                                .frame(width: min(posterWidth, 180))
                        }
                    }
                    .scrollTargetLayout()
                }
                .contentMargins(.horizontal, 16, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
                .scrollIndicators(.hidden)
            }
        }
        if let reason {
            VStack(alignment: .leading, spacing: 10) {
                Text(reason).font(.title3.bold()).padding(.horizontal)
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 12) {
                        ForEach(picks.filter { $0.reason == reason }) { pick in
                            poster(CatalogueTitle(snapshot: pick.media), recommendation: true).frame(width: min(posterWidth, 180))
                        }
                    }.padding(.horizontal)
                }.scrollIndicators(.hidden)
            }
        }
    }

    private var allRecommendations: some View {
        let count = visibleRecommendationCount[recommendationKind, default: 24]
        let items = picks(for: recommendationKind, limit: count + 1, filtered: true)
        let selected = recommendationGenres[recommendationKind, default: []]
        let genres = RecommendationProfile.availableGenres(in: recommendationCandidates[recommendationKind] ?? [])
        return VStack(alignment: .leading, spacing: 14) {
            Text("Recommended for you").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Picker("Recommendation type", selection: $recommendationKind) {
                ForEach(RecommendationKind.allCases) { Text($0.name).tag($0) }
            }.pickerStyle(.segmented)
            if !genres.isEmpty || !selected.isEmpty {
                HStack {
                    Menu {
                        Button("All genres") { recommendationGenres[recommendationKind] = [] }
                        ForEach(genres) { genre in
                            Button {
                                var updated = selected
                                if updated.remove(genre.id) == nil { updated.insert(genre.id) }
                                recommendationGenres[recommendationKind] = updated
                            } label: {
                                if selected.contains(genre.id) { Label(genre.name, systemImage: "checkmark") }
                                else { Text(genre.name) }
                            }
                        }
                    } label: {
                        Label(selected.isEmpty ? "Genres" : "Genres (\(selected.count))", systemImage: "line.3.horizontal.decrease")
                    }
                    .menuActionDismissBehavior(.disabled)
                    Spacer()
                    Toggle("More variety", isOn: $moreRecommendationVariety).toggleStyle(.button)
                }
            }
            if !items.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: max(108, min(posterWidth, 155))), spacing: 12)],
                          alignment: .leading, spacing: 18) {
                    ForEach(items.prefix(count)) { pick in
                        poster(CatalogueTitle(snapshot: pick.media), reason: pick.reason, recommendation: true)
                    }
                }
                if items.count > count {
                    Button("Load more", systemImage: "arrow.down") {
                        visibleRecommendationCount[recommendationKind] = count + 24
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
            } else if recommendationLoad != nil {
                ProgressView("Finding recommendations").frame(maxWidth: .infinity)
            } else if !selected.isEmpty {
                ContentUnavailableView {
                    Label("No picks in these genres yet", systemImage: "sparkles")
                } description: {
                    EmptyView()
                } actions: {
                    Button("Clear genres") { recommendationGenres[recommendationKind] = [] }
                }
            } else if recommendationProfile.hasSignals {
                ContentUnavailableView {
                    Label("No picks to show", systemImage: "sparkles")
                } description: {
                    Text("Try refreshing for more suggestions.")
                } actions: {
                    Button("Refresh") { Task { await loadRecommendations(force: true) } }.buttonStyle(.bordered)
                }
            } else {
                ContentUnavailableView("Recommendations", systemImage: "sparkles",
                    description: Text("Watch a title or save it to My List to get picks."))
            }
        }
        .padding(.horizontal)
    }

    private var accentForeground: Color {
        ProfileTheme.luminance(history.themes.active.accent) > 0.179 ? .black : .white
    }

    private var normalizedQuery: String { query.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    private var request: Request {
        let term = normalizedQuery
        return Request(shelf: shelf, query: term, genre: genre, canFetch: connected &&
            (!searchOnly || term.count != 1 || term == submittedShortQuery))
    }

    private var visibleShelves: [Catalogue.Shelf] {
        if searchOnly { return [.trending, .movies, .shows] }
        return Catalogue.Shelf.allCases.filter { $0 != .recommended || recommendationProfile.hasSignals || shelf == .recommended }
    }

    private func featured(_ item: CatalogueTitle) -> some View {
        let progress = history.entries.first {
            $0.playback.media.key == item.id && !history.isWatched($0.playback) && $0.time > 0 && $0.duration > $0.time
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text(item.media.title).font(.largeTitle.bold()).lineLimit(3).accessibilityAddTraits(.isHeader)
            HStack(spacing: 8) {
                if let year = item.media.year, !year.isEmpty { Text(year) }
                if let rating = item.media.rating, rating > 0 {
                    Label(rating.formatted(.number.precision(.fractionLength(1))), systemImage: "star.fill")
                        .foregroundStyle(.yellow)
                }
            }.font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.88))
            if let overview = item.media.description, !overview.isEmpty {
                Text(overview).font(.footnote).foregroundStyle(.white.opacity(0.86)).lineLimit(2)
            }
            Button {
                let pool = RecommendationKind.allCases.flatMap { picks(for: $0, limit: 10) }
                if let pick = pool.randomElement() { surprise = CatalogueTitle(snapshot: pick.media) }
                else { surprise = titles.randomElement() }
            } label: { Label("Pick for me", systemImage: "shuffle") }
            .font(.subheadline.bold()).tint(.white)
            HStack(spacing: 8) {
                if item.media.kind == "movie" || progress != nil {
                    Button { play(progress?.playback ?? item.playback(), false) } label: {
                        Label(progress == nil ? "Play" : "Resume", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).foregroundStyle(accentForeground)
                }
                NavigationLink {
                    CatalogueDetail(item: item, history: history, play: play)
                } label: {
                    Label(item.media.kind == "tv" ? "Episodes" : "Details", systemImage: "info.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered).tint(.white)
            }.controlSize(.large)
        }
        .foregroundStyle(.white).padding(18)
        .frame(maxWidth: .infinity, minHeight: 300, alignment: .bottomLeading)
        .background {
            CatalogueImage(item.media.backdrop ?? item.media.poster, cornerRadius: 0)
                .overlay(LinearGradient(colors: [.clear, .black.opacity(0.42), .black.opacity(0.96)], startPoint: .top, endPoint: .bottom))
        }
        .clipShape(.rect(cornerRadius: 20))
        .contextMenu { CatalogueTitleActions(item: item, history: history, play: play) }
        .padding(.horizontal)
    }

    private func posterShelf(_ title: String, items: [CatalogueTitle], ranked: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !items.isEmpty {
                Text(title).font(.title3.bold()).padding(.horizontal).accessibilityAddTraits(.isHeader)
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            poster(item, rank: ranked ? index + 1 : nil).frame(width: ranked ? 138 : 118)
                        }
                    }.scrollTargetLayout()
                }
                .contentMargins(.horizontal, 16, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned).scrollIndicators(.hidden)
            }
        }
    }

    private func poster(_ item: CatalogueTitle, rank: Int? = nil, reason: String? = nil, recommendation: Bool = false) -> some View {
        NavigationLink {
            CatalogueDetail(item: item, history: history, play: play).onAppear { if searchOnly { rememberSearch(query) } }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                ZStack(alignment: .bottomLeading) {
                    CatalogueImage(item.media.poster ?? item.media.backdrop, cornerRadius: 10).aspectRatio(2 / 3, contentMode: .fit)
                        .padding(.leading, rank == nil ? 0 : 20)
                    if let rank {
                        Text("\(rank)")
                            .font(.system(size: 56, weight: .black, design: .rounded))
                            .foregroundStyle(ProfileTheme.readableAccent(history.themes.active.accent))
                            .shadow(color: .black.opacity(0.9), radius: 5, x: 0, y: 2)
                            .offset(x: -2, y: 10)
                    }
                }
                Text(item.media.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    .padding(.leading, rank == nil ? 0 : 20)
                if let year = item.media.year, !year.isEmpty {
                    Text(year).font(.caption).foregroundStyle(.secondary)
                        .padding(.leading, rank == nil ? 0 : 20)
                }
                if let reason { Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(CinemaPressStyle())
        .contextMenu {
            CatalogueTitleActions(item: item, history: history, play: play)
            if recommendation {
                Button("Not interested", systemImage: "eye.slash") {
                    history.setRecommendationHidden(item.media, hidden: true)
                    recentlyHidden = item.media
                }
            }
        }
    }

    private func rememberSearch(_ term: String) {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var updated = recentSearches.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }
        updated.insert(trimmed, at: 0)
        recentSearches = Array(updated.prefix(8))
        UserDefaults.standard.set(recentSearches, forKey: "recent-searches")
    }

    private func load(reset: Bool, debounce: Bool = false) async {
        let requested = request
        guard requested.canFetch, requested.shelf != .recommended,
              loadingRequest != requested || requestTask?.isCancelled == true else { return }
        if !reset && (busy || loadedRequest != requested || !more) { return }
        requestTask?.cancel()
        let ticket = UUID()
        loadID = ticket
        let index = reset ? 1 : page + 1
        if reset && loadedRequest != requested {
            titles = []; people = []; more = false; loadedRequest = nil
            if !searchOnly, requested.shelf == .trending, requested.query.isEmpty,
               let data = UserDefaults.standard.data(forKey: "home-trending"),
               let cached = try? JSONDecoder().decode([HistoryEntry.Playback.Media].self, from: data), !cached.isEmpty {
                titles = cached.map { CatalogueTitle(snapshot: $0) }
                loadedRequest = requested
            }
        }
        busy = true
        loadingRequest = requested
        error = ""
        failedRequest = nil
        let task = Task {
            if debounce { try await Task.sleep(for: .milliseconds(280)) }
            return try await Catalogue.feed(shelf: requested.shelf, query: requested.query,
                genre: requested.genre, page: index)
        }
        requestTask = task
        defer {
            if loadID == ticket {
                busy = false
                loadingRequest = nil
                requestTask = nil
            }
        }
        do {
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard !Task.isCancelled, !task.isCancelled, loadID == ticket, requested == request else { return }
            var existing = Set(reset ? [] : titles.map(\.id))
            let incoming = result.titles.filter { existing.insert($0.id).inserted }
            if reset {
                titles = incoming
                if !searchOnly, requested.shelf == .trending, requested.query.isEmpty, !incoming.isEmpty,
                   let data = try? JSONEncoder().encode(incoming.prefix(10).map { $0.media }) {
                    UserDefaults.standard.set(data, forKey: "home-trending")
                }
                people = result.people
            } else {
                titles.append(contentsOf: incoming)
                var knownPeople = Set(people.map(\.id))
                people.append(contentsOf: result.people.filter { knownPeople.insert($0.id).inserted })
            }
            page = index
            more = result.more
            loadedRequest = requested
        } catch {
            if !Task.isCancelled, !task.isCancelled, loadID == ticket, requested == request {
                self.error = error.localizedDescription
                failedRequest = requested
                retryFirstPage = reset
            }
        }
    }
}

@MainActor
struct CatalogueTitleActions: View {
    let item: CatalogueTitle
    let history: HistoryStore
    let play: (HistoryEntry.Playback, Bool) -> Void

    var body: some View {
        let progress = history.entries.first {
            $0.playback.media.key == item.id && !history.isWatched($0.playback) && $0.time > 0 && $0.duration > $0.time
        }
        let playback = item.media.kind == "movie" ? item.playback() : progress?.playback
        if let playback {
            Button(progress == nil ? "Play" : "Resume", systemImage: "play.fill") { play(playback, false) }
            Button("Watch Together", systemImage: "person.2") { play(playback, true) }
        }
        let saved = history.list.contains { $0.key == item.id }
        Button(saved ? "Remove from My List" : "Add to My List", systemImage: saved ? "bookmark.slash" : "bookmark") {
            history.toggleSaved(item.media)
        }
        let title = item.playback()
        let complete = history.isWatched(title)
        let action = item.media.kind == "tv" ? (complete ? "Mark series unwatched" : "Mark series watched")
            : (complete ? "Mark unwatched" : "Mark watched")
        if item.media.kind == "tv" {
            Menu(action) {
                Button("Confirm for entire series") { history.setWatched(title, complete: !complete) }
            }
        } else {
            Button(action, systemImage: complete ? "circle" : "checkmark.circle") { history.setWatched(title, complete: !complete) }
        }
        Button("Copy title", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.media.title }
    }
}

@MainActor
struct CatalogueDetail: View {
    let item: CatalogueTitle
    let history: HistoryStore
    let play: (HistoryEntry.Playback, Bool) -> Void
    @Environment(\.openURL) private var openURL
    @State private var details: CatalogueTitle?
    @State private var franchise: CatalogueCollection?
    @State private var season: Int?
    @State private var episodes: [CatalogueEpisode] = []
    @State private var error = ""
    @State private var episodeError = ""
    @State private var loadedSeason: Int?
    @State private var detailRetry = 0
    @State private var episodeRetry = 0
    private struct EpisodeRequest: Equatable { let season: Int?; let retry: Int }

    private var title: CatalogueTitle { details ?? item }
    private var resumeEpisode: HistoryEntry.Playback? {
        history.entries.first {
            $0.playback.media.key == title.id && $0.playback.episode != nil && !$0.complete && $0.time > 0
        }?.playback
    }
    private var primaryPlayback: HistoryEntry.Playback? {
        if title.media.kind == "movie" { return title.playback() }
        if let resumeEpisode { return resumeEpisode }
        guard let season, loadedSeason == season else { return nil }
        let selections = episodes.map { title.playback(season: season, episode: $0) }
        return selections.first { !history.isWatched($0) } ?? selections.first
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                hero
                VStack(alignment: .leading, spacing: 16) {
                    if let primary = primaryPlayback {
                        let resume = history.entries.contains { $0.id == primary.id && !$0.complete && $0.time > 0 }
                        let action = resume ? "Resume" : "Play"
                        let label = primary.episode.map { "\(action) S\($0.season) E\($0.number)" } ?? action
                        Button { play(primary, false) } label: {
                            Label(label, systemImage: "play.fill").frame(maxWidth: .infinity)
                        }.buttonStyle(.borderedProminent).controlSize(.large)
                    }
                    HStack {
                        if let primary = primaryPlayback {
                            Button { play(primary, true) } label: { Label("Together", systemImage: "person.2") }
                                .accessibilityLabel("Watch Together")
                        }
                        let saved = history.list.contains { $0.key == title.id }
                        Button { history.toggleSaved(title.media) } label: {
                            Label(saved ? "In My List" : "My List", systemImage: saved ? "checkmark" : "plus")
                        }
                        RatingMenu(media: title.media)
                        Menu {
                            watched(title.playback())
                            Button("Copy title", systemImage: "doc.on.doc") { UIPasteboard.general.string = title.media.title }
                        } label: {
                            Label("More", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                                .accessibilityLabel("More actions")
                        }
                    }.buttonStyle(.bordered).controlSize(.large)
                    if let trailer = title.trailer, let url = URL(string: "https://www.youtube.com/watch?v=\(trailer)") {
                        Button { openURL(url) } label: {
                            Label("Watch Trailer", systemImage: "play.rectangle.fill").frame(maxWidth: .infinity)
                        }.buttonStyle(.bordered).controlSize(.large)
                    }

                    if let tagline = title.tagline {
                        Text(tagline).font(.subheadline.italic())
                            .foregroundStyle(ProfileTheme.readableAccent(history.themes.active.accent))
                    }
                    if let description = title.media.description, !description.isEmpty { Text(description).font(.callout) }
                    if let director = title.director {
                        Text("\(title.media.kind == "tv" ? "Created by" : "Directed by") \(director)")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if details == nil && error.isEmpty { ProgressView().accessibilityLabel("Loading title details") }

                    if title.media.kind == "tv" && !title.seasons.isEmpty {
                        Section {
                            HStack {
                                Picker("Season", selection: $season) {
                                    ForEach(title.seasons, id: \.self) { Text($0 == 0 ? "Specials" : "Season \($0)").tag(Optional($0)) }
                                }.pickerStyle(.menu)
                                Spacer()
                                if let season, loadedSeason == season, !episodes.isEmpty {
                                    let entries = episodes.map { title.playback(season: season, episode: $0) }
                                    let complete = entries.allSatisfy(history.isWatched)
                                    Menu(complete ? "Unwatch season" : "Mark season watched") {
                                        Button("Confirm for \(entries.count) episodes") { history.setWatched(entries, complete: !complete) }
                                    }.font(.caption.weight(.semibold))
                                }
                            }
                            if !episodeError.isEmpty {
                                Text(episodeError).foregroundStyle(.secondary)
                                Button("Retry episodes") { episodeRetry += 1 }
                            }
                            if let season, loadedSeason == season {
                                if episodes.isEmpty { Text("No episodes available.").foregroundStyle(.secondary) }
                                ForEach(episodes) { episode in
                                    let playback = title.playback(season: season, episode: episode)
                                    let isDone = history.isWatched(playback)
                                    let entry = history.entries.first { $0.id == playback.id }
                                    let pct: Double = (!isDone && (entry?.duration ?? 0) > 0 && (entry?.time ?? 0) > 2)
                                        ? min(1, max(0.03, (entry?.time ?? 0) / (entry?.duration ?? 1))) : 0
                                    HStack(alignment: .top, spacing: 10) {
                                        Button { play(playback, false) } label: {
                                            HStack(alignment: .top, spacing: 11) {
                                                ZStack {
                                                    CatalogueImage(episode.still ?? title.media.backdrop, cornerRadius: 8)
                                                        .frame(width: 118, height: 66)
                                                    Image(systemName: "play.fill")
                                                        .font(.caption.bold())
                                                        .foregroundStyle(.white)
                                                        .frame(width: 30, height: 30)
                                                        .background(.black.opacity(0.66), in: Circle())
                                                    if isDone {
                                                        Image(systemName: "checkmark.circle.fill")
                                                            .foregroundStyle(Color.accentColor)
                                                            .background(Circle().fill(.black))
                                                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                                                            .padding(4)
                                                    }
                                                    if pct > 0 {
                                                        VStack {
                                                            Spacer()
                                                            GeometryReader { g in
                                                                ZStack(alignment: .leading) {
                                                                    Rectangle().fill(.white.opacity(0.3))
                                                                    Rectangle().fill(Color.accentColor).frame(width: g.size.width * pct)
                                                                }
                                                            }.frame(height: 3)
                                                        }
                                                    }
                                                }
                                                .frame(width: 118, height: 66)
                                                .clipShape(.rect(cornerRadius: 8))

                                                VStack(alignment: .leading, spacing: 4) {
                                                    HStack(spacing: 4) {
                                                        Text("\(episode.id). \(episode.name)").font(.subheadline.weight(.semibold)).lineLimit(2)
                                                        Spacer(minLength: 2)
                                                        if let mins = episode.runtime, mins > 0 {
                                                            Text("\(mins)m").font(.caption2).foregroundStyle(.secondary)
                                                        }
                                                    }
                                                    if !episode.overview.isEmpty {
                                                        Text(episode.overview).lineLimit(2).font(.caption).foregroundStyle(.secondary)
                                                    }
                                                }
                                            }.contentShape(Rectangle())
                                        }
                                        .buttonStyle(CinemaPressStyle())
                                        .contextMenu {
                                            Button(pct > 0 ? "Resume episode" : "Play episode", systemImage: "play.fill") { play(playback, false) }
                                            Button("Watch Together", systemImage: "person.2") { play(playback, true) }
                                            watched(playback)
                                            Button("Copy episode name", systemImage: "doc.on.doc") { UIPasteboard.general.string = episode.name }
                                        }
                                        Menu {
                                            Button("Watch Together", systemImage: "person.2") { play(playback, true) }
                                            watched(playback)
                                        } label: {
                                            Image(systemName: "ellipsis").frame(width: 32, height: 40)
                                                .accessibilityLabel("Actions for \(episode.name)")
                                        }
                                    }
                                    Divider()
                                }
                            } else if episodeError.isEmpty {
                                ProgressView().accessibilityLabel("Loading episodes")
                            }
                        } header: {
                            Text("Episodes").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                        }
                    }

                    if !title.cast.isEmpty {
                        Section {
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 12) {
                                    ForEach(title.cast) { person in
                                        NavigationLink { ActorCredits(actor: person, history: history, play: play) } label: {
                                            VStack(alignment: .center, spacing: 5) {
                                                CatalogueImage(person.photo, cornerRadius: 34).frame(width: 68, height: 68).clipShape(.circle)
                                                Text(person.name).font(.caption.weight(.semibold)).multilineTextAlignment(.center).lineLimit(2)
                                                if let role = person.role { Text(role).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                                            }.frame(width: 82)
                                        }
                                        .buttonStyle(.plain)
                                        .contextMenu {
                                            Button("Copy name", systemImage: "doc.on.doc") { UIPasteboard.general.string = person.name }
                                        }
                                    }
                                }
                            }
                        } header: { Text("Cast").font(.title3.bold()) }
                    }

                    if let franchise, franchise.parts.count > 1 {
                        Section {
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 12) {
                                    ForEach(franchise.parts) { part in
                                        NavigationLink { CatalogueDetail(item: part, history: history, play: play) } label: {
                                            VStack(alignment: .leading, spacing: 4) {
                                                CatalogueImage(part.media.poster, cornerRadius: 9)
                                                    .frame(width: 110, height: 162)
                                                Text(part.media.title).font(.caption.weight(.semibold)).lineLimit(2)
                                                if let year = part.media.year, !year.isEmpty {
                                                    Text(year).font(.caption2).foregroundStyle(.secondary)
                                                }
                                            }.frame(width: 110, alignment: .leading)
                                        }
                                        .buttonStyle(CinemaPressStyle())
                                        .contextMenu { CatalogueTitleActions(item: part, history: history, play: play) }
                                    }
                                }
                            }
                        } header: { Text("Part of \(franchise.name)").font(.title3.bold()) }
                    }

                    if !title.related.isEmpty {
                        Section {
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 12) {
                                    ForEach(title.related) { other in
                                        NavigationLink { CatalogueDetail(item: other, history: history, play: play) } label: {
                                            VStack(alignment: .leading, spacing: 4) {
                                                CatalogueImage(other.media.poster, cornerRadius: 9)
                                                    .frame(width: 110, height: 162)
                                                Text(other.media.title).font(.caption.weight(.semibold)).lineLimit(2)
                                            }.frame(width: 110, alignment: .leading)
                                        }
                                        .buttonStyle(.plain)
                                        .contextMenu { CatalogueTitleActions(item: other, history: history, play: play) }
                                    }
                                }
                            }
                        } header: { Text("More Like This").font(.title3.bold()) }
                    }

                    if !error.isEmpty {
                        Text(error).foregroundStyle(.secondary)
                        Button("Retry title details") { detailRetry += 1 }
                    }
                }.padding(.horizontal).padding(.bottom, 24)
            }
        }
        .background(ProfileTheme.color(history.themes.active.background))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: detailRetry) {
            guard details == nil else { return }
            guard TorBox.key(account: Catalogue.account) != nil else {
                details = item
                return
            }
            error = ""
            do {
                let full = try await Catalogue.details(item)
                guard !Task.isCancelled else { return }
                details = full
                if let resumed = resumeEpisode?.episode?.season, full.seasons.contains(resumed) { season = resumed }
                else { season = full.seasons.first { $0 > 0 } ?? full.seasons.first }
                if let cid = full.collectionID, let loaded = try? await Catalogue.collection(id: cid), !Task.isCancelled {
                    franchise = loaded
                }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .task(id: EpisodeRequest(season: season, retry: episodeRetry)) {
            episodeError = ""
            guard let season, loadedSeason != season else { return }
            do {
                let loaded = try await Catalogue.episodes(title, season: season)
                if !Task.isCancelled, self.season == season { episodes = loaded; loadedSeason = season }
            } catch { if !Task.isCancelled, self.season == season { episodeError = error.localizedDescription } }
        }
    }

    private var hero: some View {
        let bg = ProfileTheme.color(history.themes.active.background)
        return ZStack(alignment: .bottomLeading) {
            CatalogueImage(title.media.backdrop ?? title.media.poster, cornerRadius: 0)
            LinearGradient(colors: [.clear, .black.opacity(0.45), bg], startPoint: .top, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 6) {
                StudioLogoView(address: title.logo, fallback: title.media.title, maxHeight: 82)
                Text([title.media.year, title.media.runtimeLabel, title.media.genres?.prefix(3).joined(separator: " · ")]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.subheadline).foregroundStyle(.secondary)
                if let rating = title.media.rating, rating > 0 {
                    Label(rating.formatted(.number.precision(.fractionLength(1))), systemImage: "star.fill")
                        .font(.caption.weight(.semibold)).foregroundStyle(.yellow)
                }
            }.padding(.horizontal, 18).padding(.bottom, 14)
        }.frame(height: 360)
    }

    @ViewBuilder private func watched(_ playback: HistoryEntry.Playback) -> some View {
        let complete = history.isWatched(playback)
        if playback.media.kind == "tv" && playback.episode == nil {
            Menu(complete ? "Mark series unwatched" : "Mark series watched") {
                Button("Confirm for entire series") { history.setWatched(playback, complete: !complete) }
            }
        } else {
            Button(complete ? "Mark unwatched" : "Mark watched") { history.setWatched(playback, complete: !complete) }
        }
    }
}

@MainActor
private struct ActorCredits: View {
    let actor: CatalogueActor
    let history: HistoryStore
    let play: (HistoryEntry.Playback, Bool) -> Void
    @State private var person: CataloguePerson?
    @State private var kind = "all"
    @State private var expandedBio = false
    @State private var error = ""

    var body: some View {
        let bg = ProfileTheme.color(history.themes.active.background)
        let topBackdrop = person?.titles.compactMap(\.media.backdrop).first ?? actor.photo
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                ZStack(alignment: .bottomLeading) {
                    CatalogueImage(topBackdrop, cornerRadius: 0)
                        .blur(radius: 14)
                        .opacity(0.45)
                    LinearGradient(colors: [.clear, .black.opacity(0.55), bg], startPoint: .top, endPoint: .bottom)
                    HStack(alignment: .bottom, spacing: 14) {
                        CatalogueImage(actor.photo, cornerRadius: 44)
                            .frame(width: 88, height: 88)
                            .clipShape(.circle)
                            .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 1.5))
                            .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(actor.name).font(.title.bold())
                            if let role = actor.role, !role.isEmpty {
                                Text(role).font(.subheadline.weight(.medium))
                                    .foregroundStyle(ProfileTheme.readableAccent(history.themes.active.accent))
                            }
                        }
                    }
                    .padding(.horizontal, 18).padding(.bottom, 14)
                }
                .frame(height: 220)

                VStack(alignment: .leading, spacing: 16) {
                    if let person {
                        if !person.biography.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(person.biography)
                                    .font(.callout).foregroundStyle(.secondary)
                                    .lineLimit(expandedBio ? nil : 4)
                                Button(expandedBio ? "Show less" : "Read more") { expandedBio.toggle() }
                                    .font(.caption.weight(.semibold))
                            }
                        }

                        let knownFor = Array(person.titles.sorted { ($0.media.rating ?? 0) > ($1.media.rating ?? 0) }.prefix(8))
                        if knownFor.count >= 3 {
                            Text("Known For").font(.title3.bold())
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 12) {
                                    ForEach(knownFor) { item in
                                        NavigationLink { CatalogueDetail(item: item, history: history, play: play) } label: {
                                            VStack(alignment: .leading, spacing: 4) {
                                                CatalogueImage(item.media.poster, cornerRadius: 9).frame(width: 108, height: 160)
                                                Text(item.media.title).font(.caption.weight(.semibold)).lineLimit(1)
                                            }.frame(width: 108, alignment: .leading)
                                        }
                                        .buttonStyle(CinemaPressStyle())
                                        .contextMenu { CatalogueTitleActions(item: item, history: history, play: play) }
                                    }
                                }
                            }
                        }

                        Picker("Credits", selection: $kind) {
                            Text("All").tag("all"); Text("Movies").tag("movie"); Text("TV Shows").tag("tv")
                        }.pickerStyle(.segmented)

                        let titles = person.titles.filter { kind == "all" || $0.media.kind == kind }
                        if titles.isEmpty {
                            Text("No titles found.").foregroundStyle(.secondary)
                        } else {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 12)], alignment: .leading, spacing: 16) {
                                ForEach(titles) { item in
                                    NavigationLink { CatalogueDetail(item: item, history: history, play: play) } label: {
                                        VStack(alignment: .leading, spacing: 5) {
                                            CatalogueImage(item.media.poster, cornerRadius: 10).aspectRatio(2 / 3, contentMode: .fit)
                                            Text(item.media.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                            if let year = item.media.year, !year.isEmpty {
                                                Text(year).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }.frame(maxWidth: .infinity, alignment: .leading)
                                    }.buttonStyle(CinemaPressStyle())
                                    .contextMenu { CatalogueTitleActions(item: item, history: history, play: play) }
                                }
                            }
                        }
                    } else if !error.isEmpty {
                        Text(error).foregroundStyle(.orange)
                    } else {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal).padding(.bottom, 24)
            }
        }
        .background(bg)
        .navigationTitle(actor.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            do { person = try await Catalogue.person(actor) }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

@MainActor
private struct HomeSkeletonView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            ShimmerBox(cornerRadius: 20)
                .frame(height: 360)
                .padding(.horizontal)
            ForEach(0..<2, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 10) {
                    ShimmerBox(cornerRadius: 6).frame(width: 150, height: 18).padding(.horizontal)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(0..<5, id: \.self) { _ in
                                VStack(alignment: .leading, spacing: 6) {
                                    ShimmerBox(cornerRadius: 10).frame(width: 118, height: 176)
                                    ShimmerBox(cornerRadius: 4).frame(width: 96, height: 12)
                                }
                            }
                        }.padding(.horizontal)
                    }
                }
            }
        }
    }
}
