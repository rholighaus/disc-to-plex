@testable import DiscToPlexCore
import Foundation
import Testing
@testable import DiscToPlexMedia

/// Reads captions normally until `hangsAt`, then never answers, like Vision with a hung
/// Neural Engine. `release` lets the thread go at the end of a test.
final class StuckRecognizer: SubtitleRecognizing, @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private let hangsAt: Int
    private let delay: TimeInterval
    private var count = 0
    init(hangsAt: Int = 0, delay: TimeInterval = 0) { (self.hangsAt, self.delay) = (hangsAt, delay) }
    var calls: Int { lock.withLock { count } }
    func recognize(_ bitmap: SubtitleBitmap) throws -> String {
        let n = lock.withLock { count += 1; return count - 1 }
        if n >= hangsAt { gate.wait(); gate.signal() }
        Thread.sleep(forTimeInterval: delay)
        return "Line \(n)"
    }
    func release() { gate.signal() }
}

@Suite("Subtitle reading that hangs", .serialized)
struct OCRStallTests {
    static func captions(_ n: Int, forced: Bool = false) -> [SubtitleCaption] {
        (0..<n).map { SubtitleCaption(start: Double($0), end: Double($0) + 0.5, isForced: forced, bitmap: SubtitleBitmap(width: 2, height: 2)) }
    }

    @Test(arguments: [0, 2]) func givesUpAndRemembers(hangsAt: Int) async throws {
        let stuck = StuckRecognizer(hangsAt: hangsAt), health = OCRHealth()
        defer { stuck.release() }
        let ocr = SubtitleOCR(recognizer: stuck, stallLimit: .milliseconds(400), health: health)
        await #expect(throws: SubtitleOCRError.stalled) { _ = try await ocr.read(forcedOnly: false) { Self.captions(5) } }
        #expect(health.hasStalled)

        // The next film neither waits nor calls Vision again.
        let next = StuckRecognizer(hangsAt: .max)
        let later = SubtitleOCR(recognizer: next, stallLimit: .seconds(60), health: health)
        await #expect(throws: SubtitleOCRError.stalled) { _ = try await later.read(forcedOnly: false) { Self.captions(1) } }
        #expect(next.calls == 0)
        // No forced captions: still "none", not "couldn't read".
        #expect(try await later.read(forcedOnly: true) { Self.captions(3) }.isEmpty)
    }

    /// The limit is per caption: a long track that keeps moving is never cut off.
    @Test func slowButWorkingIsNotAHang() async throws {
        let health = OCRHealth()
        let ocr = SubtitleOCR(recognizer: StuckRecognizer(hangsAt: .max, delay: 0.15), stallLimit: .seconds(1), health: health)
        let clock = ContinuousClock.now
        let srt = try await ocr.read(forcedOnly: false) { Self.captions(14) }
        #expect(ContinuousClock.now - clock > .seconds(2))
        #expect(SRTParser.parse(srt).count == 14 && !health.hasStalled)
    }

    @Test func cancelReturnsDuringAHang() async throws {
        let stuck = StuckRecognizer(), health = OCRHealth()
        defer { stuck.release() }
        let ocr = SubtitleOCR(recognizer: stuck, stallLimit: .seconds(60), health: health)
        let task = Task { try await ocr.read(forcedOnly: false) { Self.captions(3) } }
        while stuck.calls == 0 { try await Task.sleep(for: .milliseconds(5)) }
        let clock = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(ContinuousClock.now - clock < .seconds(5))
        #expect(!health.hasStalled)                  // a cancel proves nothing about Vision
    }

    /// The limit is for Vision only: a track that loads slowly is no hang.
    @Test func slowLoadingIsNotAHang() async throws {
        let health = OCRHealth()
        let ocr = SubtitleOCR(recognizer: StuckRecognizer(hangsAt: .max), stallLimit: .milliseconds(300), health: health)
        let srt = try await ocr.read(forcedOnly: false) { Thread.sleep(forTimeInterval: 1); return Self.captions(2) }
        #expect(SRTParser.parse(srt).count == 2 && !health.hasStalled)
    }

    /// An error is often the first sign of a hang, so it comes with advice.
    @Test func visionErrorsSayWhatToDo() async throws {
        struct Failing: SubtitleRecognizing { func recognize(_ b: SubtitleBitmap) throws -> String { throw CocoaError(.featureUnsupported) } }
        let health = OCRHealth()
        await #expect { _ = try await SubtitleOCR(recognizer: Failing(), health: health).read(forcedOnly: false) { Self.captions(1) } }
            throws: { "\($0)".hasPrefix("macOS text recognition failed.") && "\($0)".contains("restart your Mac") }
        #expect(!health.hasStalled)
    }

    /// The thread left behind by a hang must not hold the whole track. (Checked here and not by
    /// memory use: macOS goes on counting large freed blocks.)
    @Test func theResultLetsTheCaptionsGo() {
        let reading = OCRReading()
        reading.start(Self.captions(3))
        #expect(reading.next() != nil && reading.progress == 1)
        #expect(reading.finish(.failure(SubtitleOCRError.stalled)))
        #expect(reading.progress == nil && reading.next() == nil)
        reading.start(Self.captions(3))              // loaded after the cancel
        #expect(reading.progress == nil && reading.next() == nil)
        #expect(!reading.finish(.success("late")))
    }

