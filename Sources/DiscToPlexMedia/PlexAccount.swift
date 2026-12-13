import DiscToPlexCore
import Foundation
import Observation

/// Plex sign-in and server/library choice for Settings.
///
/// Signing in uses a PIN: the app asks plex.tv for one, opens app.plex.tv in the
/// browser, and polls once a second until the user approves it or the PIN expires
/// (1800 s, verified). Tokens go to the Keychain; nothing is pasted by hand.
@MainActor @Observable
public final class PlexAccount {
    public enum State: Equatable {
        case signedOut
        case checking
        case waiting(URL)
        case signedIn(String)
        case failed(String)
    }

    public private(set) var state: State = .signedOut
    public private(set) var servers: [PlexClient.Server] = []
    public private(set) var sections: [PlexClient.Section] = []
    public private(set) var busy = false
    public private(set) var message: String?

    @ObservationIgnored let secrets: SecretStore
    @ObservationIgnored let transport: HTTPTransport
    @ObservationIgnored let pollInterval: Duration
    @ObservationIgnored private var signInTask: Task<Void, Never>?

    public init(secrets: SecretStore, transport: @escaping HTTPTransport = HTTPTransports.urlSession,
                pollInterval: Duration = .seconds(1)) {
        self.secrets = secrets
        self.transport = transport
        self.pollInterval = pollInterval
    }

    var token: String? { (try? secrets.get(.plexToken)) ?? nil }

    /// A random id for this installation, created once; Plex lists the app under it.
    func client() throws -> PlexClient {
        var id = (try? secrets.get(.plexClientIdentifier)) ?? nil
        if id == nil {
            id = UUID().uuidString
            try secrets.set(id, for: .plexClientIdentifier)
        }
        return PlexClient(clientIdentifier: id!, transport: transport)
    }

    /// Checks the stored token (on opening Settings).
    public func refresh() async {
        guard let token else { state = .signedOut; return }
        state = .checking
        do {
            state = .signedIn(try await client().username(token: token))
        } catch PlexClient.ClientError.unauthorized {
            forgetTokens()
            state = .failed("Plex no longer accepts the sign-in. Sign in again.")
        } catch {
            // Offline or plex.tv down: keep the token.
            state = .signedIn("your Plex account")
            message = "plex.tv is not reachable just now."
        }
    }

    public func signIn(open: @escaping @MainActor (URL) -> Void) {
        signInTask?.cancel()
        signInTask = Task {
            do {
                let client = try client()
                let pin = try await client.createPin()
                let url = client.authURL(for: pin)
                state = .waiting(url)
                open(url)
                let deadline = ContinuousClock.now + .seconds(pin.expiresIn ?? 1800)
                while ContinuousClock.now < deadline {
                    try await Task.sleep(for: pollInterval)
                    if let token = try await client.checkPin(id: pin.id).authToken, !token.isEmpty {
                        try secrets.set(token, for: .plexToken)
                        state = .signedIn(try await client.username(token: token))
                        await loadServers()
                        return
                    }
                }
                state = .failed("The sign-in code expired. Try again.")
            } catch is CancellationError {
                state = token == nil ? .signedOut : state
            } catch {
                state = .failed("Sign-in failed: \(error)")
            }
        }
    }

    public func cancelSignIn() {
        signInTask?.cancel()
        signInTask = nil
        state = .signedOut
    }

    public func signOut() {
        cancelSignIn()
        forgetTokens()
        servers = []
        sections = []
    }

    private func forgetTokens() {
        try? secrets.set(nil, for: .plexToken)
        try? secrets.set(nil, for: .plexServerToken)
    }

    public func loadServers() async {
        guard let token else { return }
        busy = true
        defer { busy = false }
        do {
            servers = try await client().servers(token: token)
            message = servers.isEmpty ? "No Plex servers on this account." : nil
        } catch {
            message = "Could not list servers: \(error)"
        }
    }

    /// Finds an address that answers, stores the server's token, and returns the address.
    public func choose(_ server: PlexClient.Server) async -> URL? {
        guard let userToken = token else { return nil }
        let serverToken = server.accessToken ?? userToken
        busy = true
        defer { busy = false }
        message = "Looking for \(server.name)…"
        let client: PlexClient
        do { client = try self.client() } catch { message = "\(error)"; return nil }
        for connection in server.connections {
            guard let url = URL(string: connection.uri) else { continue }
            if await client.reachable(url, token: serverToken) {
                try? secrets.set(serverToken, for: .plexServerToken)
                message = nil
                await loadSections(server: url)
                return url
            }
        }
        message = "\(server.name) did not answer at any of its addresses. Enter its address by hand."
        return nil
    }

    public func loadSections(server: URL) async {
        guard let token = ((try? secrets.get(.plexServerToken)) ?? nil) ?? self.token else { return }
        busy = true
        defer { busy = false }
        do {
            sections = try await client().sections(server: server, token: token).filter { $0.type == "movie" }
            message = sections.isEmpty ? "This server has no film libraries." : nil
        } catch {
            sections = []
            message = "Could not list libraries: \(error)"
        }
    }
}
