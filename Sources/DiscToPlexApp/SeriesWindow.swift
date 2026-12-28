import DiscToPlexCore
import DiscToPlexMedia
import SwiftUI

/// Film or TV series: starts with what the disc looks like.
struct DiscConfirmation: View {
    let model: AppModel
    let job: Job
    @State private var isSeries: Bool

    init(model: AppModel, job: Job) {
        self.model = model
        self.job = job
        _isSeries = State(initialValue: job.looksLikeSeries)
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("This disc is a", selection: $isSeries) {
                Text("Film").tag(false)
                Text("TV Series").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 240)
            .padding(.top, 16)
            if isSeries { SeriesConfirmation(model: model, job: job) } else { MovieConfirmation(model: model, job: job) }
        }
    }
}

/// Confirms the series, the season and which title is which episode.
struct SeriesConfirmation: View {
    let model: AppModel
    let job: Job
    @State private var query = ""
    @State private var searching = false
    @State private var error: String?
    @State private var seriesID: Int?
    @State private var season: Int?
    @State private var episodes: [TMDBEpisode] = []
    @State private var plan: EpisodePlan
    @State private var unreachable = false
    /// Until the check is through, nothing can be ripped: the choice to skip or replace comes first.
    @State private var checking = true
    @FocusState private var searchFocused: Bool

    init(model: AppModel, job: Job) {
        self.model = model
        self.job = job
        _plan = State(initialValue: EpisodePlan(titles: job.discInfo?.titles ?? []))
    }

