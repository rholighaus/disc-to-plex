import Foundation

/// plex.tv sign-in (PIN), server discovery and the Plex Media Server calls this app
/// needs. Verified against plex.tv (docs/DECISIONS.md): PINs live 1800 s, polling
/// needs the same `X-Plex-Client-Identifier`, and a bad token gets 401.
public struct PlexClient: Sendable {
    public struct Pin: Sendable, Equatable, Decodable {
        public var id: Int
        public var code: String
        public var expiresIn: Int?
        public var authToken: String?
    }

    public struct Server: Sendable, Equatable, Identifiable {
        public var id: String            // clientIdentifier
        public var name: String
        public var accessToken: String?
        public var owned: Bool
        public var connections: [Connection]
    }

    public struct Connection: Sendable, Equatable, Decodable {
        public var uri: String
        public var local: Bool
        public var relay: Bool
        public var address: String?
        public var port: Int?
        public var `protocol`: String?
    }

    public struct Section: Sendable, Equatable, Identifiable {
        public var id: String            // key
        public var title: String
        public var type: String
        public var locations: [String]
    }

    public enum ClientError: Error, Equatable, CustomStringConvertible {
        case http(status: Int)
        case unauthorized
        case decoding(String)
        public var description: String {
            switch self {
            case .http(let s): return "Plex answered HTTP \(s)."
            case .unauthorized: return "Plex no longer accepts the sign-in. Sign in again."
            case .decoding(let d): return "Unexpected reply from Plex: \(d)"
            }
        }
    }

    public static let product = "Disc to Plex"
    let clientIdentifier: String
    let version: String
    let transport: HTTPTransport

    public init(clientIdentifier: String, version: String = "0.1", transport: HTTPTransport? = nil) {
        self.clientIdentifier = clientIdentifier
        self.version = version
        self.transport = transport ?? HTTPTransports.urlSession
    }

    // MARK: Sign-in

    /// Creating a PIN changes nothing in the user's account; it is part of signing in,
    /// so it runs in dry-run too, like saving settings.
    public func createPin() async throws -> Pin {
        try await get(URL(string: "https://plex.tv/api/v2/pins?strong=true")!, method: "POST")
    }

    public func checkPin(id: Int) async throws -> Pin {
        try await get(URL(string: "https://plex.tv/api/v2/pins/\(id)")!)
    }

    /// The page the user opens to approve the PIN.
    public func authURL(for pin: Pin) -> URL {
        var c = URLComponents()
        c.queryItems = [
            URLQueryItem(name: "clientID", value: clientIdentifier),
            URLQueryItem(name: "code", value: pin.code),
            URLQueryItem(name: "context[device][product]", value: Self.product),
        ]
        // Plex reads these from the fragment: https://app.plex.tv/auth#?clientID=…
        let encoded = c.percentEncodedQuery!
            .replacingOccurrences(of: "[", with: "%5B").replacingOccurrences(of: "]", with: "%5D")
        return URL(string: "https://app.plex.tv/auth#?" + encoded)!
    }

    /// The signed-in user's name; throws `.unauthorized` for a dead token.
    public func username(token: String) async throws -> String {
        struct User: Decodable { var username: String?; var title: String?; var email: String? }
        let user: User = try await get(URL(string: "https://plex.tv/api/v2/user")!, token: token)
        return user.username ?? user.title ?? "Plex user"
    }

    // MARK: Servers

    public func servers(token: String) async throws -> [Server] {
        struct Resource: Decodable {
            var name: String
            var provides: String?
            var clientIdentifier: String
            var accessToken: String?
            var owned: Bool?
            var connections: [Connection]?
        }
        let resources: [Resource] = try await get(
            URL(string: "https://plex.tv/api/v2/resources?includeHttps=1&includeRelay=1")!, token: token)
        return resources
            .filter { ($0.provides ?? "").split(separator: ",").contains("server") }
            .map { Server(id: $0.clientIdentifier, name: $0.name, accessToken: $0.accessToken, owned: $0.owned ?? false,
                          connections: Self.ordered($0.connections ?? [])) }
    }

