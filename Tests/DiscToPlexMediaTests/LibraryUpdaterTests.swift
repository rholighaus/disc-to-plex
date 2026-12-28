@testable import DiscToPlexCore
import Foundation
import Testing
@testable import DiscToPlexMedia

/// A fake Plex server / Home Assistant: answers by path, records every request.
final class FakeHTTP: @unchecked Sendable {
    let lock = NSLock()
    private var log: [URLRequest] = []
    var sectionsJSON = #"{"MediaContainer":{"Directory":[{"key":"1","type":"movie","title":"Films","Location":[{"path":"/data/Movies"}]}]}}"#
    var status = 200
    var requests: [URLRequest] { lock.withLock { log } }

    var transport: HTTPTransport {
        { [self] request in
            lock.withLock { log.append(request) }
            let url = request.url!
            let body: String
            switch url.path {
            case "/library/sections": body = sectionsJSON
            case "/api/v2/pins": body = #"{"id":7,"code":"c0de","expiresIn":1800,"authToken":null}"#
            case "/api/v2/pins/7":
                // Approved on the second poll.
                let polls = lock.withLock { log.filter { $0.url?.path == "/api/v2/pins/7" }.count }
                body = polls >= 2 ? #"{"id":7,"code":"c0de","authToken":"USERTOKEN"}"# : #"{"id":7,"code":"c0de","authToken":null}"#
            case "/api/v2/user": body = #"{"username":"someone"}"#
            case "/api/v2/resources":
                body = #"[{"name":"Home","provides":"server","clientIdentifier":"s1","accessToken":"SRVTOKEN","connections":[{"uri":"http://plex.test:32400","local":true,"relay":false}]}]"#
            default: body = ""
            }
            let code = url.path.hasPrefix("/api/v2") || url.path == "/library/sections" || url.path == "/identity" ? 200 : status
            return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
        }
    }
}

@Suite("LibraryUpdater")
struct LibraryUpdaterTests {
    let movie = TMDBMovie(id: 7, title: "Film", releaseDate: "2020-01-01")
    let video = URL(filePath: "/Volumes/media/Movies/Film (2020) {tmdb-7}/Film (2020) {tmdb-7}.mkv")
    let plex = PlexTarget(serverURL: URL(string: "http://plex.test:32400")!, token: "SRVTOKEN", sectionID: "1", clientIdentifier: "CID")
    let webhook = URL(string: "http://ha.test:8123/api/webhook/SECRET")!

    @Test func dryRunRecordsPartialScanAndWebhook() async throws {
        let http = FakeHTTP()
        let performer = DryRunPerformer()
        let updater = LibraryUpdater(performer: performer, plex: plex, webhook: webhook, libraryFolderName: "Movies", transport: http.transport)
        let notes = await updater.added(.film(movie), videoPath: video)
        #expect(notes == ["Plex: would scan folder /data/Movies/Film (2020) {tmdb-7}.", "Home Assistant: would send film_done."])
        // Only the read-only library listing went out; the scan and webhook were only recorded.
        #expect(http.requests.map { $0.url!.path } == ["/library/sections"])
        guard case .http(let scan) = performer.log.actions[0], case .http(let hook) = performer.log.actions[1] else {
            Issue.record("expected two HTTP actions"); return
        }
        #expect(scan.url.query()?.contains("path=/data/Movies/Film%20(2020)%20%7Btmdb-7%7D") == true)
        #expect(hook.method == "POST" && hook.url == webhook)
        #expect(!performer.log.actions.description.contains("SECRET") && !performer.log.actions.description.contains("SRVTOKEN"))
    }

