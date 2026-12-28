@testable import DiscToPlexCore
import Foundation
import Testing
@testable import DiscToPlexMedia

/// An encode that finished while the library was unreachable.
func sampleFilm(_ folder: URL, movie: TMDBMovie = TMDBMovie(id: 7, title: "Film", releaseDate: "2001-01-01", runtime: 100)) throws -> PreparedFilm {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let encoded = folder.appending(path: "Film (2001) {tmdb-7}.mkv")
    let srt = folder.appending(path: "Film (2001) {tmdb-7}.en.srt")
    try Data(repeating: 1, count: 1000).write(to: encoded)
    try Data("1\n00:00:01,000 --> 00:00:02,000\nHi\n".utf8).write(to: srt)
    let plan = MediaPlan(video: VideoPlan(sourceIndex: 0, action: .copy, deinterlace: .none, dynamicRange: .sdr, stripDolbyVision: false, displayAspectRatio: nil),
                         audio: [], subtitles: [], notes: [])
    return PreparedFilm(item: .film(movie), jobFolder: folder, encoded: encoded, subtitles: [.regular: srt], missingSubtitles: [:],
                        plan: plan, scanType: nil, notes: [], settings: testSettings())
}

@Suite("Library recovery")
struct DeliveryTests {
    @Test func missingShareKeepsTheEncode() async throws {
        let root = try makeTempDir("deliver")
        let work = root.appending(path: "work")
        let prepared = try sampleFilm(work.appending(path: "job-7"))
        let pipeline = FilmPipeline(performer: LivePerformer(removableRoots: [work]), log: ActionLog())
        await #expect {
            _ = try await pipeline.deliver(prepared, to: URL(filePath: "/Volumes/NoSuchShare-\(UUID().uuidString)"))
        } throws: { error in
            guard case PipelineError.libraryUnavailable(let kept, let reason) = error else { return false }
            return kept.encoded == prepared.encoded && reason.contains("kept")
        }
        #expect(FileManager.default.fileExists(atPath: prepared.encoded.path))
    }

    @Test func retryFinishesAHalfDoneCopy() async throws {
        let root = try makeTempDir("deliver-retry")
        let work = root.appending(path: "work"), lib = root.appending(path: "lib")
        let prepared = try sampleFilm(work.appending(path: "job-7"))
        try FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
        // The video made it before the share went; the subtitles didn't.
        let folder = lib.appending(path: testSettings().naming.moviePath(title: "Film", year: 2001, tmdbID: 7)).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: prepared.encoded, to: folder.appending(path: "Film (2001) {tmdb-7}.mkv"))

        let pipeline = FilmPipeline(performer: LivePerformer(removableRoots: [work]), log: ActionLog())
        let report = try await pipeline.deliver(prepared, to: lib)
        #expect(report.videoPath == folder.appending(path: "Film (2001) {tmdb-7}.mkv"))
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "Film (2001) {tmdb-7}.en.srt").path))
        #expect(!FileManager.default.fileExists(atPath: prepared.jobFolder.path))      // cleaned up
    }

    @Test func anEpisodeGoesIntoItsSeasonFolder() async throws {
        let root = try makeTempDir("deliver-episode")
        let work = root.appending(path: "work"), lib = root.appending(path: "tv")
        var prepared = try sampleFilm(work.appending(path: "job-55"))
        prepared.item = .episode(FakeSeriesLookup.series, FakeSeriesLookup.season[2])
        prepared.settings.tvDestination.moviesFolder = ""
        let report = try await FilmPipeline(performer: LivePerformer(removableRoots: [work]), log: ActionLog()).deliver(prepared, to: lib)
        let base = "Show (1983) {tmdb-55}/Season 01/Show (1983) - s01e03 - E3"
        #expect(FileManager.default.fileExists(atPath: lib.appending(path: base + ".mkv").path))
        #expect(FileManager.default.fileExists(atPath: lib.appending(path: base + ".en.srt").path))
        #expect(report.warnings.isEmpty && !FileManager.default.fileExists(atPath: prepared.jobFolder.path))
    }

    @Test func aLeftoverSubtitleFileOnlyWarns() async throws {
        let root = try makeTempDir("deliver-old-srt")
        let work = root.appending(path: "work"), lib = root.appending(path: "lib")
        let prepared = try sampleFilm(work.appending(path: "job-7"))
        let folder = lib.appending(path: testSettings().naming.moviePath(title: "Film", year: 2001, tmdbID: 7)).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = folder.appending(path: "Film (2001) {tmdb-7}.en.srt")
        try Data([9]).write(to: old)
        let pipeline = FilmPipeline(performer: LivePerformer(removableRoots: [work]), log: ActionLog())
        let report = try await pipeline.deliver(prepared, to: lib)
        #expect(report.warnings.count == 1 && report.warnings[0].contains("Film (2001) {tmdb-7}.en.srt"))
        #expect(report.subtitlePaths.isEmpty)
        #expect(try Data(contentsOf: old) == Data([9]))                                 // untouched
        #expect(FileManager.default.fileExists(atPath: report.videoPath.path))
        #expect(!FileManager.default.fileExists(atPath: prepared.jobFolder.path))
    }

    @Test func aDifferentFileIsNeverOverwritten() async throws {
        let root = try makeTempDir("deliver-clash")
        let work = root.appending(path: "work"), lib = root.appending(path: "lib")
        let prepared = try sampleFilm(work.appending(path: "job-7"))
        let folder = lib.appending(path: testSettings().naming.moviePath(title: "Film", year: 2001, tmdbID: 7)).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([9]).write(to: folder.appending(path: "Film (2001) {tmdb-7}.mkv"))
        let pipeline = FilmPipeline(performer: LivePerformer(removableRoots: [work]), log: ActionLog())
        await #expect(throws: ActionError.self) { _ = try await pipeline.deliver(prepared, to: lib) }
        #expect(try Data(contentsOf: folder.appending(path: "Film (2001) {tmdb-7}.mkv")) == Data([9]))
    }

    @Test func disconnectedShareIsNamed() {
        let reason = FilmPipeline.copyFailure(CocoaError(.fileWriteNoPermission), root: URL(filePath: "/Volumes/NoSuchShare-\(UUID().uuidString)"))
        #expect(reason.contains("share disconnected"))
    }
}