    /// Candidate base URLs, best first: local plain-HTTP address, local URIs, remote, relay last.
    public static func ordered(_ connections: [Connection]) -> [Connection] {
        func rank(_ c: Connection) -> Int { c.relay ? 3 : c.local ? 0 : 2 }
        var result: [Connection] = []
        for c in connections.sorted(by: { rank($0) < rank($1) }) {
            // plex.direct HTTPS names need DNS rebinding to work at home; try the bare address first.
            if c.local, !c.relay, let address = c.address, let port = c.port, !address.contains(":") {
                let plain = Connection(uri: "http://\(address):\(port)", local: true, relay: false, address: address, port: port, protocol: "http")
                if !result.contains(where: { $0.uri == plain.uri }) { result.append(plain) }
            }
            if !result.contains(where: { $0.uri == c.uri }) { result.append(c) }
        }
        return result
    }

    /// Whether a server answers at `baseURL` with this token (GET /identity is cheap).
    public func reachable(_ baseURL: URL, token: String, timeout: TimeInterval = 4) async -> Bool {
        var request = URLRequest(url: baseURL.appending(path: "identity"), timeoutInterval: timeout)
        apply(headers(token: token), to: &request)
        guard let (_, response) = try? await transport(request) else { return false }
        return (200..<300).contains(response.statusCode)
    }

    // MARK: Library

    public func sections(server: URL, token: String) async throws -> [Section] {
        struct Reply: Decodable { var MediaContainer: Container }
        struct Container: Decodable { var Directory: [Directory]? }
        struct Directory: Decodable {
            var key: String; var title: String; var type: String
            var Location: [Location]?
        }
        struct Location: Decodable { var path: String }
        let reply: Reply = try await get(server.appending(path: "library/sections"), token: token)
        return (reply.MediaContainer.Directory ?? []).map {
            Section(id: $0.key, title: $0.title, type: $0.type, locations: ($0.Location ?? []).map(\.path))
        }
    }

    /// Every film in a library section, with Plex's match and the files' paths as the server sees them.
    public func films(server: URL, token: String, sectionID: String) async throws -> [PlexFilm] {
        struct Reply: Decodable { var MediaContainer: Container }
        struct Container: Decodable { var Metadata: [Item]? }
        struct Item: Decodable {
            var ratingKey: String; var title: String; var year: Int?
            var Guid: [GuidEntry]?; var Media: [Media]?
        }
        struct GuidEntry: Decodable { var id: String }
        struct Media: Decodable { var Part: [Part]?; var duration: Int? }
        struct Part: Decodable { var file: String? }
        var c = URLComponents(url: server.appending(path: "library/sections/\(sectionID)/all"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "includeGuids", value: "1")]
        let reply: Reply = try await get(c.url!, token: token, timeout: 120)
        return (reply.MediaContainer.Metadata ?? []).map { item in
            let tmdb = item.Guid?.lazy.compactMap { $0.id.hasPrefix("tmdb://") ? Int($0.id.dropFirst(7)) : nil }.first
            let versions = (item.Media ?? []).map { ($0.Part ?? []).compactMap(\.file) }.filter { !$0.isEmpty }
            let minutes = item.Media?.first?.duration.map { Int((Double($0) / 60_000).rounded()) }
            return PlexFilm(ratingKey: item.ratingKey, title: item.title, year: item.year, tmdbID: tmdb, versions: versions, minutes: minutes)
        }
    }