    @Test func liveScanAndFallbackToWholeLibrary() async throws {
        let http = FakeHTTP()
        http.sectionsJSON = #"{"MediaContainer":{"Directory":[{"key":"1","type":"movie","title":"Films","Location":[{"path":"/data/media"}]}]}}"#
        let performer = LivePerformer(removableRoots: [], transport: http.transport)
        let notes = await LibraryUpdater(performer: performer, plex: plex, webhook: nil, libraryFolderName: "Movies", transport: http.transport)
            .added(.film(movie), videoPath: video)
        #expect(notes == ["Plex: scanning the whole library."])
        let scan = try #require(http.requests.last)
        #expect(scan.url?.absoluteString == "http://plex.test:32400/library/sections/1/refresh")
        #expect(scan.value(forHTTPHeaderField: "X-Plex-Token") == "SRVTOKEN")
    }

    @Test func failuresBecomeNotes() async throws {
        let http = FakeHTTP()
        http.status = 500
        let performer = LivePerformer(removableRoots: [], transport: http.transport)
        let updater = LibraryUpdater(performer: performer, plex: plex, webhook: webhook, libraryFolderName: "Movies", transport: http.transport)
        let notes = await updater.added(.film(movie), videoPath: video)
        #expect(notes.count == 2)
        #expect(notes[0].hasPrefix("Plex scan failed: httpStatus(500)"))
        #expect(notes[1].hasPrefix("Home Assistant webhook failed"))
        let failed = await updater.jobFailed(nil, label: "SAMPLE_DISC", reason: "Rip failed")
        #expect(failed.count == 1)
        let body = try #require(http.requests.last?.httpBody)
        #expect(String(decoding: body, as: UTF8.self) == #"{"dry_run":false,"event":"film_failed","reason":"Rip failed","title":"SAMPLE_DISC"}"#)
    }

    @Test func withoutPlexOrWebhook() async {
        let notes = await LibraryUpdater(performer: DryRunPerformer(), plex: nil, webhook: nil, libraryFolderName: "Movies")
            .added(.film(movie), videoPath: video)
        #expect(notes.count == 1 && notes[0].hasPrefix("Plex: not set up"))
        #expect(await LibraryUpdater(performer: DryRunPerformer(), plex: nil, webhook: nil, libraryFolderName: "Movies")
            .jobFailed(nil, label: "x", reason: "y").isEmpty)
    }

    @Test func targetNeedsSignInAndLibrary() throws {
        let secrets = InMemorySecretStore()
        var s = Settings.Plex()
        s.serverURL = "http://plex.test:32400"
        #expect(PlexTarget.from(s, secrets: secrets) == nil)
        s.librarySectionID = "1"
        try secrets.set("CID", for: .plexClientIdentifier)
        try secrets.set("USER", for: .plexToken)
        #expect(PlexTarget.from(s, secrets: secrets)?.token == "USER")
        try secrets.set("SERVER", for: .plexServerToken)
        #expect(PlexTarget.from(s, secrets: secrets)?.token == "SERVER")
    }
}

@Suite("LibraryUpdater, episodes")
struct EpisodeUpdaterTests {
    @Test func scansTheSeriesFolderAndTellsHomeAssistant() async throws {
        let http = FakeHTTP(), performer = DryRunPerformer()
        http.sectionsJSON = #"{"MediaContainer":{"Directory":[{"key":"2","type":"show","title":"TV","Location":[{"path":"/data/TV"}]}]}}"#
        let updater = LibraryUpdater(performer: performer, plex: PlexTarget(serverURL: URL(string: "http://plex.test:32400")!, token: "T", sectionID: "2", clientIdentifier: "C"),
                                     webhook: URL(string: "http://ha.test/api/webhook/x")!, libraryFolderName: "TV", transport: http.transport)
        let item = LibraryItem.episode(FakeSeriesLookup.series, FakeSeriesLookup.season[1])
        let video = URL(filePath: "/Volumes/TV").appending(path: item.videoPath(Settings()))
        let notes = await updater.added(item, videoPath: video)
        #expect(notes == ["Plex: would scan folder /data/TV/Show (1983) {tmdb-55}.", "Home Assistant: would send episode_done."])
        guard case .http(let hook) = performer.log.actions[1] else { Issue.record("no webhook"); return }
        let json = try #require(try JSONSerialization.jsonObject(with: hook.body!) as? [String: Any])
        #expect(json["season"] as? Int == 1 && json["episode"] as? Int == 2 && json["episode_title"] as? String == "E2" && json["title"] as? String == "Show")
    }
}

