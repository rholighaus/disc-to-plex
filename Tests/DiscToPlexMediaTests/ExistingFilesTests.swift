@testable import DiscToPlexCore
import Foundation
import Testing
@testable import DiscToPlexMedia

private func write(_ text: String, _ url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}
private func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

@Suite("What the library already has")
struct LibraryFinderTests {
    let film = LibraryItem.film(TMDBMovie(id: 7, title: "Film", releaseDate: "2001-01-01", runtime: 100))
    let other = LibraryItem.film(TMDBMovie(id: 70, title: "Film", releaseDate: "2011-01-01", runtime: 100))

    func names(_ item: LibraryItem, _ files: [String], top: String = "") throws -> [String] {
        let root = try makeTempDir("finder")
        for f in files { try write("x", root.appending(path: f)) }
        var s = Settings()
        s.destination.moviesFolder = top
        s.tvDestination.moviesFolder = top
        return (try LibraryFinder.files(for: [item], root: root, settings: s)[item.id] ?? []).map(\.path)
    }

    @Test func filmsByIDInAnyFormat() throws {
        #expect(try names(film, ["Film (2001) {tmdb-7}/Film (2001) {tmdb-7}.mp4"]) == ["Film (2001) {tmdb-7}/Film (2001) {tmdb-7}.mp4"])
        #expect(try names(film, ["Movies/Other Name (2001) {tmdb-7}/a.avi"], top: "Movies") == ["Movies/Other Name (2001) {tmdb-7}/a.avi"])
        #expect(try names(film, ["Film (2001)/film.mkv"]) == ["Film (2001)/film.mkv"])
        // A disc image next to an extra: both count, so neither is taken for the only copy.
        #expect(try names(film, ["Film (2001)/Film.iso", "Film (2001)/Making Of.mkv"]).count == 2)
        // Another film of that name, a longer ID, extras and subtitles don't count.
        #expect(try names(film, ["Film (2001) {tmdb-70}/a.mkv", "Film (2011)/a.mkv", "Film (2001) {tmdb-7}/Film-trailer.mp4",
                                 "Film (2001) {tmdb-7}/Film.en.srt", "Film (2001) {tmdb-7}/._Film.mkv"]).isEmpty)
        #expect(try names(other, ["Film (2001) {tmdb-7}/a.mkv"]).isEmpty)
    }

    @Test func episodesByNumber() throws {
        let e1 = LibraryItem.episode(FakeSeriesLookup.series, FakeSeriesLookup.season[0])
        for name in ["Show (1983)/Season 1/Show S01E01.mp4", "Show (1983) {tmdb-55}/Season 01/anything 1x01.avi", "Show (1983)/s1e1.mkv", "Show (1983)/Season 01/show.s01e01-e02.mkv"] {
            #expect(try names(e1, [name]) == [name])
        }
        #expect(try names(e1, ["Show (1983)/Season 01/s01e10.mkv", "Show (1983)/Season 11/s11e01.mkv", "Show (1999)/s01e01.mkv", "Show (1983)/Season 01/s01e02.mkv"]).isEmpty)
    }

    /// "Couldn't look" is not "nothing there": no rip, and the window says so.
    @Test func anUnreadableLibraryIsNotAnEmptyOne() async throws {
        let root = try makeTempDir("locked"), fm = FileManager.default
        var s = testSettings()
        s.destination.moviesFolder = ""
        #expect(try LibraryFinder.files(for: [film], root: root, settings: s).isEmpty)
        try write("x", root.appending(path: "Film (2001) {tmdb-7}/a.mp4"))
        for locked in [root.appending(path: "Film (2001) {tmdb-7}"), root] {
            try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
            #expect(throws: (any Error).self) { try LibraryFinder.files(for: [film], root: root, settings: s) }
            let services = JobServices(reader: FakeReader(), processor: InstantProcessor(), lookup: nil, performer: DryRunPerformer(),
                                       config: PipelineConfig(settings: s, destinationRoot: root, workingFolder: root))
            #expect(await services.libraryCopies(of: [film]) == nil)
        }
        #expect(throws: (any Error).self) { try LibraryFinder.files(for: [film], root: root.appending(path: "gone"), settings: s) }
        s.destination.moviesFolder = "Movies"      // not there yet: made with the first film
        #expect(try LibraryFinder.files(for: [film], root: root, settings: s).isEmpty)
    }

    @Test func choices() {
        var s = Settings()
        s.destination.moviesFolder = ""
        s.tvDestination.moviesFolder = ""
        let own = LibraryCopy(path: film.videoPath(s), sizeBytes: 1), mp4 = LibraryCopy(path: "Film (2001) {tmdb-7}/Film.mp4", sizeBytes: 1)
        #expect(film.choices(for: [], settings: s).isEmpty)
        #expect(film.choices(for: [own], settings: s) == [.skip, .replace(own.path)])
        #expect(film.choices(for: [mp4], settings: s) == [.skip, .replace(mp4.path), .keepBoth])
        #expect(film.choices(for: [mp4, own], settings: s) == [.skip, .replace(own.path)])
        #expect(film.choices(for: [mp4, .init(path: "Film (2001) {tmdb-7}/cut.mp4", sizeBytes: 1)], settings: s) == [.skip, .keepBoth])
        // Never a file that holds another episode too.
        let e1 = LibraryItem.episode(FakeSeriesLookup.series, FakeSeriesLookup.season[0])
        for name in ["s01e01e02", "s01e01-e02", "s01e01-02", "s01e01-s01e02", "s01e01 - s01e02", "S01E01.S01E02", "1x01-1x02", "1x01x02", "1x01-02",
                     "s01e01+e02", "s01e01 & e02", "s01e01, e02", "s01e01_02", "s01e01 - 02", "s01e01 and 02", "s01e01 (02)", "s01e01 A - Episode 2",
                     "s01e01-s02e01", "S01E01-E02.1080p", "s01e01 - 24 Hours", "s01 e01 e02", "Show S01.E01.E02.720p", "s01e01 to e03", "nothing"] {
            #expect(e1.choices(for: [.init(path: "Show (1983)/Show \(name).mkv", sizeBytes: 1)], settings: s) == [.skip, .keepBoth], "\(name)")
        }
        for name in ["s01e01", "S01E01", "1x01", "s1e1", "Show (1983) - s01e01 - Pilot", "s01e01 - Episode 1", "s01e01 1080p x264", "s01e01.720p.HEVC"] {
            let path = "Show (1983)/Show \(name).mp4"
            #expect(e1.choices(for: [.init(path: path, sizeBytes: 1)], settings: s) == [.skip, .replace(path), .keepBoth], "\(name)")
        }
        let e2 = LibraryItem.episode(FakeSeriesLookup.series, FakeSeriesLookup.season[1])
        #expect(e2.choices(for: [.init(path: "Show (1983)/s01e01e02.mkv", sizeBytes: 1)], settings: s) == [.skip, .keepBoth])
    }

    @Test func qualityInWords() {
        let media = MediaInfo(durationSeconds: 1000, video: [VideoStream(index: 0, codec: "h264", width: 1920, height: 800)],
                              audio: [AudioStream(index: 1, codec: .aac, channels: 2, language: .english), AudioStream(index: 2, codec: .ac3, channels: 6, language: .english)], subtitles: [])
        let copy = LibraryCopy(path: "a", sizeBytes: 1_000_000_000, media: media)
        #expect(copy.summary.hasPrefix("1080p H.264 · 8") && copy.summary.contains("Mbit/s · Dolby Digital 5.1 · "))
        let title = DiscTitle(index: 0, durationSeconds: 1000, sizeBytes: 1_000_000_000)
        #expect(DiscOffer(kind: .dvd, title: title).verdict(against: copy) == "Your file has a sharper picture than this disc.")
        #expect(DiscOffer(kind: .bluray, title: title).verdict(against: copy) == "Same resolution.")
        let large = DiscTitle(index: 0, durationSeconds: 1000, sizeBytes: 12_000_000_000)
        #expect(DiscOffer(kind: .bluray, title: large).verdict(against: copy)?.contains("strongly compressed") == true)
        #expect(DiscOffer(kind: .uhd, title: title).verdict(against: copy) == "This disc has a sharper picture.")
        #expect(DiscOffer(kind: .dvd, title: title).verdict(against: LibraryCopy(path: "a", sizeBytes: 1)) == nil)
    }
}

