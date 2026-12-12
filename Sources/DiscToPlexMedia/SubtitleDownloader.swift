import DiscToPlexCore
import Foundation

/// Online subtitle source used when the disc has no usable track.
public protocol SubtitleDownloading: Sendable {
    /// Read-only: search and rank. Allowed in dry-run.
    func candidates(_ query: OpenSubtitlesClient.Query, videoFPS: Double?) async throws -> [OpenSubtitlesClient.Subtitle]
    /// Consumes download quota. Only called in live runs.
    func download(_ subtitle: OpenSubtitlesClient.Subtitle) async throws -> String
}

public enum SubtitleDownloadError: Error, Equatable {
    case notConfigured
}

/// OpenSubtitles with credentials from the Keychain; logs in once per run.
public actor OpenSubtitlesService: SubtitleDownloading {
    let client: OpenSubtitlesClient
    let username: String
    let password: String
    var session: OpenSubtitlesClient.Session?

    public init(client: OpenSubtitlesClient, username: String, password: String) {
        self.client = client
        self.username = username
        self.password = password
    }

    /// nil when the API key or login is missing.
    public static func fromSecrets(_ store: SecretStore) -> OpenSubtitlesService? {
        guard let key = try? store.get(.openSubtitlesAPIKey), !key.isEmpty,
              let user = try? store.get(.openSubtitlesUsername), !user.isEmpty,
              let pass = try? store.get(.openSubtitlesPassword), !pass.isEmpty else { return nil }
        return OpenSubtitlesService(client: OpenSubtitlesClient(apiKey: key), username: user, password: pass)
    }

    public func candidates(_ query: OpenSubtitlesClient.Query, videoFPS: Double?) async throws -> [OpenSubtitlesClient.Subtitle] {
        OpenSubtitlesClient.rank(try await client.search(query, host: session?.host ?? OpenSubtitlesClient.defaultHost), query: query, videoFPS: videoFPS)
    }

    public func download(_ subtitle: OpenSubtitlesClient.Subtitle) async throws -> String {
        if session == nil { session = try await client.login(username: username, password: password) }
        return try await client.download(fileID: subtitle.fileID, session: session!)
    }
}
