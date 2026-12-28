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
        onEvent(.encoding(fraction: 0.3))
        // In one go: a test that sees the start may release it at once.
        await withCheckedContinuation { c in lock.withLock { gates.append(c); started.append(job.item.tmdbID) } }
        return PipelineReport(dryRun: false, plan: MediaPlan(video: VideoPlan(sourceIndex: 0, action: .copy, deinterlace: .none, dynamicRange: .sdr, stripDolbyVision: false, displayAspectRatio: nil), audio: [], subtitles: [], notes: []), scanType: nil,
                              videoPath: config.destinationRoot.appending(path: "x.mkv"), subtitlePaths: [:], missingSubtitles: [:],
                              actions: [], notes: ["processed \(job.item.tmdbID)"])
    }
    func deliver(_ prepared: PreparedFilm, to root: URL, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> PipelineReport {
        throw CancellationError()
    }
    func releaseAll() { lock.withLock { gates.forEach { $0.resume() }; gates = [] } }
    var startedIDs: [Int] { lock.withLock { started } }
}

struct FakeLookup: TitleLookup {
    func identify(query: TitleQuery, discRuntimeSeconds: Int?) async throws -> [TitleMatch] {
        [TitleMatch(movie: TMDBMovie(id: 1, title: query.title, runtime: 100), score: 1, similarity: 1, runtimeDeltaMinutes: 0)]
    }
}

