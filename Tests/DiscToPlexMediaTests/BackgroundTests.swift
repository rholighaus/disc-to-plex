@testable import DiscToPlexCore
import Foundation
import Testing
@testable import DiscToPlexMedia

/// A Keychain that waits for an answer, like macOS's permission question.
final class StuckSecrets: SecretStore, @unchecked Sendable {
    let gate = DispatchSemaphore(value: 0)
    func get(_ key: SecretKey) throws -> String? { gate.wait(); return "KEY" }
    func set(_ value: String?, for key: SecretKey) throws {}
}

@Suite("Background work", .serialized) @MainActor
struct BackgroundTests {
    func disc(_ n: Int) -> DetectedDisc {
        DetectedDisc(bsdName: "disktest\(n)", volumeLabel: "FILM_\(n)", kind: .dvd, source: .device("/dev/rdisktest\(n)"))
    }

    func services(_ name: String) throws -> JobServices {
        let root = try makeTempDir(name)
        let config = PipelineConfig(settings: testSettings(), destinationRoot: root.appending(path: "lib"), workingFolder: root.appending(path: "work"))
        return JobServices(reader: FakeReader(), processor: GatedProcessor(), lookup: nil,
                           performer: LivePerformer(removableRoots: [config.workingFolder]), config: config)
    }

    /// The main actor keeps running while the Keychain waits; the job then gets its TMDB lookup.
    @Test func aWaitingKeychainHoldsOnlyTheJob() async throws {
        let secrets = StuckSecrets()
        let basic = try services("stuck-keychain")
        let q = JobQueue {
            var s = basic
            s.complete = {
                await BackgroundWork.withKeychain {
                    var full = basic
                    if (try? secrets.get(.tmdbCredential)) != nil { full.lookup = FakeLookup() }
                    return full
                }
            }
            return s
        }
        let job = q.add(disc(1))
        try await Task.sleep(for: .milliseconds(100))
        #expect(job.state == .reading && job.step.contains("Keychain"))
        secrets.gate.signal()
        try await waitUntil { job.state == .needsConfirmation }
        #expect(!job.matches.isEmpty)
    }

    @Test func cancelledWhileTheKeychainWaits() async throws {
        let secrets = StuckSecrets()
        let basic = try services("stuck-cancel")
        let q = JobQueue {
            var s = basic
            s.complete = { await BackgroundWork.withKeychain { _ = try? secrets.get(.tmdbCredential); return basic } }
            return s
        }
        let job = q.add(disc(1))
        try await Task.sleep(for: .milliseconds(50))
        q.cancel(job)
        try await waitUntil { !q.isBusy }
        secrets.gate.signal()
        try await Task.sleep(for: .milliseconds(100))
        #expect(job.state == .cancelled && job.discInfo == nil)
    }

    /// Requests made during a check collapse into one, and the outdated answer is dropped.
    @Test func onlyTheNewestCheckCounts() async throws {
        var seen: [Int] = []
        let check = LatestCheck<Int> { seen.append($0) }
        let (gate, open) = AsyncStream<Void>.makeStream()
        var started = false
        check.request { @MainActor in started = true; for await _ in gate { break }; return 1 }
        try await waitUntil { started }
        check.request { 2 }
        check.request { 3 }
        open.yield()
        try await waitUntil { !seen.isEmpty }
        #expect(seen == [3])
        check.request { 4 }
        try await waitUntil { seen == [3, 4] }
    }

    @Test func theTitleWindowStaysOnItsDisc() async throws {
        let s = try services("confirming")
        let q = JobQueue { s }
        // Like the app: every disc that becomes ready asks for the window.
        q.onChange = { job in if job.state.needsUser { q.startConfirming(job) } }
        let a = q.add(disc(1)), b = q.add(disc(2)), c = q.add(disc(3))
        try await waitUntil { [a, b, c].allSatisfy { $0.state == .needsConfirmation } }
        q.startConfirming(b, replacing: true)            // "Confirm…" in the second row
        #expect(q.confirming === b)
        q.startConfirming(a)                             // another disc becoming ready
        #expect(q.confirming === b)
        q.cancel(c)                                      // and one that goes away
        #expect(q.confirming === b)
        q.confirm(b, movie: TMDBMovie(id: 2, title: "B", runtime: 100))
        #expect(q.confirming === a)                      // then the next in line
        q.stopConfirming()
        #expect(q.confirming == nil && a.state == .needsConfirmation)
        q.startConfirming(a)
        q.cancel(a)
        #expect(q.confirming == nil)                     // nothing left: the window closes
        try await waitUntil { b.state == .processing }
        q.cancel(b)
    }

