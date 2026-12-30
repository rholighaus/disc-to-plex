@testable import DiscToPlexCore
import Foundation
import Testing
@testable import DiscToPlexMedia

/// A drive the test steers: it reports what it is told to and ends when released.
final class SteeredReader: DiscReading, @unchecked Sendable {
    private let lock = NSLock()
    private var report: (@Sendable (RipProgress) -> Void)?
    private var folder: URL?
    private var held: Bool
    private var log = 0
    let holdsInfo: Bool
    init(holdsInfo: Bool = false) { (self.holdsInfo, held) = (holdsInfo, true) }
    var rips: Int { lock.withLock { log } }
    func release() { lock.withLock { held = false } }
    func send(_ p: RipProgress) { lock.withLock { report }?(p) }
    func grow(to size: Int) throws { try Data(count: size).write(to: lock.withLock { folder! }.appending(path: "title_t00.mkv")) }
    private func hold() async throws { while lock.withLock({ held }) { try await Task.sleep(for: .milliseconds(5)) } }

    func info(_ source: MakeMKVArguments.Source, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> DiscInfo {
        lock.withLock { report = onProgress }
        if holdsInfo { try await hold() }
        return try await FakeReader().info(source, onProgress: nil)
    }
    func rip(_ source: MakeMKVArguments.Source, title: Int, into folder: URL, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        lock.withLock { report = onProgress; self.folder = folder; log += 1 }
        try await hold()
        try grow(to: 9)
        return folder.appending(path: "title_t00.mkv")
    }
}

@Suite("A drive without progress", .serialized) @MainActor
struct RipStallTests {
    func queue(_ name: String, _ reader: SteeredReader, limit: Duration = .milliseconds(400)) throws -> JobQueue {
        let root = try makeTempDir(name), work = root.appending(path: "work"), lib = root.appending(path: "lib")
        try FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
        let config = PipelineConfig(settings: testSettings(), destinationRoot: lib, workingFolder: work)
        let q = JobQueue { JobServices(reader: reader, processor: GatedProcessor(), lookup: nil, performer: LivePerformer(removableRoots: [work]),
                                       config: config, destination: RecordingDestination(lib)) }
        q.stallLimit = limit
        return q
    }

    func startRip(_ q: JobQueue, _ reader: SteeredReader) async throws -> Job {
        let job = q.add(DetectedDisc(bsdName: "disktest4", volumeLabel: "FILM", kind: .dvd, source: .device("/dev/rdisktest4")))
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: TMDBMovie(id: 7, title: "Film", releaseDate: "2001-01-01", runtime: 100))
        try await waitUntil { reader.rips == 1 }
        return job
    }

    @Test func warnsRecoversAndWarnsAgain() async throws {
        let reader = SteeredReader(), q = try queue("stall", reader)
        q.stallNoticeGap = .zero
        var told: [String] = []
        q.onStall = { told.append($0.stall ?? "") }
        let job = try await startRip(q, reader)
        reader.send(RipProgress(step: "Saving", fraction: 0.3))
        reader.send(RipProgress(step: "Saving", fraction: 0.3, message: "Title #2 was added"))
        reader.send(RipProgress(step: "Saving", fraction: 0.3, message: "Read error at sector 5"))
        try await waitUntil { job.stall != nil }
        #expect(job.stall?.contains("cancel this film") == true && job.stall?.hasSuffix("MakeMKV said: Read error at sector 5") == true)
        #expect(job.state == .ripping && job.progress == 0.3)       // only a warning
        try await Task.sleep(for: .milliseconds(600))
        #expect(told.count == 1)                                    // once per stall

        try reader.grow(to: 5)                                      // the file grows, MakeMKV says nothing
        try await waitUntil { job.stall == nil }
        try await waitUntil { job.stall != nil }
        #expect(told.count == 2)
        reader.send(RipProgress(step: "Saving", fraction: 0.3, current: 0.1))
        try await waitUntil { job.stall == nil }

        try await waitUntil { job.stall != nil }
        reader.release()
        try await waitUntil { job.rippedFile != nil }
        #expect(job.stall == nil && job.warnings.isEmpty)
        q.cancel(job)
    }

    /// A drive that creeps along would otherwise ring every few minutes all night.
    @Test func notifiesOnlyOncePerGap() async throws {
        let reader = SteeredReader(), q = try queue("stall-gap", reader, limit: .milliseconds(200))
        var told = 0
        q.onStall = { _ in told += 1 }
        let job = try await startRip(q, reader)
        for n in 1...3 {
            try await waitUntil { job.stall != nil }                // the row says it every time
            try reader.grow(to: n)
            try await waitUntil { job.stall == nil }
        }
        #expect(told == 1)
        q.cancel(job)
        try await waitUntil { !q.isBusy }
    }