    private var hasTMDB: Bool { job.services.seriesLookup != nil }
    private var hasAddress: Bool { job.services.tvDestination != nil }
    private var series: TMDBSeries? { (job.seriesMatches.first { $0.series.id == seriesID } ?? job.seriesMatches.first)?.series }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Which series is this?").font(.title2.bold())
                Spacer()
                Text(job.disc.volumeLabel ?? "Disc").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                TextField("Search TMDB", text: $query)
                    .textFieldStyle(.roundedBorder).focused($searchFocused).onSubmit(search).disabled(!hasTMDB)
                Button("Search", action: search).disabled(!hasTMDB || query.isEmpty || searching)
            }
            if !hasTMDB {
                Text("Add a TMDB API key in Settings → Accounts: the names of series and episodes come from there.")
                    .font(.callout).foregroundStyle(.orange)
            } else if job.seriesMatches.isEmpty {
                Text(searching ? "Searching…" : "No suggestions. Search by the name of the series.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 60)
            } else {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(job.seriesMatches.prefix(6), id: \.series.id) { match in
                            SeriesCard(series: match.series, selected: match.series.id == series?.id)
                                .onTapGesture { choose(match.series) }
                        }
                    }
                    .padding(.vertical, 2)
                }
                numbers
                table
                if unreachable { LibraryUnreachableNote() }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            if !hasAddress {
                Label("Set where TV series go in Settings → General first.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange)
            }
            HStack {
                if job.isDryRun { Label("Dry run", systemImage: "eye").foregroundStyle(.orange).font(.caption) }
                if checking, !episodes.isEmpty, hasAddress { Text("Checking your library…").font(.caption).foregroundStyle(.secondary) }
                else if !episodes.isEmpty, let problem = plan.problem(in: episodes) { Text(problem).font(.caption).foregroundStyle(.orange) }
                Spacer()
                Button("Skip Disc", role: .cancel) { model.queue.cancel(job) }.keyboardShortcut(.cancelAction)
                Button(picks.count == 1 ? "Rip 1 Episode" : "Rip \(picks.count) Episodes") {
                    if let series { model.queue.confirm(job, series: series, picks: picks) }
                }
                .keyboardShortcut(searchFocused || model.returnConfirms != job.id ? nil : .defaultAction)
                .disabled(checking || picks.isEmpty || series == nil || !hasAddress)
            }
        }
        .padding(20)
        .frame(width: 720)
        .onAppear(perform: start)
        .task(id: Choice(series: series?.id, season: season)) { await loadEpisodes() }
        .task(id: model.settings.tvDestination) { await takeUpAddress() }
        .task(id: LibraryQuestion(series: series?.id, episodes: episodes.map(\.id), address: (job.services.tvDestination as? Destination)?.settings)) { await checkLibrary() }
    }

    private struct Choice: Equatable { var series: Int?; var season: Int? }

    private struct LibraryQuestion: Equatable { var series: Int?; var episodes: [Int]; var address: AppSettings.Destination? }

    private var picks: [EpisodePick] { plan.picks(in: episodes) }

    private var numbers: some View {
        HStack(spacing: 20) {
            Picker("Season", selection: Binding(get: { season ?? 1 }, set: { season = $0 })) {
                ForEach(series?.seasons ?? [], id: \.seasonNumber) { s in
                    Text(s.seasonNumber == 0 ? "Specials" : "Season \(s.seasonNumber)").tag(s.seasonNumber)
                }
            }
            .fixedSize()
            Stepper("First episode on this disc: \(plan.first)", value: Binding(get: { plan.first }, set: { plan.setFirst($0) }), in: 0...999)
                .fixedSize()
            Spacer()
        }
    }

    private var table: some View {
        ScrollView {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                ForEach(plan.rows) { row in
                    GridRow {
                        Toggle("Rip title \(row.title.index)", isOn: Binding(get: { row.included }, set: { plan.setIncluded(row.id, $0) })).labelsHidden()
                        Text("Title \(row.title.index)").foregroundStyle(row.included ? .primary : .secondary)
                        Text(row.title.formattedDuration).monospacedDigit().foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                        if row.included {
                            Picker("Episode", selection: Binding(get: { row.number }, set: { plan.setNumber(row.id, $0) })) {
                                if !episodes.contains(where: { $0.episodeNumber == row.number }) { Text("\(row.number) · not on TMDB").tag(row.number) }
                                ForEach(episodes) { Text(label($0)).tag($0.episodeNumber) }
                            }
                            .labelsHidden().frame(width: 300)
                            if let copies = plan.inLibrary[row.number], !copies.isEmpty { choicePicker(row, copies) }
                        } else {
                            Text(note(row.role)).font(.caption).foregroundStyle(row.role == .possibleEpisode ? .orange : .secondary)
                        }
                    }
                    if row.included, let copies = plan.inLibrary[row.number], !copies.isEmpty { comparison(row, copies) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
        .frame(height: min(CGFloat(plan.rows.count) * 28 + knownHeight + 20, 340))
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }

    /// The lines about files already there.
    private var knownHeight: CGFloat {
        plan.rows.filter(\.included).reduce(0) { sum, row in
            guard let copies = plan.inLibrary[row.number], !copies.isEmpty else { return sum }
            let replaces = if case .replace = plan.choice(for: row.number) { true } else { false }
            return sum + 24 + CGFloat(copies.count) * 16 + (replaces ? 30 : 0)
        }
    }

    private func item(_ number: Int) -> LibraryItem? {
        guard let series, let episode = episodes.first(where: { $0.episodeNumber == number }) else { return nil }
        return .episode(series, episode)
    }

    private func choicePicker(_ row: EpisodePlan.Row, _ copies: [LibraryCopy]) -> some View {
        Picker("Already in your library", selection: Binding(get: { plan.choice(for: row.number) }, set: { plan.choose($0, for: row.number) })) {
            ForEach(item(row.number)?.choices(for: copies, settings: job.services.config.settings) ?? [.skip], id: \.self) { choice in
                switch choice {
                case .skip: Text("Skip, have it").tag(choice)
                case .replace: Text("Replace").tag(choice)
                case .keepBoth: Text("Keep both").tag(choice)
                }
            }
        }
        .labelsHidden().frame(width: 130)
    }

    private func comparison(_ row: EpisodePlan.Row, _ copies: [LibraryCopy]) -> some View {
        let offer = DiscOffer(kind: job.discInfo?.kind ?? job.disc.kind, title: row.title)
        return GridRow {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(copies, id: \.path) { Text("Your file: \($0.fileName) · \($0.summary)") }
                Text("This disc: \(offer.summary)." + (copies.count == 1 ? offer.verdict(against: copies[0]).map { " \($0)" } ?? "" : ""))
                if case .replace(let old) = plan.choice(for: row.number) { ReplaceNote(path: old).foregroundStyle(.orange) }
            }
            .font(.caption).foregroundStyle(.secondary)
            .padding(.leading, 28).padding(.bottom, 4)
            .gridCellColumns(5)
        }
    }

    private func label(_ e: TMDBEpisode) -> String {
        "\(e.episodeNumber) · \(e.name ?? "")" + (e.runtime.map { " (\($0) min)" } ?? "")
    }

    private func note(_ role: EpisodeFinder.Role) -> String {
        switch role {
        case .episode: return "Not ripped"
        case .possibleEpisode: return "Longer than the others: a pilot, a double episode or an extra?"
        case .playAll: return "All episodes in one"
        case .duplicate(let of): return "The same as title \(of)"
        case .extra: return "Extra"
        }
    }

    // MARK: Actions

    private func start() {
        query = job.seriesQuery.map { $0.titleWithoutTrailingNumber ?? $0.title } ?? ""
        if job.seriesMatches.isEmpty, !query.isEmpty, hasTMDB { search() } else { chooseSeason() }
        searchFocused = query.isEmpty && hasTMDB
    }

    private func search() {
        guard !query.isEmpty else { return }
        searching = true
        model.returnConfirms = job.id
        error = nil
        Task {
            do { try await model.queue.searchSeries(job, text: query) } catch { self.error = "Search failed: \(error)" }
            seriesID = nil
            searching = false
            searchFocused = false
            chooseSeason()
        }
    }

    private func choose(_ s: TMDBSeries) {
        seriesID = s.id
        searchFocused = false
        chooseSeason()
    }

    /// The label's season if the series has it, else the first real one.
    private func chooseSeason() {
        let all = (series?.seasons ?? []).map(\.seasonNumber)
        season = job.seriesQuery?.season.flatMap { all.contains($0) ? $0 : nil } ?? all.first { $0 > 0 } ?? all.first
    }

    private func loadEpisodes() async {
        episodes = []
        guard let series, let season, let lookup = job.services.seriesLookup else { return }
        do {
            let found = try await lookup.episodes(seriesID: series.id, season: season)
            guard !Task.isCancelled else { return }
            episodes = found
            error = nil
            plan.setFirst(EpisodePlan.firstGuess(disc: job.seriesQuery?.discNumber(series: series.name),
                                                 onDisc: plan.rows.filter(\.included).count, inSeason: found.count))
        } catch {
            if !Task.isCancelled { self.error = "Could not load the episodes: \(error)" }
        }
    }

    /// Which of the season's episodes are already there, and how good those files are.
    private func checkLibrary() async {
        plan.setInLibrary([:])
        unreachable = false
        checking = true
        guard hasAddress, let series, !episodes.isEmpty else { return }
        let items = episodes.map { LibraryItem.episode(series, $0) }
        let found = await job.services.libraryCopies(of: items)
        guard !Task.isCancelled else { return }
        unreachable = found == nil
        var byNumber: [Int: [LibraryCopy]] = [:]
        for (episode, item) in zip(episodes, items) { byNumber[episode.episodeNumber] = found?[item.id] }
        plan.setInLibrary(byNumber)
        checking = false
    }

    /// The address may be entered while the disc waits; the pause lets the user finish typing.
    private func takeUpAddress() async {
        let wanted = model.settings.tvDestination.isSetUp ? model.settings.tvDestination : nil
        guard wanted != nil, (job.services.tvDestination as? Destination)?.settings != wanted else { return }
        do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
        await model.queue.reloadServices(job)
    }
}

struct SeriesCard: View {
    let series: TMDBSeries
    let selected: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            AsyncImage(url: series.posterURL(width: 92)) { image in
                image.resizable().aspectRatio(2 / 3, contentMode: .fill)
            } placeholder: {
                Rectangle().fill(.quaternary).overlay(Image(systemName: "tv").foregroundStyle(.secondary))
            }
            .frame(width: 46, height: 69).clipShape(RoundedRectangle(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 2) {
                Text(series.name).font(.callout.bold()).lineLimit(2)
                Text(details).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(width: 190, alignment: .leading)
        .padding(6)
        .background(selected ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Color.accentColor : .clear, lineWidth: 2))
        .contentShape(Rectangle())
    }

    private var details: String {
        let count = (series.seasons ?? []).filter { $0.seasonNumber > 0 }.count
        return [series.year.map(String.init), count > 0 ? "\(count) season\(count == 1 ? "" : "s")" : nil].compactMap { $0 }.joined(separator: " · ")
    }
}