@Suite("Replacing a file")
struct ReplaceTests {
    let dir: URL, new: URL, dest: URL, live = LivePerformer(removableRoots: [])
    init() throws {
        dir = try makeTempDir("replace")
        new = dir.appending(path: "work/new.mkv")
        dest = dir.appending(path: "lib/Film.mkv")
        try write("new", new)
        try write("the old one", dest)
    }
    var files: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: dir.appending(path: "lib").path)) ?? []).sorted() }

    @Test func sameName() async throws {
        try await live.perform(.replace(from: new, to: dest, old: dest))
        #expect(read(dest) == "new" && files == ["Film.mkv"])
        try await live.perform(.replace(from: new, to: dest, old: dest))      // a retry changes nothing
        #expect(read(dest) == "new" && files == ["Film.mkv"])
    }

    @Test func otherName() async throws {
        let mkv = dir.appending(path: "lib/Film {tmdb-7}.mkv")
        try await live.perform(.replace(from: new, to: mkv, old: dest))
        #expect(read(mkv) == "new" && files == ["Film {tmdb-7}.mkv"])
        try await live.perform(.replace(from: new, to: mkv, old: dest))
        #expect(read(mkv) == "new")
    }

    /// Something else sits at the new name: nothing is touched, the old file least of all.
    @Test func neverOverAThirdFile() async throws {
        let third = dir.appending(path: "lib/Film {tmdb-7}.mkv")
        try write("third", third)
        await #expect(throws: ActionError.destinationExists(third)) { try await live.perform(.replace(from: new, to: third, old: dest)) }
        #expect(read(third) == "third" && read(dest) == "the old one")
    }

    @Test func aFailedOrCancelledCopyKeepsTheOldFile() async throws {
        await #expect(throws: (any Error).self) { try await live.perform(.replace(from: dir.appending(path: "gone.mkv"), to: dest, old: dest)) }
        let cancelled = Task { [live, new, dest] in
            withUnsafeCurrentTask { $0?.cancel() }
            try await live.perform(.replace(from: new, to: dest, old: dest))
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(read(dest) == "the old one" && files == ["Film.mkv"])
    }

    /// The Mac went down between the two renames.
    @Test func picksUpAfterACutOffSwap() async throws {
        let aside = dest.appendingPathExtension("replaced")
        try FileManager.default.moveItem(at: dest, to: aside)
        await #expect(throws: (any Error).self) { try await live.perform(.replace(from: dir.appending(path: "gone.mkv"), to: dest, old: dest)) }
        #expect(read(dest) == "the old one" && files == ["Film.mkv"])
    }

    @Test func dryRunTouchesNothing() async throws {
        try await DryRunPerformer().perform(.replace(from: new, to: dest, old: dest))
        #expect(read(dest) == "the old one")
    }

    @Test func filmWithItsSubtitles() async throws {
        let work = dir.appending(path: "work")
        var prepared = try sampleFilm(work.appending(path: "job-7"))
        prepared.settings.destination.moviesFolder = ""
        let root = dir.appending(path: "films"), folder = "Film (2001) {tmdb-7}/Film (2001) {tmdb-7}"
        for ending in [".mp4", ".en.srt", ".en.sdh.srt"] { try write("old", root.appending(path: folder + ending)) }
        prepared.existing = .replace(folder + ".mp4")
        let report = try await FilmPipeline(performer: LivePerformer(removableRoots: [work]), log: ActionLog()).deliver(prepared, to: root)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: folder + ".mkv").path))
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: folder + ".mp4").path))
        #expect(read(root.appending(path: folder + ".en.srt"))?.contains("Hi") == true)
        #expect(read(root.appending(path: folder + ".en.sdh.srt")) == "old" && report.warnings.count == 1)
    }
}
