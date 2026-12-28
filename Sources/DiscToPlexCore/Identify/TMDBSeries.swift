import Foundation

/// A series as returned by TMDB search or details; `seasons` only comes with the details.
public struct TMDBSeries: Sendable, Equatable, Codable, Identifiable {
    public struct Season: Sendable, Equatable, Codable {
        /// 0 = specials.
        public var seasonNumber: Int
        public var name: String?
        public var episodeCount: Int?

        public init(seasonNumber: Int, name: String? = nil, episodeCount: Int? = nil) {
            self.seasonNumber = seasonNumber
            self.name = name
            self.episodeCount = episodeCount
        }
    }

    public var id: Int
    public var name: String
    public var originalName: String?
    public var originalLanguage: String?
    /// "YYYY-MM-DD", or empty when unknown.
    public var firstAirDate: String?
    public var popularity: Double?
    public var posterPath: String?
    public var seasons: [Season]?

    public init(id: Int, name: String, originalName: String? = nil, originalLanguage: String? = nil, firstAirDate: String? = nil,
                popularity: Double? = nil, posterPath: String? = nil, seasons: [Season]? = nil) {
        self.id = id
        self.name = name
        self.originalName = originalName
        self.originalLanguage = originalLanguage
        self.firstAirDate = firstAirDate
        self.popularity = popularity
        self.posterPath = posterPath
        self.seasons = seasons
    }

    public var year: Int? { firstAirDate.flatMap { $0.count >= 4 ? Int($0.prefix(4)) : nil } }
    public var language: Language { Language(originalLanguage) }

    public func posterURL(width: Int = 342) -> URL? {
        posterPath.flatMap { URL(string: "https://image.tmdb.org/t/p/w\(width)\($0)") }
    }
}

public struct TMDBEpisode: Sendable, Equatable, Codable, Identifiable {
    public var id: Int
    public var name: String?
    public var seasonNumber: Int
    public var episodeNumber: Int
    /// Minutes; TMDB often has none.
    public var runtime: Int?

    public init(id: Int, name: String?, seasonNumber: Int, episodeNumber: Int, runtime: Int? = nil) {
        self.id = id
        self.name = name
        self.seasonNumber = seasonNumber
        self.episodeNumber = episodeNumber
        self.runtime = runtime
    }
}

public protocol TMDBSeriesSearching: Sendable {
    func searchSeries(name: String, year: Int?) async throws -> [TMDBSeries]
    func seriesDetails(id: Int) async throws -> TMDBSeries
    /// In episode order.
    func episodes(seriesID: Int, season: Int) async throws -> [TMDBEpisode]
}

extension TMDBClient: TMDBSeriesSearching {
    public func searchSeries(name: String, year: Int?) async throws -> [TMDBSeries] {
        var items = [URLQueryItem(name: "query", value: name), URLQueryItem(name: "include_adult", value: "false")]
        if let year { items.append(URLQueryItem(name: "first_air_date_year", value: String(year))) }
        struct Page: Decodable { var results: [TMDBSeries] }
        return try await get("search/tv", items, as: Page.self).results
    }

    public func seriesDetails(id: Int) async throws -> TMDBSeries {
        try await get("tv/\(id)", [], as: TMDBSeries.self)
    }

    public func episodes(seriesID: Int, season: Int) async throws -> [TMDBEpisode] {
        struct Reply: Decodable { var episodes: [TMDBEpisode] }
        return try await get("tv/\(seriesID)/season/\(season)", [], as: Reply.self).episodes
            .sorted { $0.episodeNumber < $1.episodeNumber }
    }
}

public struct SeriesMatch: Sendable, Equatable {
    public var series: TMDBSeries
    public var score: Double
    /// 0…1, how closely the name matches the query.
    public var similarity: Double

    public init(series: TMDBSeries, score: Double, similarity: Double) {
        self.series = series
        self.score = score
        self.similarity = similarity
    }
}

/// Search → details for the top few (for their seasons) → rank.
public struct SeriesIdentifier: Sendable {
    let tmdb: TMDBSeriesSearching
    let detailsLimit: Int

    public init(tmdb: TMDBSeriesSearching, detailsLimit: Int = 5) {
        self.tmdb = tmdb
        self.detailsLimit = detailsLimit
    }

    public func episodes(seriesID: Int, season: Int) async throws -> [TMDBEpisode] {
        try await tmdb.episodes(seriesID: seriesID, season: season)
    }

    public func identify(_ query: SeriesQuery) async throws -> [SeriesMatch] {
        guard !query.title.isEmpty else { return [] }
        var query = query
        var results = try await tmdb.searchSeries(name: query.title, year: query.yearHint)
        // The year on a disc is often the season's or the release's, not the first broadcast's.
        if results.isEmpty, query.yearHint != nil { results = try await tmdb.searchSeries(name: query.title, year: nil) }
        if results.isEmpty, let shorter = query.titleWithoutTrailingNumber {
            query.title = shorter
            results = try await tmdb.searchSeries(name: shorter, year: nil)
        }
        var detailed: [TMDBSeries] = []
        for match in Self.rank(results, query: query).prefix(detailsLimit) {
            detailed.append((try? await tmdb.seriesDetails(id: match.series.id)) ?? match.series)
        }
        return Self.rank(detailed, query: query)
    }

    /// Best first. A series without the disc's season drops well down the list.
    static func rank(_ candidates: [TMDBSeries], query: SeriesQuery) -> [SeriesMatch] {
        candidates.map { s in
            let similarity = max(TitleMatcher.similarity(query.title, s.name),
                                 s.originalName.map { TitleMatcher.similarity(query.title, $0) } ?? 0)
            var score = similarity * 50
            if let season = query.season, let seasons = s.seasons {
                score += seasons.contains { $0.seasonNumber == season } ? 10 : -30
            }
            if let hint = query.yearHint, let year = s.year { score += abs(hint - year) <= 1 ? 20 : 0 }
            score += min(log10(1 + (s.popularity ?? 0)) * 3, 10)
            return SeriesMatch(series: s, score: score, similarity: similarity)
        }
        .sorted { $0.score > $1.score }
    }
}
