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
        task.cancel()
        let result = try await task.value
        #expect(result.exitCode != 0)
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
        #expect(Action.http(method: "POST", url: URL(string: "http://x/?token=secret")!, redactedURL: "http://x/?token=…").description == "POST http://x/?token=…")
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
        let report = try await pipeline.run(FilmJob(rippedFile: try sample("sample-bluray.mkv"), movie: movie, discKind: .bluray), config: config(root))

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
                .run(FilmJob(rippedFile: try sample("sample-bluray.mkv"), movie: movie, discKind: .bluray), config: cfg)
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
            .run(FilmJob(rippedFile: try sample("sample-bluray.mkv"), movie: movie, discKind: .bluray), config: cfg)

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
            .run(FilmJob(rippedFile: try sample("sample-dvd-interlaced.mkv"), movie: movie, discKind: .dvd), config: cfg)

        #expect(report.scanType == .interlaced)
        let out = try await probe(report.videoPath)
        let v = try #require(out.video.first)
        #expect(v.width == 720 && v.height == 480)            // no upscaling
        #expect(v.displayAspectRatio == Ratio("16:9"))
        #expect(v.fieldOrder == .progressive)
        #expect(out.audio.map(\.codec) == [.ac3])              // AC3 kept alone
        #expect(report.missingSubtitles[.sdh]?.contains("OpenSubtitles") == true)
    }

    func probe(_ url: URL) async throws -> MediaInfo {
        let result = try await SystemProcessRunner().runChecked(try ToolLocator().locate(.ffprobe), arguments: FFmpegArguments.probe(input: url.path))
        return try FFProbeParser.parse(Data(result.stdout.utf8))
    }
}
