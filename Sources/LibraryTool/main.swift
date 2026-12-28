import DiscToPlexCore
import DiscToPlexMedia
import Foundation

// disc-to-plex-library: moves a flat film library into Plex's folder per film, and gives
// the episodes of a TV library the names Disc to Plex uses.
//
//   plan  [--tv] [--out FILE]        write the plan (nothing is moved)
//   apply FILE [--limit N] [--live]  move the rows marked "move"; dry run without --live
//   undo  LOG [--live]               put the files from an apply's undo log back
//
// It uses the Disc to Plex app's settings (share, Plex server, library) and its
// Keychain sign-in. It never deletes or overwrites anything.

let usage = """
    Usage:
      disc-to-plex-library plan [--tv] [--out FILE]
      disc-to-plex-library apply FILE [--limit N] [--live]
      disc-to-plex-library undo LOG [--live]

    --tv plans the TV library instead of the films; a plan remembers which one it is for.
    Without --live nothing is moved: you see what would happen.
    """

struct Failure: Error, CustomStringConvertible { var description: String }

func option(_ name: String, in args: [String]) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

/// The library folder as the Mac sees it and as the Plex server sees it, plus the Plex target.
func library(tv: Bool) async throws -> (mac: URL, server: String, plex: PlexTarget) {
    let settings = SettingsStore().load()
    guard let plex = PlexTarget.from(settings.plex, tv: tv, secrets: KeychainSecretStore()) else {
        throw Failure(description: "Plex isn't set up: sign in and pick a \(tv ? "TV" : "film") library in Disc to Plex → Settings → Plex.")
    }
    let destination = tv ? settings.tvDestination : settings.destination
    guard destination.isSetUp else { throw Failure(description: "Set where the library is in Disc to Plex → Settings → General.") }
    var mac = try await Destination(destination).root()
    let moviesFolder = destination.moviesFolder.trimmingCharacters(in: .whitespaces)
    if !moviesFolder.isEmpty { mac = mac.appending(path: PlexNaming.sanitize(moviesFolder)) }

    let client = PlexClient(clientIdentifier: plex.clientIdentifier)
    let sections = try await client.sections(server: plex.serverURL, token: plex.token)
    guard let section = sections.first(where: { $0.id == plex.sectionID }) else {
        throw Failure(description: "The Plex library chosen in Settings (section \(plex.sectionID)) isn't on the server any more.")
    }
    let name = destination.libraryFolderName ?? ""
    let matches = section.locations.filter { location in
        var l = location
        while l.count > 1 && (l.hasSuffix("/") || l.hasSuffix("\\")) { l.removeLast() }
        let last = l.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        return last.caseInsensitiveCompare(name) == .orderedSame
    }
    guard matches.count == 1, let server = matches.first else {
        throw Failure(description: "Can't tell which of the library's folders (\(section.locations.joined(separator: ", "))) is \(mac.path) on this Mac.")
    }
    return (mac, server, plex)
}

func plan(_ args: [String]) async throws {
    if args.contains("--tv") { return try await planSeries(args) }
    let lib = try await library(tv: false)
    let client = PlexClient(clientIdentifier: lib.plex.clientIdentifier)
    print("Reading the library from Plex…")
    let films = try await client.films(server: lib.plex.serverURL, token: lib.plex.token, sectionID: lib.plex.sectionID)
    let entries = try FileManager.default.contentsOfDirectory(at: lib.mac, includingPropertiesForKeys: [.isDirectoryKey])
    let folders = entries.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }.map(\.lastPathComponent)
    let files = entries.map(\.lastPathComponent).filter { !folders.contains($0) }
    let runtimes = await lengthFacts(for: films, serverFolder: lib.server)
    let rows = LibraryMigration.plan(films: films, serverFolder: lib.server, files: files, folders: folders, runtimes: runtimes)
    try write(rows, series: false, args: args, summary: "\(films.count) films in Plex, \(files.count) files and \(folders.count) folders in \(lib.mac.path).")
}

