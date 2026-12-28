import Foundation

/// What one rip becomes in the library: a film, or one episode of a series.
public enum LibraryItem: Sendable, Equatable {
    case film(TMDBMovie)
    case episode(TMDBSeries, TMDBEpisode)

    /// Different for every film and episode; used in working folder names.
    public var id: String {
        switch self {
        case .film(let m): return "\(m.id)"
        case .episode(let s, let e): return "\(s.id)-\(naming(s, e).code)"
        }
    }

    /// The film's or the series' ID.
    public var tmdbID: Int {
        switch self {
        case .film(let m): return m.id
        case .episode(let s, _): return s.id
        }
    }

    public var movie: TMDBMovie? { if case .film(let m) = self { m } else { nil } }
    public var isEpisode: Bool { movie == nil }

    /// Film or series name.
    public var title: String {
        switch self {
        case .film(let m): return m.title
        case .episode(let s, _): return s.name
        }
    }

    public var year: Int? {
        switch self {
        case .film(let m): return m.year
        case .episode(let s, _): return s.year
        }
    }

    public var originalLanguage: Language {
        switch self {
        case .film(let m): return m.language
        case .episode(let s, _): return s.language
        }
    }

    /// "Film (1999)", or "Series s01e03 – Name".
    public var displayName: String {
        switch self {
        case .film(let m): return m.year.map { "\(m.title) (\($0))" } ?? m.title
        case .episode(let s, let e):
            let name = e.name.map { $0.isEmpty ? "" : " – \($0)" } ?? ""
            return "\(s.name) \(naming(s, e).code)\(name)"
        }
    }

    /// File name without extension, shared by the video and its subtitles.
    public var baseName: String {
        switch self {
        case .film(let m): return PlexNaming.baseName(title: m.title, year: m.year, tmdbID: m.id)
        case .episode(let s, let e): return TVNaming.baseName(naming(s, e))
        }
    }

    /// Relative to the root of the films' or the series' destination.
    public func videoPath(_ settings: Settings) -> String {
        switch self {
        case .film(let m): return settings.naming.moviePath(title: m.title, year: m.year, tmdbID: m.id)
        case .episode(let s, let e): return settings.tvNaming.episodePath(naming(s, e))
        }
    }

    public func subtitlePath(_ settings: Settings, language: Language, kind: SubtitleKind) -> String {
        switch self {
        case .film(let m): return settings.naming.subtitlePath(title: m.title, year: m.year, tmdbID: m.id, language: language, kind: kind)
        case .episode(let s, let e): return settings.tvNaming.subtitlePath(naming(s, e), language: language, kind: kind)
        }
    }

    /// The folder Plex should scan, seen from the library's top: the film's or the series'.
    public func scanFolder(videoPath: URL) -> String {
        let folder = videoPath.deletingLastPathComponent()
        return (isEpisode ? folder.deletingLastPathComponent() : folder).lastPathComponent
    }

    public func subtitleQuery(hearingImpaired: Bool, foreignPartsOnly: Bool, movieHash: String?) -> OpenSubtitlesClient.Query {
        var episode: OpenSubtitlesClient.Query.Episode?
        if case .episode(_, let e) = self { episode = .init(season: e.seasonNumber, number: e.episodeNumber) }
        return .init(tmdbID: tmdbID, episode: episode, hearingImpaired: hearingImpaired, foreignPartsOnly: foreignPartsOnly, movieHash: movieHash)
    }

    private func naming(_ s: TMDBSeries, _ e: TMDBEpisode) -> TVNaming.Episode {
        .init(series: s.name, year: s.year, tmdbID: s.id, season: e.seasonNumber, number: e.episodeNumber, name: e.name ?? "")
    }
}