/// Fails the first run as if the share had gone; deliver records where it copied to.
final class UnreachableProcessor: FilmProcessing, @unchecked Sendable {
    let folder: URL
    let lock = NSLock()
    var deliveredTo: [URL] = []
    init(folder: URL) { self.folder = folder }
    func run(_ job: FilmJob, config: PipelineConfig, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> PipelineReport {
        throw PipelineError.libraryUnavailable(try sampleFilm(folder, movie: job.item.movie!), reason: "The share disconnected before the copy.")
    }
    func deliver(_ prepared: PreparedFilm, to root: URL, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> PipelineReport {
        lock.withLock { deliveredTo.append(root) }
        return PipelineReport(dryRun: false, plan: prepared.plan, scanType: nil, videoPath: root.appending(path: "x.mkv"),
                              subtitlePaths: [:], missingSubtitles: [:], actions: [], notes: ["delivered"])
    }
}

/// Records whether the sign-in window was allowed.
final class RecordingDestination: DestinationResolving, @unchecked Sendable {
    let url: URL
    let lock = NSLock()
    var calls: [Bool] = []
    init(_ url: URL) { self.url = url }
    func root() async throws -> URL { try await root(allowUI: false) }
    func root(allowUI: Bool) async throws -> URL { lock.withLock { calls.append(allowUI) }; return url }
}

@Suite("JobQueue recovery", .serialized) @MainActor
struct JobQueueRecoveryTests {
    let disc = DetectedDisc(bsdName: "disktest4", volumeLabel: "SAMPLE_FILM", kind: .bluray, source: .device("/dev/rdisktest4"))
    let film = TMDBMovie(id: 7, title: "Film", releaseDate: "2001-01-01", runtime: 100)

    func queue(_ root: URL, reader: FakeReader = FakeReader(), processor: FilmProcessing, destination: DestinationResolving) -> JobQueue {
        let config = PipelineConfig(settings: testSettings(), destinationRoot: root.appending(path: "lib"), workingFolder: root.appending(path: "work"))
        return JobQueue { JobServices(reader: reader, processor: processor, lookup: nil,
                                      performer: LivePerformer(removableRoots: [config.workingFolder]), config: config,
                                      destination: destination) }
    }

    @Test func unreachableLibraryWaitsForRetryCopy() async throws {
        let root = try makeTempDir("retry-copy")
        let processor = UnreachableProcessor(folder: root.appending(path: "work/job-7"))
        let destination = RecordingDestination(root.appending(path: "lib"))
        let q = queue(root, processor: processor, destination: destination)
        let job = q.add(disc)
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: film)
        try await waitUntil { if case .waitingForLibrary = job.state { true } else { false } }
        #expect(job.prepared != nil)
        #expect(!job.state.isFinished)

        q.retryDelivery(job)
        try await waitUntil { job.state == .done }
        #expect(processor.deliveredTo == [root.appending(path: "lib")])
        #expect(job.notes.contains("delivered"))
        #expect(job.prepared == nil)
        // Rip check after Confirm, processing, retry: only the user's own actions may show the sign-in window.
        #expect(destination.calls == [true, false, true])
    }

    @Test func droppedDriveFailsClearlyAndOffersRipAgain() async throws {
        let root = try makeTempDir("drive-lost")
        let processor = GatedProcessor()
        let q = queue(root, reader: FakeReader(ripDelay: .seconds(10)), processor: processor, destination: FixedDestination(root.appending(path: "lib")))
        let first = q.add(disc)
        try await waitUntil { first.state == .needsConfirmation }
        q.confirm(first, movie: film)
        try await waitUntil { first.state == .ripping }
        q.driveLost(first)
        guard case .failed(let reason) = first.state else { Issue.record("not failed: \(first.state)"); return }
        #expect(reason.contains("drive disconnected"))

        // The disc comes back under another BSD name.
        let again = q.add(DetectedDisc(bsdName: "disktest6", volumeLabel: "SAMPLE_FILM", kind: .bluray, source: .device("/dev/rdisktest6")))
        try await waitUntil { again.state == .needsConfirmation }
        #expect(again.earlierAttempt === first)
        q.ripAgain(again)
        #expect(again.movie == film)
        #expect(again.title?.index == first.title?.index)
        #expect(!q.jobs.contains { $0 === first })
        try await waitUntil { again.state == .ripping }
        q.cancel(again)
    }

    @Test func anotherDiscIsNotARipAgain() async throws {
        let root = try makeTempDir("drive-lost-other")
        let q = queue(root, reader: FakeReader(ripDelay: .seconds(10)), processor: GatedProcessor(), destination: FixedDestination(root.appending(path: "lib")))
        let first = q.add(disc)
        try await waitUntil { first.state == .needsConfirmation }
        q.confirm(first, movie: film)
        try await waitUntil { first.state == .ripping }
        q.cancel(first)                                    // a cancel, not a lost drive
        let next = q.add(DetectedDisc(bsdName: "disktest6", volumeLabel: "SAMPLE_FILM", kind: .bluray, source: .device("/dev/rdisktest6")))
        try await waitUntil { next.state == .needsConfirmation }
        #expect(next.earlierAttempt == nil)
    }
}

/// A rip and an encode that notice being cancelled, like the real tools, and leave files behind.
final class SlowWork: DiscReading, FilmProcessing, @unchecked Sendable {
    let lock = NSLock()
    private var _rips = 0, _stoppedRips = 0, _stoppedEncodes = 0, _encodes = 0
    var ripTime: Duration, encodeTime: Duration
    /// How long a stopped tool still needs to end.
    var stopTime: Duration
    var rips: Int { lock.withLock { _rips } }
    var stoppedRips: Int { lock.withLock { _stoppedRips } }
    var encodes: Int { lock.withLock { _encodes } }
    var stoppedEncodes: Int { lock.withLock { _stoppedEncodes } }
    init(rip: Duration = .milliseconds(10), encode: Duration = .milliseconds(10), stop: Duration = .milliseconds(300)) {
        ripTime = rip; encodeTime = encode; stopTime = stop
    }
    private func work(_ time: Duration, stopped: @Sendable () -> Void) async throws {
        do { try await Task.sleep(for: time) } catch {
            await Task.detached { [stopTime] in try? await Task.sleep(for: stopTime) }.value
            stopped()
            throw error
        }
    }
    func info(_ source: MakeMKVArguments.Source, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> DiscInfo {
        try await FakeReader().info(source, onProgress: onProgress)
    }
    func rip(_ source: MakeMKVArguments.Source, title: Int, into folder: URL, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> URL {
        lock.withLock { _rips += 1 }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "title.mkv")
        try Data([1]).write(to: file)
        try await work(ripTime) { self.lock.withLock { self._stoppedRips += 1 } }
        return file
    }
    func run(_ job: FilmJob, config: PipelineConfig, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> PipelineReport {
        lock.withLock { _encodes += 1 }
        try await work(encodeTime) { self.lock.withLock { self._stoppedEncodes += 1 } }
        throw PipelineError.probeFailed("test")
    }
    func deliver(_ prepared: PreparedFilm, to root: URL, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> PipelineReport {
        throw CancellationError()
    }
}

@Suite("Stopping work", .serialized) @MainActor
struct StoppingWorkTests {
    let film = TMDBMovie(id: 7, title: "Film", releaseDate: "2001-01-01", runtime: 100)
    func disc(_ n: Int) -> DetectedDisc {
        DetectedDisc(bsdName: "disktest\(n)", volumeLabel: "SAMPLE_FILM", kind: .bluray, source: .device("/dev/rdisktest\(n)"))
    }
    func queue(_ root: URL, _ reader: DiscReading, _ processor: FilmProcessing) -> JobQueue {
        let config = PipelineConfig(settings: testSettings(), destinationRoot: root.appending(path: "lib"), workingFolder: root.appending(path: "work"))
        return JobQueue { JobServices(reader: reader, processor: processor, lookup: nil,
                                      performer: LivePerformer(removableRoots: [config.workingFolder]), config: config) }
    }
    func leftovers(_ root: URL) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: "work").path)) ?? [] }

