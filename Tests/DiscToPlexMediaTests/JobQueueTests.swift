@testable import DiscToPlexCore
import Foundation
import Testing
@testable import DiscToPlexMedia

struct FakeReader: DiscReading {
    var titles: [DiscTitle] = [DiscTitle(index: 0, durationSeconds: 6000), DiscTitle(index: 1, durationSeconds: 300)]
    var failInfo = false
    var ripDelay: Duration = .milliseconds(20)
    func info(_ source: MakeMKVArguments.Source, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> DiscInfo {
        if failInfo { throw RipError.noTitles(lastMessage: "Failed to open disc") }
        return DiscInfo(kind: .bluray, name: "Sample", volumeLabel: "SAMPLE_FILM", titles: titles)
    }
    func rip(_ source: MakeMKVArguments.Source, title: Int, into folder: URL, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> URL {
        onProgress?(RipProgress(step: "Saving", fraction: 0.5))
        try await Task.sleep(for: ripDelay)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "title_t0\(title).mkv")
        try Data([1]).write(to: file)
        return file
    }
}

/// Holds each job in `run` until released, to observe overlap.
final class GatedProcessor: FilmProcessing, @unchecked Sendable {
    let lock = NSLock()
    var started: [Int] = []
    var gates: [CheckedContinuation<Void, Never>] = []
    func run(_ job: FilmJob, config: PipelineConfig, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> PipelineReport {
        lock.withLock { started.append(job.movie.id) }
        onEvent(.encoding(fraction: 0.3))
        await withCheckedContinuation { c in lock.withLock { gates.append(c) } }
        return PipelineReport(dryRun: false, plan: MediaPlan(video: VideoPlan(sourceIndex: 0, action: .copy, deinterlace: .none, dynamicRange: .sdr, stripDolbyVision: false, displayAspectRatio: nil), audio: [], subtitles: [], notes: []), scanType: nil,
                              videoPath: config.destinationRoot.appending(path: "x.mkv"), subtitlePaths: [:], missingSubtitles: [:],
                              actions: [], notes: ["processed \(job.movie.id)"])
    }
    func releaseAll() { lock.withLock { gates.forEach { $0.resume() }; gates = [] } }
    var startedIDs: [Int] { lock.withLock { started } }
}

struct FakeLookup: TitleLookup {
    func identify(query: TitleQuery, discRuntimeSeconds: Int?) async throws -> [TitleMatch] {
        [TitleMatch(movie: TMDBMovie(id: 1, title: query.title, runtime: 100), score: 1, similarity: 1, runtimeDeltaMinutes: 0)]
    }
}

@MainActor
func waitUntil(_ condition: @MainActor () -> Bool, timeout: Duration = .seconds(5)) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else { throw CancellationError() }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@Suite("JobQueue", .serialized) @MainActor
struct JobQueueTests {
    let disc = DetectedDisc(bsdName: "disk4", volumeLabel: "SAMPLE_FILM", kind: .bluray, source: .device("/dev/rdisk4"))

    func queue(reader: FakeReader = FakeReader(), processor: FilmProcessing = GatedProcessor(), dryRun: Bool = false,
               lookup: TitleLookup? = FakeLookup()) throws -> JobQueue {
        let root = try makeTempDir("queue")
        let config = PipelineConfig(settings: Settings(), destinationRoot: root.appending(path: "lib"), workingFolder: root.appending(path: "work"))
        let performer: ActionPerformer = dryRun ? DryRunPerformer() : LivePerformer(removableRoots: [config.workingFolder])
        return JobQueue { JobServices(reader: reader, processor: processor, lookup: lookup, performer: performer, config: config) }
    }

    func movie(_ id: Int, runtime: Int? = 100) -> TMDBMovie { TMDBMovie(id: id, title: "Film \(id)", runtime: runtime) }

    @Test func readsThenAsksForConfirmationWithSuggestions() async throws {
        let q = try queue()
        let job = q.add(disc)
        try await waitUntil { job.state == .needsConfirmation }
        #expect(job.matches.first?.movie.title == "Sample Film")
        #expect(job.discInfo?.titles.count == 2)
    }