/// Never eject in tests: the fake discs use names like disk4, which are real devices on a Mac.
func testSettings() -> Settings {
    var s = Settings()
    s.behaviour.ejectWhenDone = false
    return s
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
    let disc = DetectedDisc(bsdName: "disktest4", volumeLabel: "SAMPLE_FILM", kind: .bluray, source: .device("/dev/rdisktest4"))

    func queue(reader: FakeReader = FakeReader(), processor: FilmProcessing = GatedProcessor(), dryRun: Bool = false,
               lookup: TitleLookup? = FakeLookup()) throws -> JobQueue {
        let root = try makeTempDir("queue")
        let config = PipelineConfig(settings: testSettings(), destinationRoot: root.appending(path: "lib"), workingFolder: root.appending(path: "work"))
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
        let second = q.add(DetectedDisc(bsdName: "disktest5", volumeLabel: "OTHER", kind: .dvd, source: .device("/dev/rdisktest5")))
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
        let config = PipelineConfig(settings: testSettings(), destinationRoot: root.appending(path: "lib"), workingFolder: root.appending(path: "work"))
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

/// Records what the queue hands to the library step.
final class RecordingLibrary: LibraryNotifying, @unchecked Sendable {
    let lock = NSLock()
    var added: [Int] = []
    var failed: [String] = []
    func added(_ item: LibraryItem, videoPath: URL) async -> [String] {
        lock.withLock { added.append(item.tmdbID) }
        return ["library updated"]
    }
    func jobFailed(_ item: LibraryItem?, label: String, reason: String) async -> [String] {
        lock.withLock { failed.append(reason) }
        return ["webhook sent"]
    }
}

struct FailingDestination: DestinationResolving {
    func root() async throws -> URL { throw DestinationError.mountFailed("server is off") }
}

@Suite("JobQueue library steps", .serialized) @MainActor
struct JobQueueLibraryTests {
    let disc = DetectedDisc(bsdName: "disktest4", volumeLabel: "SAMPLE_FILM", kind: .bluray, source: .device("/dev/rdisktest4"))
    let film = TMDBMovie(id: 9, title: "Film", releaseDate: "2020-01-01", runtime: 100)

    func services(_ root: URL, settings: Settings = testSettings(), performer: ActionPerformer? = nil,
                  destination: DestinationResolving? = nil, library: LibraryNotifying?, processor: FilmProcessing = GatedProcessor()) -> JobServices {
        let config = PipelineConfig(settings: settings, destinationRoot: root.appending(path: "lib"), workingFolder: root.appending(path: "work"))
        return JobServices(reader: FakeReader(), processor: processor, lookup: nil,
                           performer: performer ?? LivePerformer(removableRoots: [config.workingFolder]), config: config,
                           destination: destination, library: library)
    }

    @Test func ejectsAfterTheRipWhenWanted() async throws {
        let root = try makeTempDir("eject")
        var settings = testSettings()
        settings.behaviour.ejectWhenDone = true
        let log = ActionLog()
        let q = JobQueue { self.services(root, settings: settings, performer: DryRunPerformer(log: log), library: nil) }
        let job = q.add(disc)
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: film)
        try await waitUntil { job.notes.contains("Dry run: would eject the disc.") }
        #expect(log.actions.contains(.eject(device: "disktest4")))

        // Disc folders and ISOs are never ejected.
        let folderLog = ActionLog()
        let q2 = JobQueue { self.services(root, settings: settings, performer: DryRunPerformer(log: folderLog), library: nil) }
        let folderJob = q2.add(DetectedDisc(bsdName: nil, volumeLabel: "BACKUP", kind: .dvd, source: .folder("/tmp/BACKUP")))
        try await waitUntil { folderJob.state == .needsConfirmation }
        q2.confirm(folderJob, movie: film)
        try await waitUntil { folderJob.state == .processing }
        #expect(!folderLog.actions.contains { if case .eject = $0 { return true } else { return false } })
    }

    @Test func encodesWithTheSettingsOfTheMoment() async throws {
        final class Box { var value: Settings; init(_ v: Settings) { value = v } }
        final class Seen: FilmProcessing, @unchecked Sendable {
            var quality: Int?
            func run(_ job: FilmJob, config: PipelineConfig, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> PipelineReport {
                quality = config.settings.encoding.hevcQuality
                return try await InstantProcessor().run(job, config: config, onEvent: onEvent)
            }
            func deliver(_ prepared: PreparedFilm, to root: URL, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> PipelineReport { throw CancellationError() }
        }
        let root = try makeTempDir("quality"), seen = Seen()
        let store = Box(testSettings())
        store.value.encoding.hevcQuality = 65
        let q = JobQueue {
            let config = PipelineConfig(settings: store.value, destinationRoot: root.appending(path: "lib"), workingFolder: root.appending(path: "work"))
            return JobServices(reader: FakeReader(), processor: seen, lookup: nil, performer: LivePerformer(removableRoots: [config.workingFolder]), config: config)
        }
        let job = q.add(disc)
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: film)
        store.value.encoding.hevcQuality = 56
        try await waitUntil { job.state.isFinished }
        #expect(job.state == .done && seen.quality == 56)
    }

    @Test func duplicateIsStoppedBeforeTheRip() async throws {
        let root = try makeTempDir("dup")
        let existing = root.appending(path: "lib").appending(path: testSettings().naming.moviePath(title: "Film", year: 2020, tmdbID: 9))
        try FileManager.default.createDirectory(at: existing.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: existing)
        let library = RecordingLibrary()
        let q = JobQueue { self.services(root, library: library) }
        let job = q.add(disc)
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: film)
        try await waitUntil { job.state.isFinished }
        guard case .skipped(let reason) = job.state else { Issue.record("expected it to be skipped"); return }
        #expect(reason.hasPrefix("Already in the library"))
        #expect(job.rippedFile == nil && library.failed.isEmpty)      // nothing failed
    }

    @Test func unreachableLibraryFailsBeforeTheRip() async throws {
        let root = try makeTempDir("nolib")
        let q = JobQueue { self.services(root, destination: FailingDestination(), library: nil) }
        let job = q.add(disc)
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: film)
        try await waitUntil { job.state.isFinished }
        #expect(job.state == .failed("Library unavailable: server is off"))
    }

    @Test func libraryIsUpdatedAfterProcessing() async throws {
        let root = try makeTempDir("libdone")
        let processor = GatedProcessor()
        let library = RecordingLibrary()
        let q = JobQueue { self.services(root, library: library, processor: processor) }
        let job = q.add(disc)
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: film)
        try await waitUntil { job.state == .processing && !processor.startedIDs.isEmpty }
        processor.releaseAll()
        try await waitUntil { job.state == .done }
        #expect(library.added == [9])
        #expect(job.notes.suffix(2) == ["processed 9", "library updated"])
    }
}
