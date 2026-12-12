import Foundation

/// A film as returned by TMDB search or details.
public struct TMDBMovie: Sendable, Equatable, Codable, Identifiable {
    public var id: Int
    public var title: String
    public var originalTitle: String?
    /// Alpha-2 code, e.g. "en", "fr"; TMDB uses "cn" for Cantonese.
    public var originalLanguage: String?
    /// "YYYY-MM-DD", or empty when unknown.
    public var releaseDate: String?
    /// Minutes; only present in the details response.
    public var runtime: Int?
    public var popularity: Double?
    public var posterPath: String?

    public init(id: Int, title: String, originalTitle: String? = nil, originalLanguage: String? = nil,
                releaseDate: String? = nil, runtime: Int? = nil, popularity: Double? = nil, posterPath: String? = nil) {
        self.id = id
        self.title = title
        self.originalTitle = originalTitle
        self.originalLanguage = originalLanguage
        self.releaseDate = releaseDate
        self.runtime = runtime
        self.popularity = popularity
        self.posterPath = posterPath
    }

    public var year: Int? {
        guard let releaseDate, releaseDate.count >= 4 else { return nil }
        return Int(releaseDate.prefix(4))
    }

    public var language: Language { Language(originalLanguage) }

    public func posterURL(width: Int = 342) -> URL? {
        posterPath.flatMap { URL(string: "https://image.tmdb.org/t/p/w\(width)\($0)") }
    }
}

// MARK: - Client

public protocol TMDBSearching: Sendable {
    func search(title: String, year: Int?) async throws -> [TMDBMovie]
    func details(id: Int) async throws -> TMDBMovie
}

public enum TMDBError: Error, Equatable {
    case missingAPIKey
    case http(status: Int)
    case decoding(String)
}

/// Minimal TMDB v3 client. The credential may be a v3 API key or a v4 read-access
/// token (a JWT, sent as a Bearer header). The transport is injectable for tests.
public struct TMDBClient: TMDBSearching {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    let credential: String
    let language: String
    let transport: Transport
    static let base = URL(string: "https://api.themoviedb.org/3")!

