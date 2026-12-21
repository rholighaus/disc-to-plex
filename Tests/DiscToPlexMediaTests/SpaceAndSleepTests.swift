@testable import DiscToPlexCore
import Foundation
import Testing
@testable import DiscToPlexMedia

@Suite("Disk space and sleep", .serialized) @MainActor
struct SpaceAndSleepTests {
    @MainActor final class Disk { var free: Int64?; init(_ free: Int64?) { self.free = free } }

    let film = TMDBMovie(id: 1, title: "Film 1", runtime: 100)
    let reader = FakeReader(titles: [DiscTitle(index: 0, durationSeconds: 6000, sizeBytes: 5_000_000_000)])   // needs 12 GB

    func disc(_ n: Int) -> DetectedDisc {
        DetectedDisc(bsdName: "disktest\(n)", volumeLabel: "SAMPLE_FILM", kind: .dvd, source: .device("/dev/rdisktest\(n)"))
    }

    func queue(_ disk: Disk, processor: FilmProcessing = GatedProcessor(), dryRun: Bool = false) throws -> JobQueue {
        let root = try makeTempDir("space")
        let config = PipelineConfig(settings: testSettings(), destinationRoot: root.appending(path: "lib"), workingFolder: root.appending(path: "work"))
        let performer: ActionPerformer = dryRun ? DryRunPerformer() : LivePerformer(removableRoots: [config.workingFolder])
        let reader = reader
        return JobQueue(freeSpace: { _ in disk.free }) {
            JobServices(reader: reader, processor: processor, lookup: nil, performer: performer, config: config)
        }
    }

    @Test func fullDiskFailsBeforeTheRipAndOffersRipAgain() async throws {
        let disk = Disk(11_000_000_000)
        let q = try queue(disk)
        let job = q.add(disc(4))
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: film)
        guard case .failed(let reason) = job.state else { Issue.record("not failed: \(job.state)"); return }
        #expect(reason.contains("Not enough disk space"))
        #expect(job.rippedFile == nil)

        disk.free = 50_000_000_000
        let again = q.add(disc(4))
        try await waitUntil { again.state == .needsConfirmation }
        #expect(again.earlierAttempt === job)
        q.ripAgain(again)
        try await waitUntil { again.rippedFile != nil }
        q.cancel(again)
    }

    @Test func waitsWhileAnEarlierFilmWillFreeSpace() async throws {
        let disk = Disk(50_000_000_000)
        let processor = GatedProcessor()
        let q = try queue(disk, processor: processor)
        let first = q.add(disc(4))
        try await waitUntil { first.state == .needsConfirmation }
        q.confirm(first, movie: film)
        try await waitUntil { processor.startedIDs == [1] }

        disk.free = 16_000_000_000          // enough for one disc, not with the first film's encode still to come
        let second = q.add(disc(5))
        try await waitUntil { second.state == .needsConfirmation }
        q.confirm(second, movie: TMDBMovie(id: 2, title: "Film 2", runtime: 100))
        #expect(second.state == .waitingToRip)
        #expect(second.waitingForSpace != nil)

        processor.releaseAll()
        try await waitUntil { second.rippedFile != nil }
        #expect(first.state == .done)
        #expect(second.waitingForSpace == nil)
        try await waitUntil { processor.startedIDs == [1, 2] }
        processor.releaseAll()
        try await waitUntil { second.state == .done }
    }

    @Test func dryRunOnlyWarns() async throws {
        let q = try queue(Disk(1), dryRun: true)
        let job = q.add(disc(4))
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: film)
        #expect(job.state == .ripping)
        #expect(job.warnings.contains { $0.contains("disk space") })
        q.cancel(job)
    }

    @Test func unknownFreeSpaceDoesNotBlock() async throws {
        let q = try queue(Disk(nil))
        let job = q.add(disc(4))
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: film)
        #expect(job.state == .ripping)
        q.cancel(job)
    }

    @Test func readsFreeSpaceForAFolderThatDoesNotExistYet() throws {
        let folder = try makeTempDir("free").appending(path: "not/there/yet")
        #expect(try #require(FreeSpace.available(at: folder)) > 0)
    }

    @Test func workingMeansRunningNotWaitingForTheUser() async throws {
        let processor = GatedProcessor()
        let q = try queue(Disk(nil), processor: processor)
        #expect(!q.isWorking)
        let job = q.add(disc(4))
        #expect(q.isWorking)                       // reading
        try await waitUntil { job.state == .needsConfirmation }
        #expect(!q.isWorking)
        q.confirm(job, movie: film)
        #expect(q.isWorking)
        try await waitUntil { processor.startedIDs == [1] }
        #expect(q.isWorking)
        processor.releaseAll()
        try await waitUntil { job.state == .done }
        #expect(!q.isWorking)
    }

    /// Asks macOS itself whether idle sleep is held off.
    @Test func blockerHoldsAndReleasesIdleSleep() throws {
        let reason = "disc-to-plex test \(UUID().uuidString)"
        func assertions() throws -> [String] {
            let p = Process(), pipe = Pipe()
            p.executableURL = URL(filePath: "/usr/bin/pmset")
            p.arguments = ["-g", "assertions"]
            p.standardOutput = pipe
            try p.run()
            let out = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(decoding: out, as: UTF8.self).split(separator: "\n").map(String.init).filter { $0.contains(reason) }
        }
        let blocker = SleepBlocker(reason: reason)
        blocker.isActive = true
        let held = try assertions()
        #expect(held.count == 1)
        #expect(held.first?.contains("PreventUserIdleSystemSleep") == true)
        blocker.isActive = false
        #expect(try assertions().isEmpty)
    }
}
