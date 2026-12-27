import DiscToPlexCore
import DiscToPlexMedia
import SwiftUI

/// Confirms the film for `JobQueue.confirming`. Enter takes the highlighted
/// suggestion (the best match unless the user picks another).
struct TitleWindow: View {
    let model: AppModel
    var close: () -> Void = {}

    var body: some View {
        Group {
            if let job = model.queue.confirming {
                switch job.state {
                case .needsTitlePick(let titles):
                    TitlePicker(job: job, titles: titles) { model.queue.pickTitle(job, $0) }.id(job.id)
                default:
                    MovieConfirmation(model: model, job: job).id(job.id)   // nothing typed or picked carries over
                }
            } else {
                ContentUnavailableView("Nothing to confirm", systemImage: "checkmark.circle",
                                       description: Text("Insert a disc and its title appears here."))
                    .frame(width: 520, height: 300)
            }
        }
        .onChange(of: model.queue.confirming == nil) { _, none in
            if none { close() }
        }
    }
}

struct MovieConfirmation: View {
    let model: AppModel
    let job: Job
    @State private var selection: Int?
    @State private var query = ""
    @State private var searching = false
    @State private var searchError: String?
    @FocusState private var searchFocused: Bool

    private var matches: [TitleMatch] { job.matches }
    private var hasTMDB: Bool { job.services.lookup != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Which film is this?").font(.title2.bold())
                Spacer()
                Text(discSummary).font(.callout).foregroundStyle(.secondary)
            }

            HStack {
                TextField("Search TMDB", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFocused)
                    .onSubmit(search)
                    .disabled(!hasTMDB)
                Button("Search", action: search).disabled(!hasTMDB || query.isEmpty || searching)
            }
            if let searchError { Text(searchError).font(.caption).foregroundStyle(.red) }

            if !hasTMDB {
                ContentUnavailableView("No TMDB key", systemImage: "key",
                                       description: Text("Add a TMDB API key in Settings → Accounts. Plex naming needs the TMDB id."))
            } else if matches.isEmpty {
                ContentUnavailableView(searching ? "Searching…" : "No suggestions", systemImage: "magnifyingglass",
                                       description: Text("Search by title, optionally with the year."))
            } else {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(Array(matches.prefix(6).enumerated()), id: \.element.movie.id) { index, match in
                            PosterCard(match: match, discMinutes: discMinutes, selected: index == current)
                                .onTapGesture(count: 2) { confirm(index) }
                                .onTapGesture { selection = index; searchFocused = false }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            HStack {
                if job.isDryRun { Label("Dry run", systemImage: "eye").foregroundStyle(.orange).font(.caption) }
                Spacer()
                Button("Skip Disc", role: .cancel) { model.queue.cancel(job) }
                    .keyboardShortcut(.cancelAction)
                // Return belongs to the search field while it has the cursor (the window
                // opens with it there), so Confirm drops its shortcut then, but stays clickable.
                Button("Confirm") { confirm(current) }
                    .keyboardShortcut(searchFocused ? nil : .defaultAction)
                    .disabled(matches.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 720)
        .onAppear(perform: start)
    }

    /// A meaningless label leaves the box empty and ready to type in.
    private func start() {
        query = initialQuery
        searchFocused = query.isEmpty && hasTMDB
    }

    /// The cleaned-up disc label ("SAMPLE_FILM_2019" → "Sample Film 2019"), as identification used it.
    private var initialQuery: String {
        let year = Calendar.current.component(.year, from: Date())
        guard let q = LabelCleaner.query(volumeLabel: job.disc.volumeLabel ?? job.discInfo?.volumeLabel,
                                         discName: job.discInfo?.name, currentYear: year) else { return "" }
        return q.yearHint.map { "\(q.title) \($0)" } ?? q.title
    }

    private var current: Int { min(selection ?? 0, max(matches.count - 1, 0)) }

    private var discMinutes: Int? { job.discInfo?.titles.map(\.durationSeconds).max().map { $0 / 60 } }

    private var discSummary: String {
        let label = job.disc.volumeLabel ?? "Disc"
        return discMinutes.map { "\(label) · longest title \($0) min" } ?? label
    }

    private func search() {
        guard !query.isEmpty else { return }
        searching = true
        searchError = nil
        Task {
            do { try await model.queue.search(job, text: query) } catch { searchError = "Search failed: \(error)" }
            selection = 0
            searching = false
            searchFocused = false
        }
    }

    private func confirm(_ index: Int) {
        guard matches.indices.contains(index) else { return }
        model.queue.confirm(job, movie: matches[index].movie)
    }
}

struct PosterCard: View {
    let match: TitleMatch
    let discMinutes: Int?
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            AsyncImage(url: match.movie.posterURL(width: 185)) { image in
                image.resizable().aspectRatio(2 / 3, contentMode: .fill)
            } placeholder: {
                Rectangle().fill(.quaternary).overlay(Image(systemName: "film").font(.largeTitle).foregroundStyle(.secondary))
            }
            .frame(width: 120, height: 180)
            .clipShape(RoundedRectangle(cornerRadius: 6))

            Text(match.movie.title).font(.callout.bold()).lineLimit(2)
            Text(details).font(.caption).foregroundStyle(runtimeFits ? Color.secondary : Color.orange)
        }
        .frame(width: 120)
        .padding(6)
        .background(selected ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Color.accentColor : .clear, lineWidth: 2))
        .contentShape(Rectangle())
    }

    private var details: String {
        [match.movie.year.map(String.init), match.movie.runtime.map { "\($0) min" }].compactMap { $0 }.joined(separator: " · ")
    }

    /// Orange when TMDB's runtime is far from the disc's longest title.
    private var runtimeFits: Bool {
        guard let delta = match.runtimeDeltaMinutes else { return true }
        return abs(delta) <= 5
    }
}

struct TitlePicker: View {
    let job: Job
    let titles: [DiscTitle]
    let pick: (DiscTitle) -> Void
    @State private var selection: DiscTitle.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Several titles could be the film").font(.title2.bold())
            Text("Discs like this one hide the real film among similar playlists. The first is the best guess"
                 + (job.movie?.runtime.map { " (TMDB runtime \($0) min)" } ?? "") + ".")
                .foregroundStyle(.secondary)
            Table(titles, selection: $selection) {
                TableColumn("Title") { Text("\($0.index)") }.width(50)
                TableColumn("Length") { Text($0.formattedDuration) }.width(80)
                TableColumn("Chapters") { Text("\($0.chapterCount)") }.width(70)
                TableColumn("Size") { Text(ByteCountFormatter.string(fromByteCount: $0.sizeBytes, countStyle: .file)) }
                TableColumn("Source") { Text($0.sourceFile ?? "") }
            }
            .frame(height: 200)
            HStack {
                Spacer()
                Button("Rip This Title") {
                    if let t = titles.first(where: { $0.id == (selection ?? titles.first?.id) }) { pick(t) }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 600)
        .onAppear { selection = titles.first?.id }
    }
}