    public init(credential: String, language: String = "en-GB", transport: Transport? = nil) {
        self.credential = credential
        self.language = language
        self.transport = transport ?? { request in
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw TMDBError.http(status: -1) }
            return (data, http)
        }
    }

    var usesBearerToken: Bool { credential.hasPrefix("eyJ") }

    public func search(title: String, year: Int?) async throws -> [TMDBMovie] {
        var items = [URLQueryItem(name: "query", value: title), URLQueryItem(name: "include_adult", value: "false")]
        if let year { items.append(URLQueryItem(name: "year", value: String(year))) }
        struct Page: Decodable { var results: [TMDBMovie] }
        return try await get("search/movie", items, as: Page.self).results
    }

    public func details(id: Int) async throws -> TMDBMovie {
        try await get("movie/\(id)", [], as: TMDBMovie.self)
    }

    func request(_ path: String, _ items: [URLQueryItem]) throws -> URLRequest {
        guard !credential.isEmpty else { throw TMDBError.missingAPIKey }
        var components = URLComponents(url: Self.base.appending(path: path), resolvingAgainstBaseURL: false)!
        var query = items + [URLQueryItem(name: "language", value: language)]
        if !usesBearerToken { query.append(URLQueryItem(name: "api_key", value: credential)) }
        components.queryItems = query
        var request = URLRequest(url: components.url!)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if usesBearerToken { request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private func get<T: Decodable>(_ path: String, _ items: [URLQueryItem], as: T.Type) async throws -> T {
        let (data, response) = try await transport(try request(path, items))
        guard (200..<300).contains(response.statusCode) else { throw TMDBError.http(status: response.statusCode) }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do { return try decoder.decode(T.self, from: data) }
        catch { throw TMDBError.decoding(String(describing: error)) }
    }
}

// MARK: - Matching

public struct TitleMatch: Sendable, Equatable {
    public var movie: TMDBMovie
    public var score: Double
    /// 0…1, how closely the title matches the query.
    public var similarity: Double
    /// Disc runtime minus TMDB runtime, in minutes, when both are known.
    public var runtimeDeltaMinutes: Int?
}

public enum TitleMatcher {
    /// Ranks candidates, best first.
    public static func rank(_ candidates: [TMDBMovie], query: TitleQuery, discRuntimeSeconds: Int?) -> [TitleMatch] {
        candidates.map { movie in
            let similarity = max(
                Self.similarity(query.title, movie.title),
                movie.originalTitle.map { Self.similarity(query.title, $0) } ?? 0
            )
            var score = similarity * 50

            var delta: Int?
            if let disc = discRuntimeSeconds, disc > 0, let runtime = movie.runtime, runtime > 0 {
                let d = Int((Double(disc) / 60).rounded()) - runtime
                delta = d
                switch abs(d) {
                case ...3: score += 30
                case ...8: score += 15
                case ...20: score += 0
                default: score -= 15
                }
            }

            if let hint = query.yearHint, let year = movie.year {
                score += abs(hint - year) <= 1 ? 20 : -10
            }

            // Popularity breaks ties between remakes and obscure namesakes.
            score += min(log10(1 + (movie.popularity ?? 0)) * 3, 10)

            return TitleMatch(movie: movie, score: score, similarity: similarity, runtimeDeltaMinutes: delta)
        }
        .sorted { $0.score > $1.score }
    }

    /// True when the top match is good enough to pre-select without hesitation.
    /// The user still confirms every title.
    public static func isConfident(_ ranked: [TitleMatch]) -> Bool {
        guard let top = ranked.first, top.similarity >= 0.85 else { return false }
        if let delta = top.runtimeDeltaMinutes, abs(delta) > 8 { return false }
        guard ranked.count > 1 else { return true }
        return top.score - ranked[1].score >= 10
    }

    // MARK: - String similarity

    static func normalize(_ s: String) -> String {
        var t = s.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en"))
        t = t.replacingOccurrences(of: "&", with: " and ")
        t = String(t.map { $0.isLetter || $0.isNumber ? $0 : " " })
        var words = t.split(separator: " ").map(String.init)
        if words.first == "the", words.count > 1 { words.removeFirst() }
        return words.joined(separator: " ")
    }

    /// Levenshtein ratio on normalised strings, with credit when one is a word-prefix
    /// of the other ("Star Wars" vs "Star Wars: A New Hope").
    static func similarity(_ a: String, _ b: String) -> Double {
        let x = normalize(a), y = normalize(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        if x == y { return 1 }
        let distance = levenshtein(Array(x), Array(y))
        let ratio = 1 - Double(distance) / Double(max(x.count, y.count))
        let (short, long) = x.count < y.count ? (x, y) : (y, x)
        let prefix = long.hasPrefix(short + " ") ? 0.8 : 0
        return max(ratio, prefix)
    }

    static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1,
                                 previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}

// MARK: - Identification flow

/// Search → details for the top few → rank. Retries without the year if the first search is empty.
public struct TitleIdentifier: Sendable {
    let tmdb: TMDBSearching
    let detailsLimit: Int

    public init(tmdb: TMDBSearching, detailsLimit: Int = 5) {
        self.tmdb = tmdb
        self.detailsLimit = detailsLimit
    }

    public func identify(query: TitleQuery, discRuntimeSeconds: Int?) async throws -> [TitleMatch] {
        var results = try await tmdb.search(title: query.title, year: query.yearHint)
        if results.isEmpty, query.yearHint != nil {
            results = try await tmdb.search(title: query.title, year: nil)
        }
        // Rank once on search data, fetch runtimes for the leaders, then rank for real.
        let leaders = TitleMatcher.rank(results, query: query, discRuntimeSeconds: nil)
            .prefix(detailsLimit).map(\.movie)
        var detailed: [TMDBMovie] = []
        for movie in leaders {
            detailed.append((try? await tmdb.details(id: movie.id)) ?? movie)
        }
        return TitleMatcher.rank(detailed, query: query, discRuntimeSeconds: discRuntimeSeconds)
    }
}
