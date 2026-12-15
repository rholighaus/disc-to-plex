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
    return PreparedFilm(movie: movie, jobFolder: folder, encoded: encoded, subtitles: [.regular: srt], missingSubtitles: [:],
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
        throw PipelineError.libraryUnavailable(try sampleFilm(folder, movie: job.movie), reason: "The share disconnected before the copy.")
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
