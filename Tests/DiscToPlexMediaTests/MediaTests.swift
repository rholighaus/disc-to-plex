import DiscToPlexCore
import Foundation
import Testing
@testable import DiscToPlexMedia

func sample(_ name: String) throws -> URL {
    try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
}

func makeTempDir(_ label: String = #function) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appending(path: "disc-to-plex-tests")
        .appending(path: "\(label.filter(\.isLetter))-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Integration tests need ffmpeg/ffprobe (Homebrew in development, a CI-built copy in CI).
let toolsAvailable = (try? ToolLocator().locate(.ffmpeg)) != nil && (try? ToolLocator().locate(.ffprobe)) != nil

/// Live encodes also need a working VideoToolbox HEVC encoder, which virtualised CI
/// runners may not have. Checked once by encoding a single frame.
let videoToolboxHEVCWorks: Bool = {
    guard let ffmpeg = try? ToolLocator().locate(.ffmpeg) else { return false }
    let p = Process()
    p.executableURL = ffmpeg
    p.arguments = ["-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=256x144:duration=0.1",
                   "-frames:v", "1", "-vf", "format=p010le", "-c:v", "hevc_videotoolbox", "-profile:v", "main10", "-f", "null", "-"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}()

@Suite("ToolLocator")
struct ToolLocatorTests {
    @Test func prefersEnvironmentOverride() throws {
        let locator = ToolLocator(bundledDirectory: URL(fileURLWithPath: "/App/bin"),
                                  environment: ["DISC_TO_PLEX_FFMPEG": "/custom/ffmpeg", "HOME": "/Users/x"],
                                  fileExists: { _ in true })
        #expect(try locator.locate(.ffmpeg).path == "/custom/ffmpeg")
    }

    @Test func bundledBeforeHomebrew() throws {
        let locator = ToolLocator(bundledDirectory: URL(fileURLWithPath: "/App/bin"), environment: ["HOME": "/Users/x"],
                                  fileExists: { $0 != "/nothing" })
        #expect(try locator.locate(.ffprobe).path == "/App/bin/ffprobe")
    }

    @Test func makemkvconInsideTheApp() throws {
        let locator = ToolLocator(bundledDirectory: nil, environment: ["HOME": "/Users/x"],
                                  fileExists: { $0.hasPrefix("/Users/x/Applications") })
        #expect(try locator.locate(.makemkvcon).path == "/Users/x/Applications/MakeMKV.app/Contents/MacOS/makemkvcon")
    }

    @Test func notFoundListsWhereItLooked() {
        let locator = ToolLocator(bundledDirectory: nil, environment: ["HOME": "/Users/x"], fileExists: { _ in false })
        #expect(throws: ToolError.self) { try locator.locate(.makemkvcon) }
    }
}

@Suite("SystemProcessRunner")
struct ProcessRunnerTests {
    /// Quitting ends the tools, also one that ignores the polite request, and starts no more.
    @Test func stopAllEndsEveryTool() async throws {
        let tools = RunningTools(), runner = SystemProcessRunner(running: tools), ready = Lines()
        let polite = Task { try await runner.run(URL(filePath: "/bin/sh"), arguments: ["-c", "echo up; exec sleep 30"]) { ready.add($0) } }
        let stubborn = Task { try await runner.run(URL(filePath: "/bin/sh"), arguments: ["-c", "trap '' TERM; echo up; while :; do :; done"]) { ready.add($0) } }
        try await waitUntil { ready.lock.withLock { ready.items.count } == 2 }
        let start = Date.now
        tools.stopAll(grace: 0.3)
        #expect(try await polite.value.exitCode == SIGTERM)
        #expect(try await stubborn.value.exitCode == SIGKILL)
        #expect(Date.now.timeIntervalSince(start) < 5)
        await #expect(throws: (any Error).self) { try await runner.run(URL(filePath: "/usr/bin/true"), arguments: []) }
    }

    final class Lines: @unchecked Sendable {
        let lock = NSLock(); var items: [String] = []
        func add(_ s: String) { lock.withLock { items.append(s) } }
    }

    @Test func capturesStdoutLinesAndExitCode() async throws {
        let lines = Lines()
        let result = try await SystemProcessRunner().run(URL(fileURLWithPath: "/bin/sh"),
                                                         arguments: ["-c", "echo one; echo two; echo err >&2"],
                                                         onStdoutLine: { lines.add($0) })
        #expect(result.exitCode == 0)
        #expect(lines.items == ["one", "two"])
        #expect(result.stderr == "err\n")
    }

    @Test func runCheckedThrowsOnFailure() async {
        await #expect(throws: ProcessError.self) {
            try await SystemProcessRunner().runChecked(URL(fileURLWithPath: "/usr/bin/false"), arguments: [])
        }
    }

    @Test func launchFailure() async {
        await #expect(throws: ProcessError.self) {
            try await SystemProcessRunner().run(URL(fileURLWithPath: "/no/such/tool"), arguments: [])
        }
    }

    @Test func cancellationTerminates() async throws {
        let task = Task { try await SystemProcessRunner().run(URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"]) }
        try await Task.sleep(for: .milliseconds(200))
        let clock = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(ContinuousClock.now - clock < .seconds(5))
    }
}

@Suite("Performers")
struct PerformerTests {
    @Test func dryRunRecordsAndTouchesNothing() async throws {
        let dir = try makeTempDir()
        let performer = DryRunPerformer()
        try await performer.perform(.createDirectory(dir.appending(path: "new")))
        try await performer.perform(.writeFile(dir.appending(path: "f.txt"), contents: Data("x".utf8)))
        #expect(performer.log.actions.count == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    @Test func liveCopyNeverOverwrites() async throws {
        let dir = try makeTempDir()
        let a = dir.appending(path: "a.txt"), b = dir.appending(path: "b.txt")
        try Data("a".utf8).write(to: a)
        try Data("b".utf8).write(to: b)
        let live = LivePerformer(removableRoots: [dir])
        await #expect(throws: ActionError.destinationExists(b)) { try await live.perform(.copy(from: a, to: b)) }
        #expect(try String(contentsOf: b, encoding: .utf8) == "b")
    }

    @Test func liveCopyLeavesNoPartial() async throws {
        let dir = try makeTempDir()
        let a = dir.appending(path: "a.txt"), b = dir.appending(path: "sub/b.txt")
        try Data("a".utf8).write(to: a)
        let live = LivePerformer(removableRoots: [dir])
        try await live.perform(.createDirectory(b.deletingLastPathComponent()))
        try await live.perform(.copy(from: a, to: b))
        #expect(try FileManager.default.contentsOfDirectory(atPath: b.deletingLastPathComponent().path) == ["b.txt"])
    }

    @Test func liveRemoveRefusesOutsideRoots() async throws {
        let root = try makeTempDir("root"), other = try makeTempDir("other")
        let victim = other.appending(path: "keep.txt")
        try Data("x".utf8).write(to: victim)
        let live = LivePerformer(removableRoots: [root])
        await #expect(throws: ActionError.refusedOutsideAllowedRoots(victim)) { try await live.perform(.remove(victim)) }
        // The root itself is not removable either, only things inside it.
        await #expect(throws: ActionError.self) { try await live.perform(.remove(root)) }
        #expect(FileManager.default.fileExists(atPath: victim.path))
    }

    @Test func actionDescriptionsAreReadable() {
        let a = Action.runTool(.ffmpeg, arguments: ["-i", "in file.mkv"], writes: [URL(fileURLWithPath: "/w/out.mkv")])
        #expect(a.description == "run ffmpeg -i 'in file.mkv'  → writes /w/out.mkv")
        #expect(Action.http(HTTPRequest(method: "POST", url: URL(string: "http://x/?token=secret")!)).description == "POST http://x/?…")
    }
}

@Suite("FilmPipeline", .serialized)
struct FilmPipelineTests {
    let movie = TMDBMovie(id: 4242, title: "Sample: The Film", originalLanguage: "en", releaseDate: "2020-05-01", runtime: 1)

    func config(_ root: URL) -> PipelineConfig {
        PipelineConfig(settings: Settings(), destinationRoot: root.appending(path: "library"), workingFolder: root.appending(path: "work"))
    }

    @Test(.enabled(if: toolsAvailable)) func dryRunPlansEverythingAndWritesNothing() async throws {
        let root = try makeTempDir()
        let log = ActionLog()
        let pipeline = FilmPipeline(performer: DryRunPerformer(log: log), log: log)
        let report = try await pipeline.run(FilmJob(rippedFile: try sample("sample-bluray.mkv"), item: .film(movie), discKind: .bluray), config: config(root))

        #expect(report.dryRun)
        #expect(report.videoPath.path.hasSuffix("library/Movies/Sample - The Film (2020) {tmdb-4242}/Sample - The Film (2020) {tmdb-4242}.mkv"))
        // Nothing on disk besides the empty temp root.
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)

        let actions = report.actions.map(\.description)
        #expect(actions.contains { $0.hasPrefix("run ffmpeg") && $0.contains("hevc_videotoolbox") && $0.contains("eac3") })
        #expect(actions.contains { $0.hasPrefix("copy ") && $0.hasSuffix("{tmdb-4242}.mkv") })
        #expect(actions.contains { $0.hasSuffix("{tmdb-4242}.en.sdh.srt") })
        #expect(actions.contains { $0.hasSuffix("{tmdb-4242}.en.forced.srt") })
        #expect(actions.last?.description.hasPrefix("remove ") == true)
        #expect(report.missingSubtitles.isEmpty)
    }

    @Test(.enabled(if: toolsAvailable)) func refusesWhenAlreadyInLibrary() async throws {
        let root = try makeTempDir()
        let cfg = config(root)
        let existing = cfg.destinationRoot.appending(path: cfg.settings.naming.moviePath(title: movie.title, year: 2020, tmdbID: 4242))
        try FileManager.default.createDirectory(at: existing.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: existing)
        let log = ActionLog()
        await #expect(throws: PipelineError.alreadyInLibrary(existing)) {
            try await FilmPipeline(performer: DryRunPerformer(log: log), log: log)
                .run(FilmJob(rippedFile: try sample("sample-bluray.mkv"), item: .film(movie), discKind: .bluray), config: cfg)
        }
        #expect(log.actions.isEmpty)
    }

    /// Real encode with VideoToolbox, then check the result with ffprobe.
    @Test(.enabled(if: toolsAvailable && videoToolboxHEVCWorks)) func liveRunProducesPlexReadyFiles() async throws {
        let root = try makeTempDir()
        let cfg = config(root)
        let log = ActionLog()
        let performer = LivePerformer(removableRoots: [cfg.workingFolder], log: log)
        let report = try await FilmPipeline(performer: performer, log: log)
            .run(FilmJob(rippedFile: try sample("sample-bluray.mkv"), item: .film(movie), discKind: .bluray), config: cfg)

        let fm = FileManager.default
        #expect(fm.fileExists(atPath: report.videoPath.path))
        #expect(report.subtitlePaths.keys.sorted { $0.rawValue < $1.rawValue } == [.forced, .sdh])
        for path in report.subtitlePaths.values { #expect(fm.fileExists(atPath: path.path)) }
        let folder = try fm.contentsOfDirectory(atPath: report.videoPath.deletingLastPathComponent().path).sorted()
        #expect(folder == [
            "Sample - The Film (2020) {tmdb-4242}.en.forced.srt",
            "Sample - The Film (2020) {tmdb-4242}.en.sdh.srt",
            "Sample - The Film (2020) {tmdb-4242}.mkv",
        ])
        #expect(!fm.fileExists(atPath: cfg.workingFolder.appending(path: "job-4242").path))   // cleaned up

        let out = try await probe(report.videoPath)
        #expect(out.video.first?.codec == "hevc")
        #expect(out.video.first?.bitDepth == 10)
        #expect(out.audio.map(\.codec) == [.eac3, .truehd])
        #expect(out.audio.map(\.isDefault) == [true, false])
        #expect(out.subtitles.isEmpty)
        let sdh = try String(contentsOf: report.subtitlePaths[.sdh]!, encoding: .utf8)
        #expect(sdh.contains("[DOOR CREAKS]"))
    }

    @Test(.enabled(if: toolsAvailable && videoToolboxHEVCWorks)) func liveDVDIsDeinterlacedAtNativeSize() async throws {
        let root = try makeTempDir()
        let cfg = config(root)
        let log = ActionLog()
        let report = try await FilmPipeline(performer: LivePerformer(removableRoots: [cfg.workingFolder], log: log), log: log)
            .run(FilmJob(rippedFile: try sample("sample-dvd-interlaced.mkv"), item: .film(movie), discKind: .dvd), config: cfg)

        #expect(report.scanType == .interlaced)
        let out = try await probe(report.videoPath)
        let v = try #require(out.video.first)
        #expect(v.width == 720 && v.height == 480)            // no upscaling
        #expect(v.displayAspectRatio == Ratio("16:9"))
        #expect(v.fieldOrder == .progressive)
        #expect(out.audio.map(\.codec) == [.ac3])              // AC3 kept alone
        #expect(report.missingSubtitles[.sdh]?.contains("OpenSubtitles") == true)
    }

    // MARK: Phase 3 subtitle sources

    actor FakeDownloader: SubtitleDownloading {
        let files: [Int: String]
        var downloads: [Int] = []
        var queries: [OpenSubtitlesClient.Query] = []
        init(files: [Int: String]) { self.files = files }
        func candidates(_ q: OpenSubtitlesClient.Query, videoFPS: Double?) async throws -> [OpenSubtitlesClient.Subtitle] {
            queries.append(q)
            return files.keys.sorted().map {
                .init(fileID: $0, language: "en", hearingImpaired: q.hearingImpaired, foreignPartsOnly: false, machineTranslated: false,
                      fromTrusted: true, movieHashMatch: false, fps: nil, downloadCount: 1, release: "Test \($0)")
            }
        }
        func download(_ s: OpenSubtitlesClient.Subtitle) async throws -> String {
            downloads.append(s.fileID)
            return files[s.fileID]!
        }
    }

    /// `count` cues spread over `seconds`.
    static func srt(count: Int, over seconds: Double, text: String) -> String {
        SRTWriter.write((0..<count).map {
            let t = Double($0) * seconds / Double(count)
            return SubtitleCue(start: t, end: t + seconds / Double(count) * 0.8, text: "\(text) \($0)")
        })
    }

    @Test(.enabled(if: toolsAvailable)) func dryRunSearchesButNeverDownloads() async throws {
        let root = try makeTempDir()
        let log = ActionLog()
        let fake = FakeDownloader(files: [7: Self.srt(count: 12, over: 4.5, text: "Line")])
        let report = try await FilmPipeline(performer: DryRunPerformer(log: log), log: log, downloader: fake)
            .run(FilmJob(rippedFile: try sample("sample-dvd-interlaced.mkv"), item: .film(movie), discKind: .dvd), config: config(root))

        #expect(await fake.downloads.isEmpty)
        let query = try #require(await fake.queries.first)
        #expect(query.tmdbID == 4242 && query.hearingImpaired && query.movieHash?.count == 16)
        #expect(report.notes.contains { $0.contains("would download OpenSubtitles file 7") })
        #expect(report.actions.map(\.description).contains { $0.hasSuffix("{tmdb-4242}.en.sdh.srt") })
        #expect(report.missingSubtitles.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    /// First candidate's timing belongs to a longer cut and is skipped; the second fits.
    @Test(.enabled(if: toolsAvailable && videoToolboxHEVCWorks)) func liveDownloadChecksTiming() async throws {
        let root = try makeTempDir()
        let cfg = config(root)
        let log = ActionLog()
        let fake = FakeDownloader(files: [1: Self.srt(count: 12, over: 600, text: "Wrong"), 2: Self.srt(count: 12, over: 4.5, text: "Right")])
        let report = try await FilmPipeline(performer: LivePerformer(removableRoots: [cfg.workingFolder], log: log), log: log, downloader: fake)
            .run(FilmJob(rippedFile: try sample("sample-dvd-interlaced.mkv"), item: .film(movie), discKind: .dvd), config: cfg)

        #expect(await fake.downloads == [1, 2])
        let sdh = try String(contentsOf: try #require(report.subtitlePaths[.sdh]), encoding: .utf8)
        #expect(sdh.contains("Right 0") && !sdh.contains("Wrong"))
        #expect(report.notes.contains { $0.contains("file 1 does not fit") })
    }

    /// A Blu-ray-like rip whose only English track is PGS with one forced-flagged caption:
    /// the full track is OCR'd into the main sidecar and the flagged caption into .forced.
    @Test(.enabled(if: toolsAvailable && videoToolboxHEVCWorks)) func liveOCRFromPGS() async throws {
        let root = try makeTempDir()
        let sup = root.appending(path: "subs.sup")
        try TestPGSWriter.sup([
            .init(start: 0.5, end: 1.5, text: "Where are we going?"),
            .init(start: 1.6, end: 2.4, text: "Où est la gare?", forced: true),
            .init(start: 2.5, end: 3.5, text: "I'm not sure."),
        ]).write(to: sup)
        let rip = root.appending(path: "rip.mkv")
        _ = try await SystemProcessRunner().runChecked(try ToolLocator().locate(.ffmpeg), arguments: [
            "-hide_banner", "-loglevel", "error", "-copyts", "-i", try sample("sample-bluray.mkv").path, "-i", sup.path,
            "-map", "0:v", "-map", "0:a:0", "-map", "1:0", "-c", "copy", "-metadata:s:s:0", "language=eng", rip.path,
        ])
        let cfg = PipelineConfig(settings: Settings(), destinationRoot: root.appending(path: "library"), workingFolder: root.appending(path: "work"))
        let log = ActionLog()
        let report = try await FilmPipeline(performer: LivePerformer(removableRoots: [cfg.workingFolder], log: log), log: log)
            .run(FilmJob(rippedFile: rip, item: .film(movie), discKind: .bluray), config: cfg)

        let forced = SRTParser.parse(try String(contentsOf: try #require(report.subtitlePaths[.forced]), encoding: .utf8))
        #expect(forced.map(\.text) == ["Où est la gare?"])
        let main = try #require(report.subtitlePaths[.sdh] ?? report.subtitlePaths[.regular])
        #expect(SRTParser.parse(try String(contentsOf: main, encoding: .utf8)).map(\.text) == ["Where are we going?", "Où est la gare?", "I'm not sure."])
        #expect(!FileManager.default.fileExists(atPath: cfg.workingFolder.appending(path: "job-4242").path))
    }

    /// Most films have no forced captions: that is a note, not a missing subtitle.
    @Test(.enabled(if: toolsAvailable && videoToolboxHEVCWorks)) func noForcedCaptionsIsNotMissing() async throws {
        let root = try makeTempDir()
        let sup = root.appending(path: "subs.sup")
        try TestPGSWriter.sup([
            .init(start: 0.5, end: 1.5, text: "Where are we going?"),
            .init(start: 2.5, end: 3.5, text: "I'm not sure."),
        ]).write(to: sup)
        let rip = root.appending(path: "rip.mkv")
        _ = try await SystemProcessRunner().runChecked(try ToolLocator().locate(.ffmpeg), arguments: [
            "-hide_banner", "-loglevel", "error", "-copyts", "-i", try sample("sample-bluray.mkv").path, "-i", sup.path,
            "-map", "0:v", "-map", "0:a:0", "-map", "1:0", "-c", "copy", "-metadata:s:s:0", "language=eng", rip.path,
        ])
        let cfg = PipelineConfig(settings: Settings(), destinationRoot: root.appending(path: "library"), workingFolder: root.appending(path: "work"))
        let log = ActionLog()
        let report = try await FilmPipeline(performer: LivePerformer(removableRoots: [cfg.workingFolder], log: log), log: log)
            .run(FilmJob(rippedFile: rip, item: .film(movie), discKind: .bluray), config: cfg)
        #expect(report.subtitlePaths[.forced] == nil)
        #expect(report.missingSubtitles[.forced] == nil)
        #expect(report.notes.contains { $0.contains("no forced lines") })
    }

    func probe(_ url: URL) async throws -> MediaInfo {
        let result = try await SystemProcessRunner().runChecked(try ToolLocator().locate(.ffprobe), arguments: FFmpegArguments.probe(input: url.path))
        return try FFProbeParser.parse(Data(result.stdout.utf8))
    }
}

@Suite("OpenSubtitlesHash")
struct OpenSubtitlesHashTests {
    /// Reference values computed with an independent Python implementation of the
    /// published algorithm (size + LE uint64 sums of first and last 64 KiB).
    @Test(arguments: [(200_000, "e19d5212c9812cd6"), (1_000, "080f0a0f16111b82")])
    func matchesReference(size: Int, expected: String) throws {
        let url = try makeTempDir("hash\(size)").appending(path: "data.bin")
        try Data((0..<size).map { UInt8($0 % 251) }).write(to: url)
        #expect(try OpenSubtitlesHash.hash(of: url) == expected)
    }
}