    /// Held back at first, but a stall that lasts must not stay secret.
    @Test func aLastingStallIsToldOnceTheGapIsOver() async throws {
        let reader = SteeredReader(), q = try queue("stall-later", reader, limit: .milliseconds(200))
        q.stallNoticeGap = .milliseconds(1500)
        var told = 0
        q.onStall = { _ in told += 1 }
        let job = try await startRip(q, reader)
        try await waitUntil { told == 1 }
        try reader.grow(to: 1)
        try await waitUntil { job.stall == nil }
        try await waitUntil { job.stall != nil }
        #expect(told == 1)
        try await waitUntil { told == 2 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(told == 2)
        q.cancel(job)
        try await waitUntil { !q.isBusy }
    }

    /// Cancelled while still connecting to the share: MakeMKV never ran, so no word about the drive.
    @Test func aHangingLibraryIsNotBlamedOnTheDrive() async throws {
        final class HangingShare: DestinationResolving, @unchecked Sendable {
            let gate = HTTPGate()
            func root() async throws -> URL { try await root(allowUI: false) }
            func root(allowUI: Bool) async throws -> URL { await gate.wait(); throw DestinationError.missingFolder("/x") }
        }
        let root = try makeTempDir("stall-share"), share = HangingShare(), reader = SteeredReader()
        let config = PipelineConfig(settings: testSettings(), destinationRoot: root.appending(path: "lib"), workingFolder: root.appending(path: "work"))
        let q = JobQueue { JobServices(reader: reader, processor: GatedProcessor(), lookup: nil, performer: LivePerformer(removableRoots: [config.workingFolder]),
                                       config: config, destination: share) }
        let job = q.add(DetectedDisc(bsdName: "disktest4", volumeLabel: "FILM", kind: .dvd, source: .device("/dev/rdisktest4")))
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: TMDBMovie(id: 7, title: "Film", releaseDate: "2001-01-01", runtime: 100))
        try await waitUntil { job.state == .ripping }
        q.cancel(job)
        #expect(q.isBusy && q.stoppingRip == nil && reader.rips == 0)
        share.gate.open()
        try await waitUntil { !q.isBusy }
    }

    @Test func routineMessagesAreNoTrouble() {
        #expect(!JobQueue.isTrouble("Copy complete. 1 titles saved, 0 failed.") && !JobQueue.isTrouble("Title #2 was added"))
        #expect(JobQueue.isTrouble("Copy complete. 0 titles saved, 1 failed.") && JobQueue.isTrouble("Read Error at sector 5"))
    }

    @Test func slowButMovingIsNoStall() async throws {
        let reader = SteeredReader(), q = try queue("slow", reader, limit: .seconds(1))
        var told = 0
        q.onStall = { _ in told += 1 }
        let job = try await startRip(q, reader)
        for n in 1...8 {
            try await Task.sleep(for: .milliseconds(300))
            if n.isMultiple(of: 2) { try reader.grow(to: n) } else { reader.send(RipProgress(step: "Saving", fraction: Double(n) / 10)) }
        }
        #expect(told == 0 && job.stall == nil)
        q.cancel(job)
        try await waitUntil { !q.isBusy }
    }

    @Test func cancelEndsAStalledRipAndItsWarning() async throws {
        let reader = SteeredReader(), q = try queue("stall-cancel", reader)
        let job = try await startRip(q, reader)
        try await waitUntil { job.stall != nil }
        #expect(q.stoppingRip == nil)
        q.cancel(job)
        #expect(job.stall == nil && q.stoppingRip === job)
        try await waitUntil { !q.isBusy }
        try await Task.sleep(for: .milliseconds(500))
        #expect(job.stall == nil && job.state == .cancelled && q.stoppingRip == nil)
    }

    @Test func readingTheDiscCanStallToo() async throws {
        let reader = SteeredReader(holdsInfo: true), q = try queue("stall-read", reader)
        let job = q.add(DetectedDisc(bsdName: "disktest4", volumeLabel: "FILM", kind: .dvd, source: .device("/dev/rdisktest4")))
        try await waitUntil { job.stall != nil }
        #expect(job.state == .reading && job.stall?.contains("or cancel and clean the disc") == true)
        reader.release()
        try await waitUntil { job.state == .needsConfirmation }
        #expect(job.stall == nil)
        q.cancel(job)
    }

    @Test func textFitsTheTimeAndTheEpisode() {
        let job = Job(disc: DetectedDisc(bsdName: "disktest4", volumeLabel: "X", kind: .dvd, source: .device("/dev/rdisktest4")),
                      services: JobServices(reader: FakeReader(), processor: GatedProcessor(), lookup: nil, performer: DryRunPerformer(),
                                            config: PipelineConfig(settings: testSettings(), destinationRoot: URL(filePath: "/x"), workingFolder: URL(filePath: "/y"))),
                      stay: DiscStay())
        job.item = .episode(FakeSeriesLookup.series, FakeSeriesLookup.season[1])
        let text = JobQueue.stallText(job, after: .seconds(725), trouble: nil)
        #expect(text.hasPrefix("No progress for 12 minutes.") && text.contains("cancel the episodes that aren't ripped yet"))
        #expect(JobQueue.stallText(job, after: .seconds(61), trouble: nil).hasPrefix("No progress for 1 minute."))
    }

    /// The real reader passes MakeMKV's messages and both progress values on.
    @Test func robotLinesReachTheQueue() {
        final class Seen: @unchecked Sendable { var items: [RipProgress] = [] }
        let seen = Seen(), tracker = ProgressTracker { seen.items.append($0) }
        for line in [#"PRGC:1,0,"Saving""#, "PRGV:16384,32768,65536", #"MSG:9999,0,0,"Read error","",""#] { tracker.consume(line) }
        #expect(seen.items == [RipProgress(step: "Saving", fraction: 0.5, current: 0.25),
                               RipProgress(step: "Saving", fraction: 0.5, current: 0.25, message: "Read error")])
        #expect(tracker.lastMessage == "Read error")
    }
}