    @Test(arguments: [true, false]) func endingARipStopsItAndFreesTheDrive(lostDrive: Bool) async throws {
        let root = try makeTempDir("stop-rip"), work = SlowWork(rip: .seconds(60))
        let q = queue(root, work, work)
        let first = q.add(disc(4)), second = q.add(disc(5))
        try await waitUntil { first.state == .needsConfirmation && second.state == .needsConfirmation }
        q.confirm(first, movie: film)
        try await waitUntil { work.rips == 1 }
        q.confirm(second, movie: TMDBMovie(id: 8, title: "Other", runtime: 100))
        if lostDrive { q.driveLost(first) } else { q.cancel(first) }
        #expect(first.state.isFinished)
        #expect(second.state == .waitingToRip)          // one rip at a time, until the first has really ended
        #expect(work.stoppedRips == 0)
        try await waitUntil { work.rips == 2 }
        #expect(work.stoppedRips == 1)
        #expect(leftovers(root).count == 1)             // only the second disc's rip
        q.cancel(second)
        try await waitUntil { !q.isBusy }
        #expect(leftovers(root).isEmpty)
        #expect(q.holdsUpdates == lostDrive)            // "Rip Again" would be lost by a restart
        q.removeFinished()
        #expect(!q.holdsUpdates)
    }

