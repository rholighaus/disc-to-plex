import Foundation

/// OpenSubtitles REST API v1 client (api.opensubtitles.com).
///
/// Needs an API key (a free "consumer" each user registers on opensubtitles.com,
/// since a key can't ship in a public repository) and a user login for downloads.
/// Shapes follow the public v1 documentation and must be rechecked against the live
/// API once credentials exist (docs/DECISIONS.md).
public struct OpenSubtitlesClient: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    public struct Credentials: Sendable {
        public var apiKey: String
        public var username: String
        public var password: String
        public init(apiKey: String, username: String, password: String) {
            self.apiKey = apiKey
            self.username = username
            self.password = password
        }
    }

    public struct Session: Sendable, Equatable {
        public var token: String
        /// The API may direct a user to another host (e.g. VIP).
        public var host: String
    }

    public struct Subtitle: Sendable, Equatable {
        public var fileID: Int
        public var language: String
        public var hearingImpaired: Bool
        public var foreignPartsOnly: Bool
        public var machineTranslated: Bool
        public var fromTrusted: Bool
        public var movieHashMatch: Bool
        public var fps: Double?
        public var downloadCount: Int
        public var release: String?

        public init(fileID: Int, language: String, hearingImpaired: Bool, foreignPartsOnly: Bool, machineTranslated: Bool,
                    fromTrusted: Bool, movieHashMatch: Bool, fps: Double?, downloadCount: Int, release: String?) {
            self.fileID = fileID
            self.language = language
            self.hearingImpaired = hearingImpaired
            self.foreignPartsOnly = foreignPartsOnly
            self.machineTranslated = machineTranslated
            self.fromTrusted = fromTrusted
            self.movieHashMatch = movieHashMatch
            self.fps = fps
            self.downloadCount = downloadCount
            self.release = release
        }
    }

    public struct Query: Sendable, Equatable {
        /// For episodes the API recommends the series' ID with the season and episode number.
        public struct Episode: Sendable, Equatable {
            public var season: Int
            public var number: Int
            public init(season: Int, number: Int) {
                self.season = season
                self.number = number
            }
        }

        /// The film's ID, or the series' ID when `episode` is set.
        public var tmdbID: Int
        public var episode: Episode?
        public var language = "en"
        public var hearingImpaired: Bool
        public var foreignPartsOnly = false
        public var movieHash: String?
        public init(tmdbID: Int, episode: Episode? = nil, hearingImpaired: Bool, foreignPartsOnly: Bool = false, movieHash: String? = nil) {
            self.tmdbID = tmdbID
            self.episode = episode
            self.hearingImpaired = hearingImpaired
            self.foreignPartsOnly = foreignPartsOnly
            self.movieHash = movieHash
        }
    }

    public enum ClientError: Error, Equatable {
        case http(status: Int, message: String?)
        case decoding(String)
        case downloadQuotaExhausted(resetTime: String?)
    }

    let apiKey: String
    let userAgent: String
    let transport: Transport
    public static let defaultHost = "api.opensubtitles.com"

    public init(apiKey: String, userAgent: String = "DiscToPlex v0.1", transport: Transport? = nil) {
        self.apiKey = apiKey
        self.userAgent = userAgent
        self.transport = transport ?? { request in
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw ClientError.http(status: -1, message: nil) }
            return (data, http)
        }
    }

    // MARK: - API calls

    public func login(username: String, password: String) async throws -> Session {
        struct Body: Encodable { var username: String; var password: String }
        struct Reply: Decodable { var token: String; var baseUrl: String? }
        let reply: Reply = try await send("POST", host: Self.defaultHost, path: "login",
                                          body: try JSONEncoder().encode(Body(username: username, password: password)))
        return Session(token: reply.token, host: reply.baseUrl.flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultHost)
    }

    /// Search is read-only and needs no login.
    public func search(_ q: Query, host: String = OpenSubtitlesClient.defaultHost) async throws -> [Subtitle] {
        // The API asks for lower-case, alphabetically sorted parameters (it redirects otherwise).
        var items: [(String, String)] = [
            ("foreign_parts_only", q.foreignPartsOnly ? "only" : "exclude"),
            ("hearing_impaired", q.hearingImpaired ? "only" : "exclude"),
            ("languages", q.language),
        ]
        if let e = q.episode {
            items += [("parent_tmdb_id", String(q.tmdbID)), ("season_number", String(e.season)), ("episode_number", String(e.number))]
        } else {
            items.append(("tmdb_id", String(q.tmdbID)))
        }
        if let hash = q.movieHash { items.append(("moviehash", hash)) }
        items.sort { $0.0 < $1.0 }

        struct Reply: Decodable {
            struct Item: Decodable { var attributes: Attributes }
            struct Attributes: Decodable {
                struct File: Decodable { var fileId: Int }
                var language: String?
                var hearingImpaired: Bool?
                var foreignPartsOnly: Bool?
                var machineTranslated: Bool?
                var aiTranslated: Bool?
                var fromTrusted: Bool?
                var moviehashMatch: Bool?
                var fps: Double?
                var downloadCount: Int?
                var release: String?
                var files: [File]
            }
            var data: [Item]
        }
        let reply: Reply = try await send("GET", host: host, path: "subtitles", query: items)
        return reply.data.compactMap { item in
            let a = item.attributes
            guard let file = a.files.first else { return nil }
            return Subtitle(fileID: file.fileId, language: a.language ?? "", hearingImpaired: a.hearingImpaired ?? false,
                            foreignPartsOnly: a.foreignPartsOnly ?? false,
                            machineTranslated: (a.machineTranslated ?? false) || (a.aiTranslated ?? false),
                            fromTrusted: a.fromTrusted ?? false, movieHashMatch: a.moviehashMatch ?? false,
                            fps: a.fps, downloadCount: a.downloadCount ?? 0, release: a.release)
        }
    }

    /// Counts against the user's daily download quota.
    public func download(fileID: Int, session: Session) async throws -> String {
        struct Body: Encodable { var fileId: Int }
        struct Reply: Decodable { var link: String?; var remaining: Int?; var resetTime: String?; var message: String? }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let reply: Reply
        do {
            reply = try await send("POST", host: session.host, path: "download", token: session.token,
                                   body: try encoder.encode(Body(fileId: fileID)))
        } catch ClientError.http(let status, let message) where status == 406 {
            throw ClientError.downloadQuotaExhausted(resetTime: message)
        }
        guard let link = reply.link, let url = URL(string: link) else {
            throw ClientError.downloadQuotaExhausted(resetTime: reply.resetTime)
        }
        let (data, response) = try await transport(URLRequest(url: url))
        guard (200..<300).contains(response.statusCode) else { throw ClientError.http(status: response.statusCode, message: nil) }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Choosing

    /// Best candidates first. Machine/AI translations are dropped; a matching movie hash,
    /// matching frame rate, trusted uploader and popularity rank in that order.
    public static func rank(_ subtitles: [Subtitle], query: Query, videoFPS: Double?) -> [Subtitle] {
        subtitles
            .filter { $0.language.lowercased().hasPrefix(query.language) && !$0.machineTranslated
                && $0.hearingImpaired == query.hearingImpaired && $0.foreignPartsOnly == query.foreignPartsOnly }
            .sorted { a, b in
                func key(_ s: Subtitle) -> (Int, Int, Int, Int) {
                    let fpsMatch = (videoFPS != nil && s.fps != nil && abs(s.fps! - videoFPS!) < 0.05) ? 1 : 0
                    return (s.movieHashMatch ? 1 : 0, fpsMatch, s.fromTrusted ? 1 : 0, s.downloadCount)
                }
                return key(a) > key(b)
            }
    }

    /// A downloaded file plausibly belongs to this cut if its last cue ends before the
    /// film does (plus a little) and covers most of it (credits carry no dialogue).
    public static func timingFits(_ cues: [SubtitleCue], filmDuration: Double) -> Bool {
        guard filmDuration > 0, let lastEnd = cues.map(\.end).max(), cues.count >= 10 else { return false }
        return lastEnd <= filmDuration + 30 && lastEnd >= filmDuration * 0.6
    }

    // MARK: - HTTP

    struct ErrorReply: Decodable { var message: String? }

    private func send<T: Decodable>(_ method: String, host: String, path: String, query: [(String, String)] = [],
                                    token: String? = nil, body: Data? = nil) async throws -> T {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/api/v1/\(path)"
        if !query.isEmpty { components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) } }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue(apiKey, forHTTPHeaderField: "Api-Key")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await transport(request)
        guard (200..<300).contains(response.statusCode) else {
            throw ClientError.http(status: response.statusCode, message: (try? JSONDecoder().decode(ErrorReply.self, from: data))?.message)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do { return try decoder.decode(T.self, from: data) }
        catch { throw ClientError.decoding(String(describing: error)) }
    }
}