    /// Every episode in a TV section. The series' IDs come with the series, not the episodes.
    public func episodes(server: URL, token: String, sectionID: String) async throws -> [PlexEpisode] {
        struct Reply: Decodable { var MediaContainer: Container }
        struct Container: Decodable { var Metadata: [Item]? }
        struct Item: Decodable {
            var ratingKey: String; var title: String
            var grandparentRatingKey: String?; var grandparentTitle: String?
            var parentIndex: Int?; var index: Int?
            var Guid: [GuidEntry]?; var Media: [Media]?
        }
        struct GuidEntry: Decodable { var id: String }
        struct Media: Decodable { var Part: [Part]?; var duration: Int? }
        struct Part: Decodable { var file: String? }
        func all(type: Int) async throws -> [Item] {      // 2: series, 4: episodes
            var c = URLComponents(url: server.appending(path: "library/sections/\(sectionID)/all"), resolvingAgainstBaseURL: false)!
            c.queryItems = [URLQueryItem(name: "type", value: String(type)), URLQueryItem(name: "includeGuids", value: "1")]
            let reply: Reply = try await get(c.url!, token: token, timeout: 120)
            return reply.MediaContainer.Metadata ?? []
        }
        var ids: [String: Int] = [:]
        for series in try await all(type: 2) {
            ids[series.ratingKey] = series.Guid?.lazy.compactMap { $0.id.hasPrefix("tmdb://") ? Int($0.id.dropFirst(7)) : nil }.first
        }
        return try await all(type: 4).compactMap { item in
            guard let season = item.parentIndex, let number = item.index else { return nil }
            return PlexEpisode(series: item.grandparentTitle ?? "", seriesID: item.grandparentRatingKey.flatMap { ids[$0] }, season: season, number: number,
                               versions: (item.Media ?? []).map { ($0.Part ?? []).compactMap(\.file) }.filter { !$0.isEmpty },
                               minutes: item.Media?.first?.duration.map { Int((Double($0) / 60_000).rounded()) })
        }
    }

    /// Scan one folder of a section (`path` as the server sees it), or the whole
    /// section when `path` is nil. Returned as data: the caller runs it through the
    /// action performer, so a dry run only records it.
    public func scanRequest(server: URL, token: String, sectionID: String, path: String?) -> HTTPRequest {
        var c = URLComponents(url: server.appending(path: "library/sections/\(sectionID)/refresh"), resolvingAgainstBaseURL: false)!
        if let path { c.queryItems = [URLQueryItem(name: "path", value: path)] }
        let url = c.url!
        let shown = server.appending(path: "library/sections/\(sectionID)/refresh").absoluteString + (path.map { " (\($0))" } ?? "")
        return HTTPRequest(method: "GET", url: url, headers: headers(token: token), redactedURL: shown)
    }

    // MARK: HTTP

    func headers(token: String?) -> [String: String] {
        var h = [
            "Accept": "application/json",
            "X-Plex-Product": Self.product,
            "X-Plex-Version": version,
            "X-Plex-Client-Identifier": clientIdentifier,
            "X-Plex-Platform": "macOS",
            "X-Plex-Device-Name": Self.product,
        ]
        if let token { h["X-Plex-Token"] = token }
        return h
    }

    func apply(_ headers: [String: String], to request: inout URLRequest) {
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
    }

    private func get<T: Decodable>(_ url: URL, method: String = "GET", token: String? = nil, timeout: TimeInterval = 20) async throws -> T {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        apply(headers(token: token), to: &request)
        let (data, response) = try await transport(request)
        if response.statusCode == 401 { throw ClientError.unauthorized }
        guard (200..<300).contains(response.statusCode) else { throw ClientError.http(status: response.statusCode) }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw ClientError.decoding(String(describing: error)) }
    }
}

/// Where a new film folder is, as the Plex server sees it.
///
/// The Mac copies to `<share>/<Movies folder>/<Film>`; the server knows the same
/// folder by its own path (for example `/data/movies` inside Docker). The only safe
/// match is a library folder whose last component is the Movies folder name (case
/// ignored): a library with one folder called something else could be the Movies
/// folder or its parent. Without exactly one match the caller scans the whole
/// library, which Plex does quickly for unchanged folders.
public enum PlexScanPath {
    public static func serverPath(filmFolder: String, moviesFolder: String, locations: [String]) -> String? {
        func parts(_ path: String) -> (separator: String, trimmed: String, last: String) {
            let separator = path.contains("\\") && !path.contains("/") ? "\\" : "/"   // Windows servers
            var trimmed = path
            while trimmed.count > 1 && trimmed.hasSuffix(separator) { trimmed.removeLast() }
            return (separator, trimmed, trimmed.components(separatedBy: separator).last ?? "")
        }
        let matches = locations.map(parts).filter { $0.last.caseInsensitiveCompare(moviesFolder) == .orderedSame }
        guard matches.count == 1, let m = matches.first else { return nil }
        return m.trimmed + m.separator + filmFolder
    }
}
