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
                    TitlePicker(job: job, titles: titles, returnConfirms: model.returnConfirms == job.id) { model.queue.pickTitle(job, $0) }.id(job.id)
                default:
                    DiscConfirmation(model: model, job: job).id(job.id)   // nothing typed or picked carries over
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
    /// What the library has, by film; nil until the check is through or when it can't be reached.
    @State private var library: [String: [LibraryCopy]]?
    @State private var unreachable = false
    @State private var checking = true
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
                            PosterCard(match: match, discMinutes: discMinutes, selected: index == current,
                                       inLibrary: !(library?[LibraryItem.film(match.movie).id] ?? []).isEmpty)
                                .onTapGesture(count: 2) { if !checking, copies(of: index).isEmpty { confirm(index) } else { selection = index } }
                                .onTapGesture { selection = index; searchFocused = false }
                        }
                    }
                    .padding(.vertical, 4)
                }
                if !currentCopies.isEmpty { InLibraryBox(copies: currentCopies, offer: offer, replaced: film(current).replaceable(in: currentCopies, settings: job.services.config.settings)?.path) }
                else if unreachable { LibraryUnreachableNote() }
            }

            HStack {
                if job.isDryRun { Label("Dry run", systemImage: "eye").foregroundStyle(.orange).font(.caption) }
                if checking, !matches.isEmpty { Text("Checking your library…").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button("Skip Disc", role: .cancel) { model.queue.cancel(job) }
                    .keyboardShortcut(.cancelAction)
                // Return belongs to the search field while it has the cursor (the window
                // opens with it there), so Confirm drops its shortcut then, but stays clickable.
                // Nor does Return count in a window that opened by itself (`returnConfirms`).
                if currentCopies.isEmpty {
                    Button("Confirm") { confirm(current) }
                        .keyboardShortcut(searchFocused || model.returnConfirms != job.id ? nil : .defaultAction)
                        .disabled(matches.isEmpty || checking)
                } else {
                    // Not on Return: a film that is already there needs a deliberate click.
                    ForEach(film(current).choices(for: currentCopies, settings: job.services.config.settings).filter { $0 != .skip }, id: \.self) { choice in
                        Button(choice == .keepBoth ? "Keep Both" : "Replace") { confirm(current, existing: choice) }
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 720)
        .onAppear(perform: start)
        .task(id: matches.prefix(6).map(\.movie.id)) {
            library = nil
            unreachable = false
            checking = true
            let found = await job.services.libraryCopies(of: matches.prefix(6).map { .film($0.movie) })
            guard !Task.isCancelled else { return }
            library = found
            unreachable = found == nil
            checking = false
        }
    }

    private func film(_ index: Int) -> LibraryItem { .film(matches[index].movie) }
    private func copies(of index: Int) -> [LibraryCopy] { matches.indices.contains(index) ? library?[film(index).id] ?? [] : [] }
    private var currentCopies: [LibraryCopy] { copies(of: current) }

    /// The longest title stands for the film, whichever one is ripped in the end.
    private var offer: DiscOffer? {
        job.discInfo?.titles.max { $0.durationSeconds < $1.durationSeconds }.map { DiscOffer(kind: job.discInfo?.kind ?? job.disc.kind, title: $0) }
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
        model.returnConfirms = job.id
        searchError = nil
        Task {
            do { try await model.queue.search(job, text: query) } catch { searchError = "Search failed: \(error)" }
            selection = 0
            searching = false
            searchFocused = false
        }
    }

    private func confirm(_ index: Int, existing: ExistingChoice = .skip) {
        guard matches.indices.contains(index) else { return }
        model.queue.confirm(job, movie: matches[index].movie, existing: existing)
    }
}

/// What the library has next to what the disc offers, so the user can tell whether a new rip is worth it.
struct InLibraryBox: View {
    let copies: [LibraryCopy]
    let offer: DiscOffer?
    /// What the Replace button would remove.
    var replaced: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Already in your library", systemImage: "checkmark.circle.fill").font(.callout.bold())
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                ForEach(copies, id: \.path) { copy in
                    GridRow { Text("Your file").foregroundStyle(.secondary); Text(copy.summary) }
                    GridRow { Text(""); Text(copy.fileName).foregroundStyle(.secondary).textSelection(.enabled) }
                }
                if let offer {
                    GridRow { Text("This disc").foregroundStyle(.secondary); Text(offer.summary) }
                    if copies.count == 1, let verdict = offer.verdict(against: copies[0]) { GridRow { Text(""); Text(verdict).bold() } }
                }
            }
            .font(.callout)
            if let replaced { ReplaceNote(path: replaced).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Replace deletes something, so the window names it.
struct ReplaceNote: View {
    let path: String

    var body: some View {
        Text("Replace deletes “\((path as NSString).lastPathComponent)” once the new file is in place, and overwrites subtitle files that have the new file's name.")
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct LibraryUnreachableNote: View {
    var body: some View {
        Text("Your library can't be reached right now. It is checked again before ripping, and anything already there is skipped.")
            .font(.caption).foregroundStyle(.secondary)
    }
}

struct PosterCard: View {
    let match: TitleMatch
    let discMinutes: Int?
    let selected: Bool
    var inLibrary = false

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
            if inLibrary { Label("In your library", systemImage: "checkmark.circle.fill").font(.caption) }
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
    var returnConfirms = false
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
                .keyboardShortcut(returnConfirms ? .defaultAction : nil)
            }
        }
        .padding(20)
        .frame(width: 600)
        .onAppear { selection = titles.first?.id }
    }
}