@Suite("Eject safety")
struct EjectSafetyTests {
    @Test func onlyOpticalDiscsAreEjected() async {
        #expect(!LivePerformer.isOpticalDisc("disk0"))          // the internal SSD (read-only check)
        #expect(!LivePerformer.isOpticalDisc("disk999"))
        await #expect(throws: ActionError.refusedNotOpticalDisc("disk999")) {
            try await LivePerformer(removableRoots: []).perform(.eject(device: "disk999"))
        }
    }
}

@Suite("PlexAccount", .serialized) @MainActor
struct PlexAccountTests {
    @Test func signInPollsUntilApprovedThenListsServers() async throws {
        let http = FakeHTTP()
        let secrets = InMemorySecretStore()
        let account = PlexAccount(secrets: secrets, transport: http.transport, pollInterval: .milliseconds(5))
        var opened: URL?
        account.signIn { opened = $0 }
        try await waitUntil { if case .signedIn = account.state { return true } else { return false } }
        #expect(account.state == .signedIn("someone"))
        #expect(opened?.absoluteString.hasPrefix("https://app.plex.tv/auth#?clientID=") == true)
        #expect(try secrets.get(.plexToken) == "USERTOKEN")
        #expect(try secrets.get(.plexClientIdentifier) != nil)
        try await waitUntil { !account.servers.isEmpty }
        let url = await account.choose(account.servers[0])
        #expect(url?.absoluteString == "http://plex.test:32400")
        #expect(try secrets.get(.plexServerToken) == "SRVTOKEN")
        #expect(account.sections.map(\.title) == ["Films"])
        account.signOut()
        #expect(account.state == .signedOut)
        try await waitUntil { (try? secrets.get(.plexToken)) == nil && (try? secrets.get(.plexServerToken)) == nil }
    }

    @Test func deadTokenSignsOut() async throws {
        let secrets = InMemorySecretStore()
        try secrets.set("OLD", for: .plexToken)
        let account = PlexAccount(secrets: secrets, transport: { request in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        })
        await account.refresh()
        guard case .failed = account.state else { Issue.record("expected failed, got \(account.state)"); return }
        #expect(try secrets.get(.plexToken) == nil)
    }

    /// An account whose requests for `path` wait until `open()`, then get the fake's answer.
    func gated(_ path: String, secrets: SecretStore) -> (account: PlexAccount, waiting: () -> Bool, open: () -> Void) {
        let http = FakeHTTP(), gate = HTTPGate()
        let account = PlexAccount(secrets: secrets, transport: { request in
            if request.url?.path == path { await gate.wait() }
            return try await http.transport(request)
        }, pollInterval: .milliseconds(5))
        return (account, { gate.isWaiting }, { gate.open() })
    }

    @Test func signOutDuringARefreshStays() async throws {
        let secrets = InMemorySecretStore()
        try secrets.set("USERTOKEN", for: .plexToken)
        let (account, waiting, open) = gated("/api/v2/user", secrets: secrets)
        let refresh = Task { await account.refresh() }
        try await waitUntil { waiting() }
        #expect(account.state == .checking)
        account.signOut()
        open()
        await refresh.value
        #expect(account.state == .signedOut)
        try await waitUntil { (try? secrets.get(.plexToken)) == nil }
    }

    @Test func signOutWhileServersLoadLeavesNoneBehind() async throws {
        let secrets = InMemorySecretStore()
        try secrets.set("USERTOKEN", for: .plexToken)
        let (account, waiting, open) = gated("/api/v2/resources", secrets: secrets)
        let load = Task { await account.loadServers() }
        try await waitUntil { waiting() }
        account.signOut()
        open()
        await load.value
        #expect(account.servers.isEmpty && account.message == nil && !account.busy)
    }

