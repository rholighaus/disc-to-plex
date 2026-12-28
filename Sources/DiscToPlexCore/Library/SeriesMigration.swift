import Foundation

/// An episode as the Plex server lists it, with what Plex knows about its series.
public struct PlexEpisode: Sendable, Equatable {
    public var series: String
    /// TMDB ID of the series, when Plex has matched it.
    public var seriesID: Int?
    public var season: Int
    public var number: Int
    /// One entry per version; each lists its parts' paths as the server sees them.
    public var versions: [[String]]
    /// Length of the first version's file, in minutes, when Plex knows it.
    public var minutes: Int?

    public init(series: String, seriesID: Int?, season: Int, number: Int, versions: [[String]], minutes: Int? = nil) {
        self.series = series
        self.seriesID = seriesID
        self.season = season
        self.number = number
        self.versions = versions
        self.minutes = minutes
    }
}

/// What TMDB says about the series on the share.
public struct SeriesFacts: Sendable, Equatable {
    /// By TMDB ID.
    public var series: [Int: TMDBSeries] = [:]
    /// By TMDB ID, then in episode order.
    public var episodes: [Int: [TMDBEpisode]] = [:]
    /// Series found by a folder's name, for files Plex has no match for. Only suggestions.
    public var guesses: [String: Int] = [:]
    public init() {}
}

/// Plans giving the episodes of a TV library the names the app uses
/// (`Series (Year) {tmdb-ID}/Season 01/Series (Year) - s01e01 - Name.ext`), using Plex's
/// matches. As with films, a row is only `move` when nothing about it is doubtful.
public enum SeriesMigration {
    /// TMDB's episode lengths are rough, often the broadcast slot with its adverts.
    static let tooShort = 0.65, tooLong = 1.5

    /// - Parameters:
    ///   - serverFolder: the library folder as the server sees it (e.g. "/TV").
    ///   - files: paths of all files on the share, relative to the library folder.
    ///   - sizes: their sizes in bytes, to notice one episode saved under several numbers.
    public static func plan(episodes: [PlexEpisode], facts: SeriesFacts, serverFolder: String, files: [String],
                            sizes: [String: Int64] = [:]) -> [MigrationRow] {
        let known = sizes.map { (file: $0.key.precomposedStringWithCanonicalMapping, size: $0.value) }.filter { LibraryMatch.isVideo(name($0.file)) }
        let bySize = Dictionary(grouping: known, by: \.size).mapValues { $0.map(\.file) }
        let sameSize = bySize.filter { $0.key > 0 && $0.value.count > 1 }.values
        let files = Set(files.map(\.precomposedStringWithCanonicalMapping))
        let videos = files.filter { LibraryMatch.isVideo(name($0)) }
        let listed = byFile(episodes, serverFolder: serverFolder)
        let taken = Set(files.map { $0.lowercased() })
        var rows: [MigrationRow] = []

        for file in videos {
            var (video, item) = row(for: file, listed: listed[file] ?? [], facts: facts)
            guard video.target.lowercased() != file.lowercased() else { continue }     // already right
            if let twins = sameSize.first(where: { $0.contains(file) }) {
                let others = twins.filter { $0 != file }.map(name).sorted().joined(separator: ", ")
                video.status = .review
                video.reason = [video.reason, "Exactly as large as \(others): probably the same episode"].filter { !$0.isEmpty }.joined(separator: "; ")
            }
            rows.append(video)
            // Subtitles and the like with the same name go along.
            let stem = (file as NSString).deletingPathExtension
            for other in files where other.hasPrefix(stem + ".") && !LibraryMatch.isVideo(name(other)) {
                var side = video
                side.source = other
                side.target = item == nil ? "" : (video.target as NSString).deletingPathExtension + other.dropFirst(stem.count)
                side.reason = [video.reason, "Goes with \(name(file))"].filter { !$0.isEmpty }.joined(separator: "; ")
                rows.append(side)
            }
        }

        let targets = Dictionary(grouping: rows.filter { !$0.target.isEmpty }, by: { $0.target.lowercased() })
        for i in rows.indices where rows[i].status == .move {
            let target = rows[i].target.lowercased()
            if (targets[target]?.count ?? 0) > 1 {
                rows[i].status = .review
                rows[i].reason = "Another file would get the same name"
            } else if taken.contains(target) {
                rows[i].status = .review
                rows[i].reason = "There is already a file with the new name"
            }
        }
        return rows.sorted { $0.source.localizedStandardCompare($1.source) == .orderedAscending }
    }