    @Test func otherErrorsComeThrough() async throws {
        let health = OCRHealth()
        await #expect(throws: SubtitleOCRError.unsupportedTrack("X")) {
            _ = try await SubtitleOCR(health: health).read(forcedOnly: false) { throw SubtitleOCRError.unsupportedTrack("X") }
        }
        #expect(!health.hasStalled)
    }
}

/// The real pipeline, ffmpeg and queue, with only the recogniser replaced.
@Suite("Queue while subtitle reading hangs", .serialized) @MainActor
struct OCRStallQueueTests {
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

    func setUp(_ name: String, _ stuck: StuckRecognizer, limit: Duration, health: OCRHealth, downloader: SubtitleDownloading? = nil, forced: Bool = true) async throws -> (JobQueue, URL) {
        let root = try makeTempDir(name), lib = root.appending(path: "lib"), work = root.appending(path: "work")
        try FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
        let sup = root.appending(path: "subs.sup"), rip = root.appending(path: "rip.mkv")
        try TestPGSWriter.sup([.init(start: 0.5, end: 1.5, text: "Where are we going?"),
                               .init(start: 1.6, end: 2.4, text: "Over there.", forced: forced)]).write(to: sup)
        _ = try await SystemProcessRunner().runChecked(try ToolLocator().locate(.ffmpeg), arguments: [
            "-hide_banner", "-loglevel", "error", "-copyts", "-i", try sample("sample-bluray.mkv").path, "-i", sup.path,
            "-map", "0:v", "-map", "0:a:0", "-map", "1:0", "-c", "copy", "-metadata:s:s:0", "language=eng", "-metadata:s:s:0", "title=\(forced ? "English" : "English SDH")", rip.path,
        ])
        let config = PipelineConfig(settings: testSettings(), destinationRoot: lib, workingFolder: work)
        let performer = LivePerformer(removableRoots: [work])
        let ocr = SubtitleOCR(recognizer: stuck, stallLimit: limit, health: health)
        let q = JobQueue { JobServices(reader: Copying(sample: rip), processor: FilmPipeline(performer: performer, log: ActionLog(), ocr: ocr, downloader: downloader),
                                       lookup: nil, performer: performer, config: config, destination: RecordingDestination(lib)) }
        return (q, lib)
    }

    func disc(_ n: Int) -> DetectedDisc { DetectedDisc(bsdName: "disktest\(n)", volumeLabel: "FILM\(n)", kind: .bluray, source: .device("/dev/rdisktest\(n)")) }
    func start(_ q: JobQueue, _ n: Int) async throws -> Job {
        let job = q.add(disc(n))
        try await waitUntil { job.state == .needsConfirmation }
        q.confirm(job, movie: TMDBMovie(id: n, title: "Film \(n)", releaseDate: "2001-01-01", runtime: 100))
        return job
    }
    func files(_ folder: URL) -> [String] { (FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".mkv") || $0.hasSuffix(".srt") } }

    @Test(.enabled(if: toolsAvailable && videoToolboxHEVCWorks)) func bothFilmsArriveWithoutSubtitles() async throws {
        let stuck = StuckRecognizer()
        defer { stuck.release() }
        let (q, lib) = try await setUp("ocr-hang", stuck, limit: .milliseconds(500), health: OCRHealth())
        let first = try await start(q, 1), second = try await start(q, 2)
        try await waitUntil({ first.state.isFinished && second.state.isFinished && !q.isBusy }, timeout: .seconds(60))
        #expect(first.state == .done && second.state == .done)
        #expect(files(lib).count == 2 && files(lib).allSatisfy { $0.hasSuffix(".mkv") })
        #expect(stuck.calls == 1)                    // the second film didn't try again
        for job in [first, second] {
            let about = job.warnings.filter { $0.contains("stopped responding") }
            #expect(about.count == 1 && about[0].contains("Restart your Mac"), "\(job.warnings)")
        }
    }

    /// OpenSubtitles fills in, so nothing is missing, but the user must still hear about the hang.
    @Test(.enabled(if: toolsAvailable && videoToolboxHEVCWorks)) func aHangIsReportedWhenAnotherSourceFillsIn() async throws {
        let stuck = StuckRecognizer()
        defer { stuck.release() }
        let fake = FilmPipelineTests.FakeDownloader(files: [1: FilmPipelineTests.srt(count: 12, over: 4.5, text: "Line")])
        let (q, lib) = try await setUp("ocr-hang-download", stuck, limit: .milliseconds(500), health: OCRHealth(), downloader: fake, forced: false)
        let first = try await start(q, 1), second = try await start(q, 2)
        try await waitUntil({ first.state.isFinished && second.state.isFinished && !q.isBusy }, timeout: .seconds(60))
        #expect(files(lib).filter { $0.hasSuffix(".srt") }.count == 2)
        for job in [first, second] {
            #expect(job.warnings.count == 1 && job.warnings[0].contains("Restart your Mac"), "\(job.warnings)")
        }
    }

    @Test(.enabled(if: toolsAvailable && videoToolboxHEVCWorks)) func cancelFreesTheQueue() async throws {
        let stuck = StuckRecognizer()
        defer { stuck.release() }
        let (q, lib) = try await setUp("ocr-hang-cancel", stuck, limit: .seconds(60), health: OCRHealth())
        let job = try await start(q, 1)
        try await waitUntil({ stuck.calls == 1 }, timeout: .seconds(60))
        q.cancel(job)
        try await waitUntil({ !q.isBusy }, timeout: .seconds(8))
        #expect(job.state == .cancelled && files(lib).isEmpty)
    }
}
