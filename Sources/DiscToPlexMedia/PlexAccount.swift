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
    /// Film libraries.
    public private(set) var sections: [PlexClient.Section] = []
    public private(set) var tvSections: [PlexClient.Section] = []
    public private(set) var busy = false
    public private(set) var message: String?

    @ObservationIgnored let secrets: SecretStore
    @ObservationIgnored let transport: HTTPTransport
    @ObservationIgnored let pollInterval: Duration
    @ObservationIgnored private var signInTask: Task<Void, Never>?
    /// Goes up with every sign-in, cancel and sign-out. Whatever was still running then is
    /// outdated: it must not change what Settings shows or leave a token behind.
    @ObservationIgnored private var generation = 0

    public init(secrets: SecretStore, transport: @escaping HTTPTransport = HTTPTransports.urlSession,
                pollInterval: Duration = .seconds(1)) {
        self.secrets = secrets
        self.transport = transport
        self.pollInterval = pollInterval
    }

    private func token() async -> String? { await secrets.value(.plexToken) }

    /// A random id for this installation, created once; Plex lists the app under it.
    func client() async throws -> PlexClient {
        var id = await secrets.value(.plexClientIdentifier)
        if id == nil {
            id = UUID().uuidString
            try await secrets.write(id, for: .plexClientIdentifier)
        }
        return PlexClient(clientIdentifier: id!, transport: transport)
    }

    /// Checks the stored token (on opening Settings). Leaves a running sign-in alone.
    public func refresh() async {
        guard signInTask == nil else { return }
        let mine = generation
        state = .checking
        guard let token = await token() else {
            if mine == generation { state = .signedOut }
            return
        }
        guard mine == generation else { return }
        do {
            let name = try await client().username(token: token)
            if mine == generation { state = .signedIn(name) }
        } catch PlexClient.ClientError.unauthorized {
            guard mine == generation else { return }
            await forgetTokens()
            if mine == generation { state = .failed("Plex no longer accepts the sign-in. Sign in again.") }
        } catch {
            guard mine == generation else { return }
            // Offline or plex.tv down: keep the token.
            state = .signedIn("your Plex account")
            message = "plex.tv is not reachable just now."
        }
    }

    public func signIn(open: @escaping @MainActor (URL) -> Void) {
        signInTask?.cancel()
        generation += 1
        let mine = generation
        signInTask = Task {
            do {
                let client = try await client()
                let pin = try await client.createPin()
                guard mine == generation else { return }
                let url = client.authURL(for: pin)
                state = .waiting(url)
                open(url)
                let deadline = ContinuousClock.now + .seconds(pin.expiresIn ?? 1800)
                while ContinuousClock.now < deadline {
                    try await Task.sleep(for: pollInterval)
                    if let token = try await client.checkPin(id: pin.id).authToken, !token.isEmpty {
                        guard mine == generation else { return }
                        try await secrets.write(token, for: .plexToken)
                        // Cancelled while it was being saved. A newer sign-in can't have saved
                        // its own token yet: it reads the Keychain first, after this write.
                        guard mine == generation else { return await forgetTokens() }
                        let name = try await client.username(token: token)
                        guard mine == generation else { return }
                        state = .signedIn(name)
                        signInTask = nil
                        await loadServers()
                        return
                    }
                }
                throw SignInExpired()
            } catch {
                // Whoever cancelled (Cancel, Sign Out, a new sign-in) set the state.
                guard mine == generation else { return }
                signInTask = nil
                state = .failed(error is SignInExpired ? "The sign-in code expired. Try again." : "Sign-in failed: \(error)")
            }
        }
    }

    private struct SignInExpired: Error {}

    public func cancelSignIn() {
        generation += 1
        signInTask?.cancel()
        signInTask = nil
        state = .signedOut
        // The token may be saved already, while plex.tv is asked for the account's name.
        Task { await forgetTokens() }
    }

    public func signOut() {
        cancelSignIn()
        servers = []
        sections = []
        tvSections = []
        message = nil
    }

    private func forgetTokens() async {
        try? await secrets.write(nil, for: .plexToken)
        try? await secrets.write(nil, for: .plexServerToken)
    }

    public func loadServers() async {
        let mine = generation
        guard let token = await token(), mine == generation else { return }
        busy = true
        defer { busy = false }
        do {
            let found = try await client().servers(token: token)
            guard mine == generation else { return }
            servers = found
            message = servers.isEmpty ? "No Plex servers on this account." : nil
        } catch {
            if mine == generation { message = "Could not list servers: \(error)" }
        }
    }

    /// Finds an address that answers, stores the server's token, and returns the address.
    public func choose(_ server: PlexClient.Server) async -> URL? {
        let mine = generation
        guard let userToken = await token(), mine == generation else { return nil }
        let serverToken = server.accessToken ?? userToken
        busy = true
        defer { busy = false }
        message = "Looking for \(server.name)…"
        let client: PlexClient
        do { client = try await self.client() } catch {
            if mine == generation { message = "\(error)" }
            return nil
        }
        for connection in server.connections {
            guard let url = URL(string: connection.uri) else { continue }
            let answers = await client.reachable(url, token: serverToken)
            guard mine == generation else { return nil }
            if answers {
                try? await secrets.write(serverToken, for: .plexServerToken)
                // Signed out meanwhile: the sign-out's own deletion may have come first.
                guard mine == generation else {
                    try? await secrets.write(nil, for: .plexServerToken)
                    return nil
                }
                message = nil
                await loadSections(server: url)
                return url
            }
        }
        message = "\(server.name) did not answer at any of its addresses. Enter its address by hand."
        return nil
    }

    public func loadSections(server: URL) async {
        let mine = generation
        var stored = await secrets.value(.plexServerToken)
        if stored == nil { stored = await token() }
        guard let token = stored, mine == generation else { return }
        busy = true
        defer { busy = false }
        do {
            let found = try await client().sections(server: server, token: token)
            guard mine == generation else { return }
            sections = found.filter { $0.type == "movie" }
            tvSections = found.filter { $0.type == "show" }
            message = sections.isEmpty ? "This server has no film libraries." : nil
        } catch {
            guard mine == generation else { return }
            sections = []
            tvSections = []
            message = "Could not list libraries: \(error)"
        }
    }
}
