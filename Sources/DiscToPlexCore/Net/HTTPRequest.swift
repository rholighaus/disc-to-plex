import Foundation

/// An HTTP request with side effects, as data, so it can be logged, recorded in
/// dry-run and compared in tests. Tokens go in `headers` or the URL; logs show
/// only `method` and `redactedURL`.
public struct HTTPRequest: Sendable, Equatable {
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: Data?
    public var redactedURL: String

    public init(method: String, url: URL, headers: [String: String] = [:], body: Data? = nil, redactedURL: String? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.redactedURL = redactedURL ?? HTTPRequest.redact(url)
    }

    public var urlRequest: URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = method
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = body
        return request
    }

    /// Drops the query, which is where tokens usually travel.
    public static func redact(_ url: URL) -> String {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "…" }
        let hadQuery = c.query != nil
        c.query = nil
        c.fragment = nil
        c.user = nil
        c.password = nil
        return (c.string ?? "") + (hadQuery ? "?…" : "")
    }
}

public typealias HTTPTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

public enum HTTPTransports {
    public static let urlSession: HTTPTransport = { request in
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}