    private static func row(for file: String, listed: [PlexEpisode], facts: SeriesFacts) -> (MigrationRow, LibraryItem?) {
        let fileName = name(file)
        let folder = topFolder(file)
        var problems: [String] = []
        let plex = listed.first
        let id = plex?.seriesID ?? folder.flatMap { facts.guesses[$0] }
        let series = id.flatMap { facts.series[$0] }
        var row = MigrationRow(status: .move, source: file, target: "", plexTitle: plex?.series ?? "", year: series?.year, tmdbID: id)

        if plex == nil { problems.append("Plex doesn't list this file") }
        else if plex?.seriesID == nil { problems.append("Plex has no TMDB match") }
        if plex?.seriesID == nil, let series { problems.append("\(series.name) is a guess from the folder's name") }
        if listed.count > 1 { problems.append("The file holds several episodes") }
        if let plex, plex.versions.count > 1 { problems.append("Plex has \(plex.versions.count) files for this episode") }
        if let parts = plex?.versions.map(\.count).max(), parts > 1 { problems.append("The episode is split into \(parts) parts") }

        // Plex's numbers must be the file name's.
        let own = number(in: fileName)
        let place = plex.map { (season: $0.season, number: $0.number) } ?? own.map { (season: $0.season, number: $0.number) }
        if own == nil { problems.append("There is no episode number in the file name") }
        else if own?.sure == false { problems.append("The episode number is a guess from the file name") }
        else if let place, !LibraryMatch.isEpisode(fileName, season: place.season, number: place.number) {
            problems.append("Plex takes it for season \(place.season), episode \(place.number): check the match")
        }

        var item: LibraryItem?
        if let id, let series, let place {
            if let episode = facts.episodes[id]?.first(where: { $0.seasonNumber == place.season && $0.episodeNumber == place.number }) {
                if listed.count < 2 {
                    item = .episode(series, episode)
                    let ext = (fileName as NSString).pathExtension.lowercased()
                    var settings = Settings()
                    settings.tvDestination.moviesFolder = ""
                    row.target = (item!.videoPath(settings) as NSString).deletingPathExtension + ".\(ext)"
                }
                if let minutes = plex?.minutes, minutes > 0, let runtime = episode.runtime, runtime > 0 {
                    let share = Double(minutes) / Double(runtime)
                    if share < tooShort { problems.append("The file is \(minutes) min but TMDB says \(runtime) min: the wrong episode, or an incomplete file") }
                    if share > tooLong { problems.append("The file is \(minutes) min but TMDB says \(runtime) min: the wrong episode, or several in one") }
                }
            } else {
                problems.append("TMDB has no season \(place.season), episode \(place.number) of this series")
            }
        } else if id != nil, series == nil {
            problems.append("The series couldn't be read from TMDB")
        }
        if let series {
            let shown = folder ?? fileName.replacingOccurrences(of: #"[ ._-]*(s\d+[ ._-]?e\d+|\d+x\d+).*$"#, with: "", options: [.regularExpression, .caseInsensitive])
            if similarity(shown, series.name) < LibraryMigration.similarityThreshold {
                problems.append("The series' name differs from the \(folder == nil ? "file" : "folder")'s: check the match")
            }
            if let said = year(in: shown), let year = series.year, said != year { problems.append("\(shown), but TMDB's series is from \(year)") }
        }
        if !problems.isEmpty {
            row.status = .review
            row.reason = problems.joined(separator: "; ")
        }
        return (row, item)
    }

    /// Everything `plan` needs from TMDB. A series that can't be read is left out, and its
    /// files end up as `review`.
    public static func facts(for episodes: [PlexEpisode], serverFolder: String, files: [String], tmdb: TMDBSeriesSearching) async -> SeriesFacts {
        var facts = SeriesFacts()
        let listed = byFile(episodes, serverFolder: serverFolder)
        var seasons: [Int: Set<Int>] = [:]
        for file in files.map(\.precomposedStringWithCanonicalMapping) where LibraryMatch.isVideo(name(file)) {
            let plex = listed[file]?.first
            var id = plex?.seriesID
            if id == nil, let folder = topFolder(file) {
                if facts.guesses[folder] == nil {
                    let title = folder.replacingOccurrences(of: #"\s*\((19|20)\d\d\).*$"#, with: "", options: .regularExpression)
                    let found = (try? await tmdb.searchSeries(name: title, year: year(in: folder))) ?? []
                    facts.guesses[folder] = found.first { similarity(folder, $0.name) >= LibraryMigration.similarityThreshold }?.id
                }
                id = facts.guesses[folder]
            }
            guard let id, let season = plex?.season ?? number(in: name(file))?.season else { continue }
            seasons[id, default: []].insert(season)
        }
        for (id, wanted) in seasons {
            facts.series[id] = try? await tmdb.seriesDetails(id: id)
            for season in wanted.sorted() {
                facts.episodes[id, default: []] += (try? await tmdb.episodes(seriesID: id, season: season)) ?? []
            }
        }
        return facts
    }

    /// Videos on the share that Plex doesn't know under their present path (yet).
    public static func unlisted(_ files: [String], episodes: [PlexEpisode], serverFolder: String) -> [String] {
        let listed = byFile(episodes, serverFolder: serverFolder)
        return files.map(\.precomposedStringWithCanonicalMapping).filter { LibraryMatch.isVideo(name($0)) && listed[$0] == nil }.sorted()
    }

    /// Plex's episodes by their files' paths relative to the library folder.
    private static func byFile(_ episodes: [PlexEpisode], serverFolder: String) -> [String: [PlexEpisode]] {
        var root = serverFolder.precomposedStringWithCanonicalMapping.replacingOccurrences(of: "\\", with: "/")
        while root.hasSuffix("/") { root.removeLast() }
        var result: [String: [PlexEpisode]] = [:]
        for episode in episodes {
            for path in Set(episode.versions.flatMap { $0 }) {
                var path = path.precomposedStringWithCanonicalMapping
                if serverFolder.contains("\\") { path = path.replacingOccurrences(of: "\\", with: "/") }
                guard path.hasPrefix(root + "/") else { continue }
                result[String(path.dropFirst(root.count + 1)), default: []].append(episode)
            }
        }
        return result
    }

    /// "s01e03" and "1x03" are sure; "Part 3" or "Episode 3" only suggest season 1.
    static func number(in fileName: String) -> (season: Int, number: Int, sure: Bool)? {
        let stem = (fileName as NSString).deletingPathExtension
        for (pattern, sure) in [(#"(?<![a-z0-9])s(\d{1,2})[ ._-]?e(\d{1,3})(?!\d)"#, true), (#"(?<![a-z0-9])(\d{1,2})x(\d{1,3})(?!\d)"#, true),
                                (#"\b()(?:part|pt|episode|ep)[ ._-]*(\d{1,3})(?!\d)"#, false)] {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let match = regex.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
                  let a = Range(match.range(at: 1), in: stem), let b = Range(match.range(at: 2), in: stem), let number = Int(stem[b]) else { continue }
            return (Int(stem[a]) ?? 1, number, sure)
        }
        return nil
    }

    private static func similarity(_ folder: String, _ title: String) -> Double {
        // The ID or a year isn't part of the name; the dot keeps `similarity` from cutting an "extension" off.
        let plain = folder.replacingOccurrences(of: #"\s*[\[{(](tmdb|tvdb|imdb|(19|20)\d\d).*$"#, with: "", options: .regularExpression)
        return LibraryMigration.similarity(fileName: plain + ".x", title: title)
    }

    private static func year(in name: String) -> Int? {
        name.range(of: #"\((19|20)\d\d\)"#, options: .regularExpression).flatMap { Int(name[$0].dropFirst().dropLast()) }
    }

    private static func name(_ path: String) -> String { (path as NSString).lastPathComponent }
    private static func topFolder(_ path: String) -> String? { path.contains("/") ? path.split(separator: "/").first.map(String.init) : nil }
}