func planSeries(_ args: [String]) async throws {
    guard let credential = (try? KeychainSecretStore().get(.tmdbCredential)) ?? nil, !credential.isEmpty else {
        throw Failure(description: "Series need TMDB for the episodes' names: enter a key in Disc to Plex → Settings → Accounts.")
    }
    let lib = try await library(tv: true)
    print("Reading the library from Plex…")
    let episodes = try await PlexClient(clientIdentifier: lib.plex.clientIdentifier)
        .episodes(server: lib.plex.serverURL, token: lib.plex.token, sectionID: lib.plex.sectionID)
    // Hidden files, and the server's own folders ("@eaDir", "#recycle"), aren't the library's.
    let fm = FileManager.default
    let files = try fm.subpathsOfDirectory(atPath: lib.mac.path).filter { path in
        var folder: ObjCBool = false
        return !path.split(separator: "/").contains { $0.hasPrefix(".") || $0.hasPrefix("@") || $0.hasPrefix("#") }
            && fm.fileExists(atPath: lib.mac.appending(path: path).path, isDirectory: &folder) && !folder.boolValue
    }
    let sizes = Dictionary(uniqueKeysWithValues: files.map { file in
        (file, ((try? fm.attributesOfItem(atPath: lib.mac.appending(path: file).path))?[.size] as? Int64) ?? 0)
    })
    print("Reading the episodes' names from TMDB…")
    let facts = await SeriesMigration.facts(for: episodes, serverFolder: lib.server, files: files, tmdb: TMDBClient(credential: credential))
    let rows = SeriesMigration.plan(episodes: episodes, facts: facts, serverFolder: lib.server, files: files, sizes: sizes)
    try write(rows, series: true, args: args, summary: "\(episodes.count) episodes in Plex, \(files.count) files in \(lib.mac.path).")
    for file in SeriesMigration.unlisted(files, episodes: episodes, serverFolder: lib.server) { print("Not in Plex (yet): \(file)") }
}

func write(_ rows: [MigrationRow], series: Bool, args: [String], summary: String) throws {
    let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate, .withTime])
    let out = URL(filePath: option("--out", in: args) ?? "library-plan-\(series ? "tv-" : "")\(stamp).tsv")
    guard !FileManager.default.fileExists(atPath: out.path) else { throw Failure(description: "\(out.path) already exists.") }
    try MigrationFile.encode(rows, series: series).write(to: out, atomically: true, encoding: .utf8)

    let counts = Dictionary(grouping: rows, by: \.status).mapValues(\.count)
    print("""
        \(summary)
        move: \(counts[.move] ?? 0)   review: \(counts[.review] ?? 0)   skip: \(counts[.skip] ?? 0)
        Plan written to \(out.path). Nothing was moved.
        """)
}

/// TMDB running times for the loose films Plex has matched, plus same-titled films
/// where the file's length doesn't fit, so the plan can hold back wrong matches.
/// Without a TMDB key the check is skipped (and says so).
func lengthFacts(for films: [PlexFilm], serverFolder: String) async -> [Int: RuntimeFacts] {
    guard let credential = (try? KeychainSecretStore().get(.tmdbCredential)) ?? nil, !credential.isEmpty else {
        print("No TMDB key in Disc to Plex → Settings → Accounts: lengths aren't checked against TMDB.")
        return [:]
    }
    let tmdb = TMDBClient(credential: credential)
    var root = serverFolder
    while root.count > 1 && (root.hasSuffix("/") || root.hasSuffix("\\")) { root.removeLast() }
    // Only loose files are planned; one file per film is enough for a length.
    let loose: [(film: PlexFilm, id: Int, minutes: Int, file: String)] = films.compactMap { film in
        guard let id = film.tmdbID, let minutes = film.minutes, let path = film.versions.first?.first else { return nil }
        let parent = (path as NSString).deletingLastPathComponent
        guard parent == root else { return nil }
        return (film, id, minutes, (path as NSString).lastPathComponent)
    }
    print("Checking \(loose.count) films' lengths against TMDB…")
    var facts: [Int: RuntimeFacts] = [:]
    var failures = 0
    // A few at a time: TMDB allows about 40 requests a second.
    for batch in stride(from: 0, to: loose.count, by: 8).map({ Array(loose[$0..<min($0 + 8, loose.count)]) }) {
        await withTaskGroup(of: (Int, RuntimeFacts?).self) { group in
            for item in batch {
                group.addTask {
                    guard let runtime = try? await tmdb.details(id: item.id).runtime, runtime > 0 else { return (item.id, nil) }
                    var sameTitle: [TMDBMovie] = []
                    if LengthCheck.needsNamesakes(fileMinutes: item.minutes, runtime: runtime) {
                        let fileTitle = LibraryMigration.comparable((item.file as NSString).deletingPathExtension, isFileName: true)
                        var found: [TMDBMovie] = []
                        for query in Set([fileTitle, item.film.title]) where !query.isEmpty {
                            found += (try? await tmdb.search(title: query, year: nil)) ?? []
                        }
                        var seen = Set<Int>()
                        let namesakes = LengthCheck.namesakes(found, fileName: item.file, plexTitle: item.film.title, matchedID: item.id)
                            .filter { seen.insert($0.id).inserted }
                        for movie in namesakes.prefix(6) {
                            sameTitle.append((try? await tmdb.details(id: movie.id)) ?? movie)
                        }
                    }
                    return (item.id, RuntimeFacts(runtime: runtime, sameTitle: sameTitle))
                }
            }
            for await (id, result) in group {
                if let result { facts[id] = result } else { failures += 1 }
            }
        }
    }
    if failures > 0 { print("\(failures) films' running times couldn't be read from TMDB; their lengths aren't checked.") }
    return facts
}

