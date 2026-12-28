import Foundation

/// A film as the Plex server lists it.
public struct PlexFilm: Sendable, Equatable {
    public var ratingKey: String
    public var title: String
    public var year: Int?
    public var tmdbID: Int?
    /// One entry per version Plex holds for the film; each lists its parts' paths as the server sees them.
    public var versions: [[String]]
    /// Length of the first version's file, in minutes, when Plex knows it.
    public var minutes: Int?

    public init(ratingKey: String, title: String, year: Int?, tmdbID: Int?, versions: [[String]], minutes: Int? = nil) {
        self.ratingKey = ratingKey
        self.title = title
        self.year = year
        self.tmdbID = tmdbID
        self.versions = versions
        self.minutes = minutes
    }
}

/// One line of a migration plan: a file and where it would go.
public struct MigrationRow: Sendable, Equatable {
    public enum Status: String, Sendable, CaseIterable {
        /// Moved by `apply`.
        case move
        /// Left alone until someone has looked at it (and changed the status to move).
        case review
        /// Never moved.
        case skip
    }

    public var status: Status
    /// Path relative to the library folder; for films, the name of a file at its top.
    public var source: String
    /// "Folder/File.ext" or "Series/Season 01/File.ext", relative to the library folder; empty when there is none.
    public var target: String
    public var plexTitle: String
    public var year: Int?
    public var tmdbID: Int?
    public var reason: String

    public init(status: Status, source: String, target: String, plexTitle: String = "", year: Int? = nil, tmdbID: Int? = nil, reason: String = "") {
        self.status = status
        self.source = source
        self.target = target
        self.plexTitle = plexTitle
        self.year = year
        self.tmdbID = tmdbID
        self.reason = reason
    }
}

/// Plans moving a flat film library (`Films/Some Film.mp4`) into Plex's folder per
/// film (`Films/Title (Year) {tmdb-ID}/Title (Year) {tmdb-ID}.mp4`), using the
/// matches Plex already has. Only plans: moving is the caller's job.
///
/// A row is only `move` when nothing about it is doubtful: one file for the film, a
/// TMDB match with a year, and a Plex title that agrees with the file name. A wrong
/// match must never be moved, because the `{tmdb-ID}` in the new name would make
/// Plex keep it.
public enum LibraryMigration {
    /// Below this, Plex's title and the file name are treated as disagreeing.
    public static let similarityThreshold = 0.8

