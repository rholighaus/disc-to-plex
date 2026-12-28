import Foundation

/// The optional Home Assistant webhook (`POST /api/webhook/<id>`, JSON body).
///
/// Home Assistant answers 200 to almost every webhook request, including unknown
/// ids, so a 200 only proves that HA was reached (docs/DECISIONS.md).
public enum HomeAssistantWebhook {
    public struct Event: Sendable, Equatable, Encodable {
        public enum Kind: String, Sendable, Encodable { case filmDone = "film_done", filmFailed = "film_failed",
                                                              episodeDone = "episode_done", episodeFailed = "episode_failed", test }
        public var event: Kind
        public var title: String?
        public var year: Int?
        public var tmdbID: Int?
        /// Episodes only; `title`, `year` and `tmdb_id` are then the series'.
        public var season: Int?
        public var episode: Int?
        public var episodeTitle: String?
        public var path: String?
        public var reason: String?
        public var dryRun: Bool

        public init(event: Kind, title: String? = nil, year: Int? = nil, tmdbID: Int? = nil,
                    path: String? = nil, reason: String? = nil, dryRun: Bool) {
            self.event = event; self.title = title; self.year = year; self.tmdbID = tmdbID
            self.path = path; self.reason = reason; self.dryRun = dryRun
        }

        enum CodingKeys: String, CodingKey {
            case event, title, year, path, reason, season, episode
            case episodeTitle = "episode_title"
            case tmdbID = "tmdb_id"
            case dryRun = "dry_run"
        }
    }

    public enum URLError: Error, Equatable, CustomStringConvertible {
        case invalid
        public var description: String {
            "Enter the full webhook URL, for example http://homeassistant.local:8123/api/webhook/disc-to-plex."
        }
    }

    /// Accepts `http(s)://host[:port]/api/webhook/<id>`.
    public static func validate(_ string: String) throws -> URL {
        guard let url = URL(string: string.trimmingCharacters(in: .whitespaces)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host() != nil else { throw URLError.invalid }
        let parts = url.path().split(separator: "/")
        guard parts.count == 3, parts[0] == "api", parts[1] == "webhook", !parts[2].isEmpty else { throw URLError.invalid }
        return url
    }

    /// The webhook id works like a password, so logs show it as "…".
    public static func request(url: URL, event: Event) throws -> HTTPRequest {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        c.path = ""
        c.query = nil
        c.user = nil
        c.password = nil
        return HTTPRequest(method: "POST", url: url, headers: ["Content-Type": "application/json"],
                           body: try encoder.encode(event), redactedURL: (c.string ?? "") + "/api/webhook/… (\(event.event.rawValue))")
    }
}