    /// A dead share must hold only the job: with the library queue blocked, the main actor
    /// goes on and the rip hasn't started.
    @Test func theDuplicateCheckIsOffTheMainThread() async throws {
        let s = try services("dead-share")
        let q = JobQueue { s }
        let job = q.add(disc(1))
        try await waitUntil { job.state == .needsConfirmation }
        let gate = DispatchSemaphore(value: 0)
        BackgroundWork.files.async(flags: .barrier) { gate.wait() }
        q.confirm(job, movie: TMDBMovie(id: 1, title: "A", runtime: 100))
        try await Task.sleep(for: .milliseconds(200))
        #expect(job.state == .ripping && job.step == "Checking the library")
        gate.signal()
        try await waitUntil { job.state == .processing }
        q.cancel(job)
    }

    @Test func keychainCallsRunOneAtATime() async throws {
        let secrets = CountingSecrets()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask { _ = await secrets.value(.plexToken) }
                group.addTask { try? await secrets.write("x", for: .plexToken) }
                group.addTask { await BackgroundWork.withKeychain { _ = try? secrets.get(.tmdbCredential) } }
            }
        }
        #expect(secrets.calls == 12 && secrets.mostAtOnce == 1)
    }

    @Test func savingNeverWipesWhatWasNotShown() async throws {
        let secrets = RefusingSecrets(refused: .homeAssistantWebhookURL)
        try secrets.set("http://ha.test/api/webhook/OLD", for: .homeAssistantWebhookURL)
        try secrets.set("KEY", for: .tmdbCredential)
        let drafts = SecretDrafts([.homeAssistantWebhookURL, .tmdbCredential], secrets: secrets)
        try await drafts.save()                                  // before loading
        #expect(!drafts.isLoaded && secrets.held[.tmdbCredential] == "KEY")
        let refused = await drafts.load()
        #expect(drafts.isLoaded && Array(refused.keys) == [.homeAssistantWebhookURL])
        #expect(drafts.text[.tmdbCredential] == "KEY")
        try await drafts.save()                                  // the refused one shows empty
        #expect(secrets.held[.homeAssistantWebhookURL] == "http://ha.test/api/webhook/OLD")
        drafts.text[.homeAssistantWebhookURL] = " http://ha.test/api/webhook/NEW\n"
        drafts.text[.tmdbCredential] = ""                        // cleared on purpose
        try await drafts.save()
        #expect(secrets.held == [.homeAssistantWebhookURL: "http://ha.test/api/webhook/NEW"])
    }
}

final class CountingSecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var running = 0
    private(set) var calls = 0, mostAtOnce = 0
    private func call() {
        lock.withLock { running += 1; calls += 1; mostAtOnce = max(mostAtOnce, running) }
        Thread.sleep(forTimeInterval: 0.01)
        lock.withLock { running -= 1 }
    }
    func get(_ key: SecretKey) throws -> String? { call(); return nil }
    func set(_ value: String?, for key: SecretKey) throws { call() }
}

/// Refuses to show one key, as after "Deny".
final class RefusingSecrets: SecretStore, @unchecked Sendable {
    struct Denied: Error {}
    let refused: SecretKey
    private let lock = NSLock()
    private var values: [SecretKey: String] = [:]
    init(refused: SecretKey) { self.refused = refused }
    var held: [SecretKey: String] { lock.withLock { values } }
    func get(_ key: SecretKey) throws -> String? {
        if key == refused { throw Denied() }
        return held[key]
    }
    func set(_ value: String?, for key: SecretKey) throws { lock.withLock { values[key] = value } }
}
