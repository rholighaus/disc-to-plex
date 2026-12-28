import Foundation

/// Plex TV naming (support.plex.tv, checked 2026-12-28):
/// `TV Shows/Series (Year) {tmdb-ID}/Season 01/Series (Year) - s01e03 - Name.mkv`,
/// sidecars `….en.srt`, `.en.sdh.srt`, `.en.forced.srt`. The ID goes on the series folder
/// only. Specials are season 0. An empty folder means the series sit at the top.
public struct TVNaming: Sendable, Equatable {
    public var folder: String

    public init(folder: String = "TV Shows") { self.folder = folder }

    public struct Episode: Sendable, Equatable {
        public var series: String
        public var year: Int?
        public var tmdbID: Int
        public var season: Int
        public var number: Int
        /// Left out of the file name when empty.
        public var name: String

        public init(series: String, year: Int?, tmdbID: Int, season: Int, number: Int, name: String) {
            self.series = series
            self.year = year
            self.tmdbID = tmdbID
            self.season = season
            self.number = number
            self.name = name
        }

        /// "s01e03"
        public var code: String { String(format: "s%02de%02d", season, number) }
    }

    /// The longest addition to the base name, ".en.forced.srt", with room for three-letter languages.
    static let suffixBytes = 16
    static let maxNameBytes = 255

    /// "Series (Year) - s01e03 - Name", short enough for every sidecar name to fit.
    public static func baseName(_ e: Episode) -> String {
        let start = "\(PlexNaming.sanitize(e.series))\(yearPart(e)) - \(e.code)"
        guard !e.name.trimmingCharacters(in: .whitespaces).isEmpty else { return start }
        var name = PlexNaming.sanitize(e.name)
        let room = maxNameBytes - suffixBytes - start.utf8.count - 3
        while name.utf8.count > room { name.removeLast() }
        while name.hasSuffix(" ") || name.hasSuffix(".") { name.removeLast() }
        return name.isEmpty ? start : "\(start) - \(name)"
    }

    /// Relative to the destination root.
    public func seriesFolder(_ e: Episode) -> String {
        prefix + PlexNaming.baseName(title: e.series, year: e.year, tmdbID: e.tmdbID)
    }

    public func seasonFolder(_ e: Episode) -> String {
        seriesFolder(e) + String(format: "/Season %02d", e.season)
    }

    public func episodePath(_ e: Episode) -> String { "\(seasonFolder(e))/\(Self.baseName(e)).mkv" }

    public func subtitlePath(_ e: Episode, language: Language, kind: SubtitleKind) -> String {
        "\(seasonFolder(e))/\(Self.baseName(e))\(PlexNaming.subtitleSuffix(language: language, kind: kind))"
    }

    private var prefix: String { PlexNaming(moviesFolder: folder).prefix }
    private static func yearPart(_ e: Episode) -> String { e.year.map { " (\($0))" } ?? "" }
}