func apply(_ args: [String]) async throws {
    guard let file = args.dropFirst().first, !file.hasPrefix("--") else { throw Failure(description: usage) }
    let live = args.contains("--live")
    let limit = option("--limit", in: args).flatMap(Int.init)
    let text = try String(contentsOfFile: file, encoding: .utf8)
    let rows = try MigrationFile.decode(text).filter { $0.status == .move }
    let lib = try await library(tv: MigrationFile.isForSeries(text))
    let fm = FileManager.default
    let performer: ActionPerformer = live ? LivePerformer(removableRoots: []) : DryRunPerformer()

    let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate, .withTime])
    let undoURL = URL(filePath: file).deletingPathExtension().appendingPathExtension("undo-\(stamp).tsv")
    var undo: FileHandle?
    if live {
        fm.createFile(atPath: undoURL.path, contents: nil)
        undo = try FileHandle(forWritingTo: undoURL)
    }
    defer { try? undo?.close() }

    var moved = 0, done = 0, failed: [String] = []
    for row in rows {
        if let limit, moved >= limit { break }
        let from = lib.mac.appending(path: row.source)
        let to = lib.mac.appending(path: row.target)
        if !fm.fileExists(atPath: from.path) {
            if fm.fileExists(atPath: to.path) { done += 1 } else { failed.append("\(row.source): not found") }
            continue
        }
        do {
            if !fm.fileExists(atPath: to.deletingLastPathComponent().path) {
                try await performer.perform(.createDirectory(to.deletingLastPathComponent()))
            }
            try await performer.perform(.move(from: from, to: to))
            try undo?.write(contentsOf: Data(MigrationUndoLog.line(from: row.source, to: row.target).utf8))
            moved += 1
            print("\(live ? "moved" : "would move")  \(row.source)  →  \(row.target)")
        } catch {
            failed.append("\(row.source): \(error)")
        }
    }
    try await finish(moved: moved, live: live, lib: lib, performer: performer)
    if done > 0 { print("\(done) already moved earlier.") }
    if live && moved > 0 { print("Undo log: \(undoURL.path)") }
    if live && moved == 0 { try? fm.removeItem(at: undoURL) }   // our own empty file
    for f in failed { print("FAILED  \(f)") }
}

func undoMoves(_ args: [String]) async throws {
    guard let file = args.dropFirst().first, !file.hasPrefix("--") else { throw Failure(description: usage) }
    let live = args.contains("--live")
    let moves = MigrationUndoLog.decode(try String(contentsOfFile: file, encoding: .utf8))
    let lib = try await library(tv: MigrationUndoLog.isForSeries(moves))
    let performer: ActionPerformer = live ? LivePerformer(removableRoots: []) : DryRunPerformer()
    var moved = 0, failed: [String] = []
    for move in moves.reversed() {
        do {
            let old = lib.mac.appending(path: move.from).deletingLastPathComponent()     // may have been tidied away since
            if !FileManager.default.fileExists(atPath: old.path) { try await performer.perform(.createDirectory(old)) }
            try await performer.perform(.move(from: lib.mac.appending(path: move.to), to: lib.mac.appending(path: move.from)))
            moved += 1
            print("\(live ? "moved back" : "would move back")  \(move.to)  →  \(move.from)")
        } catch {
            failed.append("\(move.to): \(error)")
        }
    }
    try await finish(moved: moved, live: live, lib: lib, performer: performer)
    if live && moved > 0 { print("The empty folders are left in place; remove them in Finder if you like.") }
    for f in failed { print("FAILED  \(f)") }
}

/// Summary, then one scan of the whole library so Plex sees the new paths.
func finish(moved: Int, live: Bool, lib: (mac: URL, server: String, plex: PlexTarget), performer: ActionPerformer) async throws {
    print(live ? "\(moved) files moved." : "\(moved) files would be moved. Dry run: nothing changed. Add --live to do it.")
    guard moved > 0 else { return }
    let client = PlexClient(clientIdentifier: lib.plex.clientIdentifier)
    let scan = client.scanRequest(server: lib.plex.serverURL, token: lib.plex.token, sectionID: lib.plex.sectionID, path: nil)
    do {
        try await performer.perform(.http(scan))
        print(live ? "Plex is scanning the library." : "Would ask Plex to scan the library.")
    } catch {
        print("Plex scan failed (\(error)); start one in Plex.")
    }
}

let args = Array(CommandLine.arguments.dropFirst())
do {
    switch args.first {
    case "plan": try await plan(args)
    case "apply": try await apply(args)
    case "undo": try await undoMoves(args)
    default: print(usage); exit(args.isEmpty ? 0 : 2)
    }
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