    @Test func cancellingAnEncodeStopsItAndStaysBusyUntilThen() async throws {
        let root = try makeTempDir("stop-encode"), work = SlowWork(encode: .seconds(60))
        let q = queue(root, work, work)
        let job = q.add(disc(4))
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: film)
        try await waitUntil { work.encodes == 1 }
        q.cancel(job)
        #expect(job.state == .cancelled)
        #expect(q.isBusy && q.isWorking && q.holdsUpdates)       // the tool is still ending
        try await waitUntil { !q.isBusy }
        #expect(work.stoppedEncodes == 1)
        #expect(job.state == .cancelled)
        #expect(leftovers(root).isEmpty)
    }

    @Test func aFailedEncodeLeavesNoRip() async throws {
        let root = try makeTempDir("failed-encode"), work = SlowWork()
        let q = queue(root, work, work)
        let job = q.add(disc(4))
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: film)
        try await waitUntil { job.state.isFinished && !q.isBusy }
        guard case .failed = job.state else { Issue.record("\(job.state)"); return }
        #expect(leftovers(root).isEmpty)
    }

    @Test func givingUpOnTheCopyKeepsTheEncode() async throws {
        let root = try makeTempDir("give-up")
        let encodeFolder = root.appending(path: "work/job-7")
        let q = queue(root, FakeReader(), UnreachableProcessor(folder: encodeFolder))
        let job = q.add(disc(4))
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: film)
        try await waitUntil { if case .waitingForLibrary = job.state { true } else { false } }
        try await waitUntil { q.jobs.count == 1 && !q.isWorking }
        q.cancel(job)
        try await waitUntil { leftovers(root) == ["job-7"] }
        #expect(!q.isBusy)
    }

    /// Reachable for the rip check, then as each test sets it.
    final class SwitchableDestination: DestinationResolving, @unchecked Sendable {
        let url: URL
        let lock = NSLock()
        private var _error: DestinationError?, _delay: Duration = .zero
        init(_ url: URL) { self.url = url }
        func set(error: DestinationError?, delay: Duration = .zero) { lock.withLock { _error = error; _delay = delay } }
        func root() async throws -> URL {
            let (error, delay) = lock.withLock { (_error, _delay) }
            try await Task.sleep(for: delay)
            if let error { throw error }
            return url
        }
    }

    func waitingForRetry(_ root: URL, _ destination: SwitchableDestination) async throws -> (JobQueue, Job, PreparedFilm) {
        let config = PipelineConfig(settings: testSettings(), destinationRoot: root.appending(path: "lib"), workingFolder: root.appending(path: "work"))
        let processor = UnreachableProcessor(folder: root.appending(path: "work/job-7"))
        let q = JobQueue { JobServices(reader: FakeReader(), processor: processor, lookup: nil,
                                       performer: LivePerformer(removableRoots: [config.workingFolder]), config: config, destination: destination) }
        let job = q.add(disc(4))
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: film)
        try await waitUntil { if case .waitingForLibrary = job.state { !q.isWorking } else { false } }
        return (q, job, try #require(job.prepared))
    }

    @Test func aFailedRetryKeepsTheEncodeAndWaitsAgain() async throws {
        let root = try makeTempDir("retry-off"), destination = SwitchableDestination(root.appending(path: "lib"))
        let (q, job, prepared) = try await waitingForRetry(root, destination)
        destination.set(error: .mountFailed("server is off"))
        q.retryDelivery(job)
        try await waitUntil { !q.isWorking }
        guard case .waitingForLibrary(let reason) = job.state else { Issue.record("\(job.state)"); return }
        #expect(reason.contains("server is off"))
        #expect(FileManager.default.fileExists(atPath: prepared.encoded.path))
        destination.set(error: nil)
        q.retryDelivery(job)
        try await waitUntil { job.state == .done }
    }

    @Test func cancellingARetryKeepsTheEncode() async throws {
        let root = try makeTempDir("retry-cancel"), destination = SwitchableDestination(root.appending(path: "lib"))
        let (q, job, prepared) = try await waitingForRetry(root, destination)
        destination.set(error: nil, delay: .seconds(30))
        q.retryDelivery(job)
        q.cancel(job)
        try await waitUntil { !q.isBusy }
        #expect(job.state == .cancelled)
        #expect(FileManager.default.fileExists(atPath: prepared.encoded.path))
        #expect(leftovers(root) == ["job-7"])           // the rip is gone
    }

    /// Free space here is what the test says, less until the first film's files are gone.
    @Test(arguments: [true, false]) func aDiscWaitingForSpaceSurvivesACancel(encoding: Bool) async throws {
        let root = try makeTempDir("space-cancel"), work = root.appending(path: "work")
        let slow = SlowWork(encode: .seconds(60))
        let processor: FilmProcessing = encoding ? slow : UnreachableProcessor(folder: work.appending(path: "job-7"))
        let config = PipelineConfig(settings: testSettings(), destinationRoot: root.appending(path: "lib"), workingFolder: work)
        let reader = FakeReader(titles: [DiscTitle(index: 0, durationSeconds: 6000, sizeBytes: 5_000_000_000)])
        @MainActor final class Limit { var on = false }
        let limit = Limit()
        let q = JobQueue(freeSpace: { _ in
            let rips = ((try? FileManager.default.contentsOfDirectory(atPath: work.path)) ?? []).filter { $0.hasPrefix("rip-") }
            return limit.on && !rips.isEmpty ? 1 : 50_000_000_000
        }) { JobServices(reader: reader, processor: processor, lookup: nil, performer: LivePerformer(removableRoots: [work]), config: config) }
        let first = q.add(disc(4)), second = q.add(disc(5))
        try await waitUntil { first.state == .needsConfirmation && second.state == .needsConfirmation }
        q.confirm(first, movie: film)
        if encoding { try await waitUntil { slow.encodes == 1 } }
        else { try await waitUntil { if case .waitingForLibrary = first.state { !q.isWorking } else { false } } }
        limit.on = true
        q.confirm(second, movie: TMDBMovie(id: 8, title: "Other", runtime: 100))
        #expect(second.waitingForSpace != nil)
        q.cancel(first)
        #expect(second.state == .waitingToRip)
        try await waitUntil { second.rippedFile != nil }
        q.cancel(second)
        try await waitUntil { !q.isBusy }
    }

    /// The real pipeline and ffmpeg: a cancelled film must not reach the library.
    @Test(.enabled(if: toolsAvailable && videoToolboxHEVCWorks)) func cancelledFilmNeverReachesTheLibrary() async throws {
        let root = try makeTempDir("stop-pipeline"), lib = root.appending(path: "lib"), work = root.appending(path: "work")
        try FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
        let sample = root.appending(path: "sample.mkv")
        let ffmpeg = try ToolLocator().locate(.ffmpeg)
        _ = try await SystemProcessRunner().runChecked(ffmpeg, arguments: ["-v", "error", "-f", "lavfi", "-i", "testsrc2=s=1920x1080:r=25:d=50",
                                                                          "-c:v", "mpeg2video", "-q:v", "20", sample.path])
        struct Copying: DiscReading {
            let sample: URL
            func info(_ s: MakeMKVArguments.Source, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> DiscInfo { try await FakeReader().info(s, onProgress: onProgress) }
            func rip(_ s: MakeMKVArguments.Source, title: Int, into folder: URL, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> URL {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = folder.appending(path: "t.mkv")
                try FileManager.default.copyItem(at: sample, to: file)
                return file
            }
        }
        let performer = LivePerformer(removableRoots: [work])
        let q = queue(root, Copying(sample: sample), FilmPipeline(performer: performer, log: ActionLog()))
        let job = q.add(disc(4))
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: film)
        try await waitUntil({ job.step == "Encoding" && (job.progress ?? 0) > 0 }, timeout: .seconds(30))
        let clock = ContinuousClock.now
        q.cancel(job)
        try await waitUntil({ !q.isBusy }, timeout: .seconds(8))
        #expect(ContinuousClock.now - clock < .seconds(7))
        #expect(try FileManager.default.contentsOfDirectory(atPath: lib.path).isEmpty)
        #expect(leftovers(root).isEmpty)
        #expect(job.state == .cancelled)
    }

    @Test func aToolThatIgnoresTheRequestIsKilled() async throws {
        let task = Task {
            try await SystemProcessRunner().run(URL(filePath: "/bin/sh"), arguments: ["-c", "trap '' TERM; while :; do /bin/sleep 0.2; done"])
        }
        try await Task.sleep(for: .milliseconds(300))
        let clock = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(ContinuousClock.now - clock < .seconds(8))
    }

    @Test func cancelledBeforeTheLaunchDoesNotRunOn() async throws {
        let clock = ContinuousClock.now
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await SystemProcessRunner().run(URL(filePath: "/bin/sleep"), arguments: ["20"])
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(ContinuousClock.now - clock < .seconds(8))
    }

    @Test func aCancelledCopyLeavesNothingInTheLibrary() async throws {
        let root = try makeTempDir("stop-copy"), work = root.appending(path: "work"), lib = root.appending(path: "lib")
        let prepared = try sampleFilm(work.appending(path: "job-7"))
        let pipeline = FilmPipeline(performer: LivePerformer(removableRoots: [work]), log: ActionLog())
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await pipeline.deliver(prepared, to: lib)
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        let files = (FileManager.default.enumerator(atPath: lib.path)?.allObjects as? [String] ?? []).filter { $0.contains(".mkv") || $0.contains(".srt") }
        #expect(files.isEmpty)
    }
}
