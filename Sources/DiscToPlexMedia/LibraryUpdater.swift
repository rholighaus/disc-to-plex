import DiscToPlexCore
import Foundation

/// What happens after a film is in the library (Plex scan, Home Assistant) or a job
/// fails (Home Assistant). Returns notes for the job; failures here never fail a job.
public protocol LibraryNotifying: Sendable {
    func filmAdded(movie: TMDBMovie, videoPath: URL) async -> [String]
    func jobFailed(movie: TMDBMovie?, label: String, reason: String) async -> [String]
}

public struct PlexTarget: Sendable, Equatable {
    public var serverURL: URL
    public var token: String
    public var sectionID: String
    public var clientIdentifier: String

    public init(serverURL: URL, token: String, sectionID: String, clientIdentifier: String) {
        self.serverURL = serverURL
        self.token = token
        self.sectionID = sectionID
        self.clientIdentifier = clientIdentifier
    }

    /// From settings and Keychain; nil until the user has signed in and picked a library.
    public static func from(_ settings: Settings.Plex, secrets: SecretStore) -> PlexTarget? {
        guard let url = URL(string: settings.serverURL), url.scheme != nil,
              let section = settings.librarySectionID,
              let id = (try? secrets.get(.plexClientIdentifier)) ?? nil,
              let token = ((try? secrets.get(.plexServerToken)) ?? nil) ?? ((try? secrets.get(.plexToken)) ?? nil)
        else { return nil }
        return PlexTarget(serverURL: url, token: token, sectionID: section, clientIdentifier: id)
    }
}

public struct LibraryUpdater: LibraryNotifying {
    let performer: ActionPerformer
    let plex: PlexTarget?
    let webhook: URL?
    /// Name of the folder holding the film folders (see `Settings.Destination.libraryFolderName`).
    let libraryFolderName: String?
    let transport: HTTPTransport

    public init(performer: ActionPerformer, plex: PlexTarget?, webhook: URL?, libraryFolderName: String?,
                transport: @escaping HTTPTransport = HTTPTransports.urlSession) {
        self.performer = performer
        self.plex = plex
        self.webhook = webhook
        self.libraryFolderName = libraryFolderName
        self.transport = transport
    }

    public func filmAdded(movie: TMDBMovie, videoPath: URL) async -> [String] {
        var notes: [String] = []
        if let plex { notes.append(await scan(plex, filmFolder: videoPath.deletingLastPathComponent().lastPathComponent)) }
        else { notes.append("Plex: not set up, so no library scan. Sign in under Settings → Plex.") }
        if let webhook {
            notes += await send(webhook, .init(event: .filmDone, title: movie.title, year: movie.year, tmdbID: movie.id,
                                               path: videoPath.path, dryRun: performer.isDryRun))
        }
        return notes
    }

    public func jobFailed(movie: TMDBMovie?, label: String, reason: String) async -> [String] {
        guard let webhook else { return [] }
        return await send(webhook, .init(event: .filmFailed, title: movie?.title ?? label, year: movie?.year, tmdbID: movie?.id,
                                         reason: reason, dryRun: performer.isDryRun))
    }

    /// Partial scan of the film's folder when the server-side path is certain, else the whole library.
    func scan(_ plex: PlexTarget, filmFolder: String) async -> String {
        let client = PlexClient(clientIdentifier: plex.clientIdentifier, transport: transport)
        var path: String?
        do {
            // Reading the library's folders is read-only, so it happens in dry-run too.
            let sections = try await client.sections(server: plex.serverURL, token: plex.token)
            if let section = sections.first(where: { $0.id == plex.sectionID }), let libraryFolderName {
                path = PlexScanPath.serverPath(filmFolder: filmFolder, moviesFolder: libraryFolderName, locations: section.locations)
            }
        } catch {
            // Still try the scan: it may work even if the listing didn't.
        }
        let request = client.scanRequest(server: plex.serverURL, token: plex.token, sectionID: plex.sectionID, path: path)
        do {
            try await performer.perform(.http(request))
            let what = path.map { "folder \($0)" } ?? "the whole library"
            return performer.isDryRun ? "Plex: would scan \(what)." : "Plex: scanning \(what)."
        } catch {
            return "Plex scan failed: \(error). The film is in the library; Plex will find it at its next scheduled scan."
        }
    }

    func send(_ url: URL, _ event: HomeAssistantWebhook.Event) async -> [String] {
        do {
            try await performer.perform(.http(try HomeAssistantWebhook.request(url: url, event: event)))
            return performer.isDryRun ? ["Home Assistant: would send \(event.event.rawValue)."] : []
        } catch {
            return ["Home Assistant webhook failed: \(error)"]
        }
    }
}