    /// URLSession answers a cancel with `URLError.cancelled`, not `CancellationError`.
    @Test func cancellingARequestIsNotAnError() async throws {
        let gate = HTTPGate(), http = FakeHTTP()
        let account = PlexAccount(secrets: InMemorySecretStore(), transport: { request in
            if request.url?.path == "/api/v2/pins/7" { await gate.wait(); throw URLError(.cancelled) }
            return try await http.transport(request)
        }, pollInterval: .milliseconds(5))
        account.signIn { _ in }
        try await waitUntil { gate.isWaiting }
        account.cancelSignIn()
        gate.open()
        try await Task.sleep(for: .milliseconds(100))
        #expect(account.state == .signedOut)
    }

    @Test func cancellingWhileTheTokenIsSavedKeepsNothing() async throws {
        let secrets = SlowTokenSecrets()
        let account = PlexAccount(secrets: secrets, transport: FakeHTTP().transport, pollInterval: .milliseconds(5))
        account.signIn { _ in }
        try await waitUntil { secrets.isSaving }
        account.cancelSignIn()
        secrets.gate.signal()
        // Deleted by the cancel and again by the outdated sign-in, in either case after the save.
        try await waitUntil { secrets.tokenWrites == ["USERTOKEN", nil, nil] }
        #expect(account.state == .signedOut)
        #expect(try secrets.get(.plexToken) == nil)
    }

    /// The token is saved, but plex.tv hasn't answered with the account's name yet.
    @Test func cancellingAfterTheTokenIsSavedDeletesIt() async throws {
        let secrets = InMemorySecretStore()
        let (account, waiting, open) = gated("/api/v2/user", secrets: secrets)
        account.signIn { _ in }
        try await waitUntil { waiting() }
        #expect(try secrets.get(.plexToken) == "USERTOKEN")
        account.cancelSignIn()
        open()
        try await waitUntil { (try? secrets.get(.plexToken)) == nil }
        await account.refresh()
        #expect(account.state == .signedOut)
    }

    @Test func reopeningSettingsLeavesASignInAlone() async throws {
        let (account, waiting, open) = gated("/api/v2/pins/7", secrets: InMemorySecretStore())
        account.signIn { _ in }
        try await waitUntil { waiting() }
        await account.refresh()
        guard case .waiting = account.state else { Issue.record("expected waiting, got \(account.state)"); return }
        open()
        try await waitUntil { account.state == .signedIn("someone") }
    }
}

final class HTTPGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    var isWaiting: Bool { lock.withLock { !waiters.isEmpty } }
    func wait() async {
        await withCheckedContinuation { c in
            let go = lock.withLock { if !opened { waiters.append(c) }; return opened }
            if go { c.resume() }
        }
    }
    func open() {
        let ready = lock.withLock { opened = true; defer { waiters = [] }; return waiters }
        ready.forEach { $0.resume() }
    }
}

/// Saving a Plex token waits for the gate, like macOS's permission question.
final class SlowTokenSecrets: SecretStore, @unchecked Sendable {
    let gate = DispatchSemaphore(value: 0)
    private let inner = InMemorySecretStore(), lock = NSLock()
    private var saving = false, writes: [String?] = []
    var isSaving: Bool { lock.withLock { saving } }
    var tokenWrites: [String?] { lock.withLock { writes } }
    func get(_ key: SecretKey) throws -> String? { try inner.get(key) }
    func set(_ value: String?, for key: SecretKey) throws {
        if key == .plexToken, value != nil { lock.withLock { saving = true }; gate.wait() }
        try inner.set(value, for: key)
        if key == .plexToken { lock.withLock { writes.append(value) } }
    }
}