    /// - Parameters:
    ///   - films: the library's films from Plex.
    ///   - serverFolder: the library folder as the server sees it (e.g. "/Films").
    ///   - files: names of the files at the top of the same folder as the Mac sees it.
    ///   - folders: names of the folders already at the top of it.
    ///   - runtimes: TMDB facts per matched TMDB ID, for the length check. Films
    ///     without an entry aren't checked.
    public static func plan(films: [PlexFilm], serverFolder: String, files: [String], folders: [String] = [],
                            runtimes: [Int: RuntimeFacts] = [:]) -> [MigrationRow] {
        let nfc = { (s: String) in s.precomposedStringWithCanonicalMapping }
        var root = serverFolder
        while root.count > 1 && (root.hasSuffix("/") || root.hasSuffix("\\")) { root.removeLast() }
        let separator: Character = root.contains("\\") && !root.contains("/") ? "\\" : "/"
        let onShare = Set(files.map(nfc))
        let existingFolders = Set(folders.map { nfc($0).lowercased() })
        var seen = Set<String>()
        var rows: [MigrationRow] = []

        for film in films {
            let paths = film.versions.flatMap { $0 }
            var filmProblems: [String] = []
            if film.versions.count > 1 { filmProblems.append("Plex has \(film.versions.count) files for this film (duplicates or a wrong merge)") }
            if let parts = film.versions.map(\.count).max(), parts > 1 { filmProblems.append("The film is split into \(parts) parts") }
            if film.tmdbID == nil { filmProblems.append("Plex has no TMDB match") }
            if film.tmdbID != nil && film.year == nil { filmProblems.append("Plex has no year for it") }

            for path in paths {
                guard let cut = path.lastIndex(of: separator) else { continue }
                let parent = String(path[..<cut])
                let name = nfc(String(path[path.index(after: cut)...]))
                var row = MigrationRow(status: .move, source: name, target: "", plexTitle: film.title, year: film.year, tmdbID: film.tmdbID)
                guard parent == root || (parent.isEmpty && root == String(separator)) else {
                    continue   // already in a folder of its own (or another library folder): nothing to do
                }
                seen.insert(name)
                if let id = film.tmdbID {
                    let base = PlexNaming.baseName(title: film.title, year: film.year, tmdbID: id)
                    let ext = (name as NSString).pathExtension.lowercased()
                    let edition = edition(in: name).map { " {edition-\($0)}" } ?? ""
                    row.target = "\(base)/\(base)\(edition)\(ext.isEmpty ? "" : ".\(ext)")"
                }
                var problems = filmProblems
                if !onShare.contains(name) {
                    row.status = .skip
                    row.reason = "Not found on the share under this name"
                    rows.append(row)
                    continue
                }
                if film.tmdbID != nil, similarity(fileName: name, title: film.title) < similarityThreshold {
                    problems.append("Plex's title differs from the file name: check the match")
                }
                if let id = film.tmdbID, let minutes = film.minutes, let facts = runtimes[id],
                   let problem = LengthCheck.problem(fileMinutes: minutes, title: film.title, year: film.year, facts: facts) {
                    problems.append(problem)
                }
                if !problems.isEmpty {
                    row.status = .review
                    row.reason = problems.joined(separator: "; ")
                }
                rows.append(row)
            }
        }

        // Files Plex doesn't list.
        for name in onShare.subtracting(seen) where !name.hasPrefix(".") {
            rows.append(MigrationRow(status: .review, source: name, target: "", reason: "Plex doesn't list this file"))
        }

        // Two files heading for the same name, or a folder that's already there.
        let targets = Dictionary(grouping: rows.filter { !$0.target.isEmpty && $0.status != .skip }, by: { $0.target.lowercased() })
        for i in rows.indices where rows[i].status == .move {
            let target = rows[i].target.lowercased()
            if (targets[target]?.count ?? 0) > 1 {
                rows[i].status = .review
                rows[i].reason = "Another file would get the same name"
            } else if let folder = target.split(separator: "/").first, existingFolders.contains(String(folder)) {
                rows[i].status = .review
                rows[i].reason = "The folder already exists"
            }
        }
        return rows.sorted { $0.source.localizedStandardCompare($1.source) == .orderedAscending }
    }