    @Test func worksWithoutTMDB() async throws {
        let q = try queue(lookup: nil)
        let job = q.add(disc)
        try await waitUntil { job.state == .needsConfirmation }
        #expect(job.matches.isEmpty)
    }

    @Test func unreadableDiscFails() async throws {
        let q = try queue(reader: FakeReader(failInfo: true))
        let job = q.add(disc)
        try await waitUntil { job.state.isFinished }
        guard case .failed(let reason) = job.state else { Issue.record("not failed"); return }
        #expect(reason.contains("Failed to open disc"))
    }

    @Test func nextDiscRipsWhileFirstIsProcessing() async throws {
        let processor = GatedProcessor()
        let q = try queue(processor: processor)
        let first = q.add(disc)
        let second = q.add(DetectedDisc(bsdName: "disk5", volumeLabel: "OTHER", kind: .dvd, source: .device("/dev/rdisk5")))
        try await waitUntil { first.state == .needsConfirmation && second.state == .needsConfirmation }
        q.confirm(first, movie: movie(1))
        q.confirm(second, movie: movie(2))

        try await waitUntil { first.state == .processing && second.state == .waitingToProcess }
        #expect(processor.startedIDs == [1])                  // only one processes at a time
        #expect(second.rippedFile != nil)                      // …but the second already ripped

        processor.releaseAll()
        try await waitUntil { first.state == .done && second.state == .processing }
        processor.releaseAll()
        try await waitUntil { second.state == .done }
        #expect(processor.startedIDs == [1, 2])
        #expect(first.notes.contains("processed 1"))
        #expect(!FileManager.default.fileExists(atPath: try #require(first.rippedFile).deletingLastPathComponent().path))   // rip folder removed
    }

    @Test func ambiguousTitlesAskTheUser() async throws {
        let near = [DiscTitle(index: 0, durationSeconds: 6000), DiscTitle(index: 1, durationSeconds: 6010), DiscTitle(index: 2, durationSeconds: 6020)]
        let q = try queue(reader: FakeReader(titles: near))
        let job = q.add(disc)
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: movie(1, runtime: nil))
        guard case .needsTitlePick(let titles) = job.state else { Issue.record("expected title pick, got \(job.state)"); return }
        q.pickTitle(job, titles[1])
        #expect(job.title == titles[1])
        try await waitUntil { job.state == .processing }
    }

    @Test func dryRunStopsAfterRipWithNote() async throws {
        struct NoFileReader: DiscReading {
            func info(_ s: MakeMKVArguments.Source, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> DiscInfo {
                try await FakeReader().info(s, onProgress: onProgress)
            }
            func rip(_ s: MakeMKVArguments.Source, title: Int, into folder: URL, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> URL {
                folder.appending(path: "title_t00.mkv")   // like DiscRipper in dry-run
            }
        }
        let root = try makeTempDir("queue-dry")
        let config = PipelineConfig(settings: Settings(), destinationRoot: root.appending(path: "lib"), workingFolder: root.appending(path: "work"))
        let q = JobQueue { JobServices(reader: NoFileReader(), processor: GatedProcessor(), lookup: nil, performer: DryRunPerformer(), config: config) }
        let job = q.add(disc)
        try await waitUntil { job.state == .needsConfirmation }
        #expect(job.isDryRun)
        q.confirm(job, movie: movie(1))
        try await waitUntil { job.state == .done }
        #expect(job.notes.contains { $0.contains("Dry run") })
    }

    @Test func cancelStopsAJob() async throws {
        let q = try queue(reader: FakeReader(ripDelay: .seconds(10)))
        let job = q.add(disc)
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: movie(1))
        try await waitUntil { job.state == .ripping }
        q.cancel(job)
        #expect(job.state == .cancelled)
        q.removeFinished()
        #expect(q.jobs.isEmpty)
    }
}