    /// Plex's edition tag for a file name that says which cut it is.
    public static func edition(in fileName: String) -> String? {
        let name = (fileName as NSString).deletingPathExtension
        let editions: [(pattern: String, label: String)] = [
            (#"director'?s[ ._-]*cut"#, "Director's Cut"),
            (#"final[ ._-]*cut"#, "Final Cut"),
            (#"\bextended\b"#, "Extended"),
            (#"special[ ._-]*edition"#, "Special Edition"),
            (#"\bunrated\b"#, "Unrated"),
            (#"\btheatrical\b"#, "Theatrical"),
        ]
        return editions.first { name.range(of: $0.pattern, options: [.regularExpression, .caseInsensitive]) != nil }?.label
    }

    /// 0…1: how alike a file name and a title are, after both are reduced to plain
    /// lower-case words (no track numbers, years, punctuation, "the" or "and").
    public static func similarity(fileName: String, title: String) -> Double {
        let a = comparable((fileName as NSString).deletingPathExtension, isFileName: true)
        let b = comparable(title, isFileName: false)
        if a == b { return 1 }
        let longest = max(a.count, b.count)
        guard longest > 0 else { return 1 }
        return 1 - Double(levenshtein(Array(a), Array(b))) / Double(longest)
    }

    public static func comparable(_ text: String, isFileName: Bool) -> String {
        var s = text.precomposedStringWithCanonicalMapping.lowercased()
        s = s.folding(options: .diacriticInsensitive, locale: nil)
        s = s.replacingOccurrences(of: "&", with: " and ")
        if isFileName {
            s = s.replacingOccurrences(of: #"^\d{1,3}\s*-\s*"#, with: "", options: .regularExpression)   // "03-Goldfinger"
            s = s.replacingOccurrences(of: "_", with: " ")
            // Scene names use dots for spaces; elsewhere dots are abbreviations ("L.A.").
            s = s.replacingOccurrences(of: ".", with: s.contains(" ") ? "" : " ")
            // Which cut it is says nothing about which film it is.
            s = s.replacingOccurrences(of: #"\b(director'?s cut|final cut|special edition|extended( (cut|version|edition))?|unrated|theatrical( (cut|version))?)\b"#,
                                       with: " ", options: .regularExpression)
        } else {
            s = s.replacingOccurrences(of: ".", with: "")
        }
        // Everything from a year onwards (not a title that is a year, like "1917").
        s = s.replacingOccurrences(of: #"(?<=\S)[\s(\[{-]+(19|20)\d\d\b.*$"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"[^a-z0-9 ]"#, with: " ", options: .regularExpression)
        let words = s.split(separator: " ").filter { $0 != "the" && $0 != "and" && $0 != "a" }
        return words.joined(separator: " ")
    }

    static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = previous
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}

/// What TMDB says about the film Plex matched, for `LengthCheck`.
public struct RuntimeFacts: Sendable, Equatable {
    /// The matched film's running time in minutes.
    public var runtime: Int
    /// Other films with (nearly) the same title, with their running times.
    public var sameTitle: [TMDBMovie]

    public init(runtime: Int, sameTitle: [TMDBMovie] = []) {
        self.runtime = runtime
        self.sameTitle = sameTitle
    }
}

/// Catches a file Plex matched to another film of the same title (a remake, a
/// short, a namesake): the title check can't, because the titles agree. The file's
/// length gives it away. Long cuts are common (Redux, extended editions), so a
/// longer file alone is only doubtful when it is far longer, or when a namesake's
/// running time fits it.
public enum LengthCheck {
    /// European (PAL) copies run 4% fast; a few minutes of studio logos either way.
    public static let fitting = 0.94...1.06
    /// Shorter than this share of the running time: wrong film or an incomplete file.
    public static let tooShort = 0.9
    /// Longer than this: wrong film (a short?), several films in one, or a broken file.
    public static let tooLong = 1.5

    public static func fits(fileMinutes: Int, runtime: Int) -> Bool {
        runtime > 0 && fitting.contains(Double(fileMinutes) / Double(runtime))
    }

    /// Whether it's worth looking for namesakes: the file doesn't fit the matched film.
    public static func needsNamesakes(fileMinutes: Int, runtime: Int) -> Bool {
        runtime > 0 && fileMinutes > 0 && !fits(fileMinutes: fileMinutes, runtime: runtime)
    }

    /// Search results that share the title of the file or of Plex's match.
    public static func namesakes(_ candidates: [TMDBMovie], fileName: String, plexTitle: String, matchedID: Int) -> [TMDBMovie] {
        let fileTitle = LibraryMigration.comparable((fileName as NSString).deletingPathExtension, isFileName: true)
        let plex = LibraryMigration.comparable(plexTitle, isFileName: false)
        return candidates.filter { movie in
            guard movie.id != matchedID else { return false }
            let title = LibraryMigration.comparable(movie.title, isFileName: false)
            return title == fileTitle || title == plex
        }
    }

    /// Why the file's length makes the match doubtful, or nil when it doesn't.
    public static func problem(fileMinutes: Int, title: String, year: Int?, facts: RuntimeFacts) -> String? {
        let runtime = facts.runtime
        guard runtime > 0, fileMinutes > 0, !fits(fileMinutes: fileMinutes, runtime: runtime) else { return nil }
        let matched = "TMDB's \(title)\(year.map { " (\($0))" } ?? "") runs \(runtime) min"
        let ratio = { (r: Int) in abs(Double(fileMinutes) / Double(r) - 1) }
        if let better = facts.sameTitle
            .filter({ ($0.runtime ?? 0) > 0 && fits(fileMinutes: fileMinutes, runtime: $0.runtime!) })
            .min(by: { ratio($0.runtime!) < ratio($1.runtime!) }) {
            let other = "\(better.title)\(better.year.map { " (\($0))" } ?? "") {tmdb-\(better.id)}"
            return "The file is \(fileMinutes) min; \(matched), but \(other) runs \(better.runtime!) min: probably the wrong film"
        }
        let share = Double(fileMinutes) / Double(runtime)
        if share < tooShort {
            return "The file is \(fileMinutes) min but \(matched): the wrong film, or an incomplete file"
        }
        if share > tooLong {
            return "The file is \(fileMinutes) min but \(matched): the wrong film, or a broken file"
        }
        return nil   // a longer cut
    }
}

/// The plan as a tab-separated file that opens in Numbers or Excel. People may edit
/// the status column (review → move) before applying it.
public enum MigrationFile {
    public static let header = ["status", "file", "new path", "plex title", "year", "tmdb", "reason"]

    /// A plan for series says so in its header, so it can't be applied to the films.
    public static let seriesHeader = header.map { $0 == "plex title" ? "plex series" : $0 }

    public static func isForSeries(_ text: String) -> Bool {
        text.prefix { !$0.isNewline }.split(separator: "\t").contains { $0.lowercased() == "plex series" }
    }

    public static func encode(_ rows: [MigrationRow], series: Bool = false) -> String {
        let header = series ? seriesHeader : header
        let clean = { (s: String) in s.replacingOccurrences(of: #"[\t\r\n]"#, with: " ", options: .regularExpression) }
        let lines = [header.joined(separator: "\t")] + rows.map { r in
            [r.status.rawValue, r.source, r.target, r.plexTitle, r.year.map(String.init) ?? "", r.tmdbID.map(String.init) ?? "", r.reason]
                .map(clean).joined(separator: "\t")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case notAPlan
        case badLine(Int, String)
        public var description: String {
            switch self {
            case .notAPlan: return "This isn't a migration plan (the first line should be the column names)."
            case .badLine(let n, let why): return "Line \(n): \(why)"
            }
        }
    }

    public static func decode(_ text: String) throws -> [MigrationRow] {
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        guard let first = lines.first, first.split(separator: "\t").first?.lowercased() == "status" else { throw ParseError.notAPlan }
        let series = isForSeries(text)
        lines.removeFirst()
        var rows: [MigrationRow] = []
        for (i, line) in lines.enumerated() where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            let n = i + 2
            guard f.count >= 3 else { throw ParseError.badLine(n, "expected at least 3 columns") }
            guard let status = MigrationRow.Status(rawValue: f[0].trimmingCharacters(in: .whitespaces).lowercased()) else {
                throw ParseError.badLine(n, "status must be move, review or skip")
            }
            let field = { (k: Int) in k < f.count ? f[k] : "" }
            let row = MigrationRow(status: status, source: f[1], target: f[2], plexTitle: field(3),
                                   year: Int(field(4)), tmdbID: Int(field(5)), reason: field(6))
            if status == .move {
                let isPlain = { (p: Substring) in !p.isEmpty && p != "." && p != ".." }
                let source = row.source.split(separator: "/", omittingEmptySubsequences: false)
                guard source.allSatisfy(isPlain), series || source.count == 1 else {
                    throw ParseError.badLine(n, series ? "the file must be a path inside the library" : "the file must be a plain name")
                }
                let parts = row.target.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count == (series ? 3 : 2), parts.allSatisfy(isPlain) else {
                    throw ParseError.badLine(n, series ? "the new path must be Series/Season/File" : "the new path must be Folder/File")
                }
            }
            rows.append(row)
        }
        return rows
    }
}

/// What `apply` did, so `undo` can put every file back.
public enum MigrationUndoLog {
    public static func line(from: String, to: String) -> String { "\(from)\t\(to)\n" }

    /// Films go one folder deep, episodes two; a log is always of one kind.
    public static func isForSeries(_ moves: [(from: String, to: String)]) -> Bool {
        moves.contains { $0.to.split(separator: "/").count == 3 }
    }

    /// (source, target) pairs, newest last.
    public static func decode(_ text: String) -> [(from: String, to: String)] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            return f.count == 2 && !f[0].isEmpty && !f[1].isEmpty ? (f[0], f[1]) : nil
        }
    }
}
