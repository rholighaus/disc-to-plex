import AppKit
import DiscToPlexCore
import DiscToPlexMedia
import SwiftUI

/// `DiscToPlex --snapshot <folder>` renders the main views with sample data to PNGs and
/// quits. For checking layouts and making screenshots; it uses a throwaway settings
/// folder, an in-memory secret store and dry-run, so it touches nothing real.
@MainActor
enum Snapshot {
    /// The app with nothing real behind it, for `UpdateTest`.
    static func emptyModel() -> AppModel {
        let temp = FileManager.default.temporaryDirectory.appending(path: "disc-to-plex-update-test")
        return AppModel(store: SettingsStore(folder: temp), secrets: InMemorySecretStore(), live: false)
    }

    static func run(to folder: URL) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temp = FileManager.default.temporaryDirectory.appending(path: "disc-to-plex-snapshot-\(UUID().uuidString)")
        let secrets = InMemorySecretStore()
        try secrets.set("sample", for: .tmdbCredential)
        let config = PipelineConfig(settings: AppSettings(), destinationRoot: temp.appending(path: "library"),
                                    workingFolder: temp.appending(path: "work"))
        let model = AppModel(store: SettingsStore(folder: temp), secrets: secrets, services: {
            JobServices(reader: SampleReader(), processor: SampleProcessor(), lookup: SampleLookup(),
                        performer: DryRunPerformer(), config: config)
        }, live: false)

        let waiting = model.queue.add(DetectedDisc(bsdName: "disk4", volumeLabel: "SAMPLE_FILM_2019", kind: .bluray, source: .device("/dev/rdisk4")))
        let ripping = model.queue.add(DetectedDisc(bsdName: "disk5", volumeLabel: "ANOTHER_FILM", kind: .dvd, source: .device("/dev/rdisk5")))
        try await until { waiting.state == .needsConfirmation && ripping.state == .needsConfirmation }
        model.queue.confirm(ripping, movie: ripping.matches[0].movie)
        try await until { ripping.state == .ripping && (ripping.progress ?? 0) > 0 }

        model.queue.startConfirming(waiting)
        model.refreshStatus()
        try await until { model.destination != nil && model.hasTMDBKey != nil }
        try render(MenuView(model: model), to: folder.appending(path: "menu.png"))
        try await renderRecovery(temp: temp, secrets: secrets, to: folder.appending(path: "menu-recovery.png"))
        try await renderStall(temp: temp, secrets: secrets, to: folder.appending(path: "menu-stalled.png"))
        try render(TitleWindow(model: model), to: folder.appending(path: "title.png"))
        let film = waiting.matches[0].movie
        try await sampleVideo(at: config.destinationRoot.appending(path: "Movies/\(LibraryItem.film(film).baseName)/\(LibraryItem.film(film).baseName).mp4"))
        try await renderAfterLoading(TitleWindow(model: model), to: folder.appending(path: "title-in-library.png"))
        try await renderSeries(temp: temp, secrets: secrets, to: folder)
        try render(TitlePicker(job: waiting, titles: SampleReader.titles, pick: { _ in }), to: folder.appending(path: "title-picker.png"))
        try render(GeneralSettings(model: model).frame(width: 560), to: folder.appending(path: "settings-general.png"))
        try render(EncodingSettings(settings: .constant(AppSettings().encoding)).frame(width: 560), to: folder.appending(path: "settings-encoding.png"))
        try render(SubtitleSettings(settings: .constant(AppSettings().subtitles)).frame(width: 560), to: folder.appending(path: "settings-subtitles.png"))
        try render(AccountSettings(secrets: secrets).frame(width: 560), to: folder.appending(path: "settings-accounts.png"))
        try render(UpdateSettings(updater: model.updater).frame(width: 560), to: folder.appending(path: "settings-updates.png"))
        try render(PlexSettings(model: model).frame(width: 560), to: folder.appending(path: "settings-plex.png"))
        try? FileManager.default.removeItem(at: temp)
    }

    /// The confirm window for a TV disc, and the menu while its episodes rip.
    static func renderSeries(temp: URL, secrets: SecretStore, to folder: URL) async throws {
        let config = PipelineConfig(settings: AppSettings(), destinationRoot: temp.appending(path: "tv"), workingFolder: temp.appending(path: "work"))
        let model = AppModel(store: SettingsStore(folder: temp.appending(path: "series")), secrets: secrets, services: {
            var s = JobServices(reader: SampleSeriesReader(), processor: SampleProcessor(), lookup: SampleLookup(), performer: DryRunPerformer(), config: config)
            s.seriesLookup = SampleSeriesLookup()
            s.tvDestination = FixedDestination(config.destinationRoot)
            return s
        }, live: false)
        let job = model.queue.add(DetectedDisc(bsdName: "disk4", volumeLabel: "SAMPLE_SERIES_S1_D1", kind: .dvd, source: .device("/dev/rdisk4")))
        try await until { job.state == .needsConfirmation }
        model.queue.startConfirming(job)
        try await renderAfterLoading(TitleWindow(model: model), to: folder.appending(path: "series.png"))
        for name in ["s01e01 - Pilot.mkv", "s01e03 - Night Shift.mp4"] {
            try await sampleVideo(at: config.destinationRoot.appending(path: "TV Shows/Sample Series (1983) {tmdb-201}/Season 01/Sample Series (1983) - \(name)"))
        }
        try await renderAfterLoading(TitleWindow(model: model), to: folder.appending(path: "series-in-library.png"))
        try FileManager.default.removeItem(at: config.destinationRoot)   // or the next picture shows skipped episodes
        let picks = EpisodePlan(titles: SampleSeriesReader.titles).picks(in: SampleSeriesLookup.episodes)
        let jobs = model.queue.confirm(job, series: job.seriesMatches[0].series, picks: picks)
        try await until { jobs.first?.state == .ripping && (jobs.first?.progress ?? 0) > 0 }
        try render(MenuView(model: model), to: folder.appending(path: "menu-series.png"))
        // Rows that go while the menu is open, as with Clear Finished.
        let menu = NSHostingView(rootView: MenuView(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = menu
        try draw(menu, window: window, to: nil)
        for step in [{ model.queue.cancel(jobs[1]) }, { model.queue.removeFinished() }, { model.queue.cancelDisc(jobs[0]) }, { model.queue.removeFinished() }] {
            step()
            try await Task.sleep(for: .milliseconds(150))
            menu.layoutSubtreeIfNeeded()
        }
        guard model.queue.jobs.isEmpty else { throw CocoaError(.featureUnsupported) }
        try draw(menu, window: window, to: folder.appending(path: "menu-cleared.png"))
    }

    /// The menu after a drive dropout (Rip Again) and an unreachable share (Retry Copy).
    /// Everything stays inside `temp`.
    static func renderRecovery(temp: URL, secrets: SecretStore, to url: URL) async throws {
        var settings = AppSettings()
        settings.behaviour.ejectWhenDone = true       // `BusyDisc` never passes an eject on
        let config = PipelineConfig(settings: settings, destinationRoot: temp.appending(path: "library"),
                                    workingFolder: temp.appending(path: "work"))
        let model = AppModel(store: SettingsStore(folder: temp.appending(path: "recovery")), secrets: secrets, services: {
            JobServices(reader: QuickReader(), processor: UnreachableLibrary(), lookup: SampleLookup(),
                        performer: BusyDisc(others: LivePerformer(removableRoots: [config.workingFolder])), config: config)
        }, live: false)
        let lost = model.queue.add(DetectedDisc(bsdName: "disk6", volumeLabel: "57032D1D2D3D4", kind: .dvd, source: .device("/dev/rdisk6")))
        try await until { lost.state == .needsConfirmation }
        model.queue.confirm(lost, movie: TMDBMovie(id: 11708, title: "Chitty Chitty Bang Bang", releaseDate: "1968-12-16", runtime: 145))
        try await until { lost.state == .ripping || lost.state == .processing || lost.state.isFinished }
        if lost.state == .ripping { model.queue.driveLost(lost) }
        // The rip finished too fast to drop out: use a slower second try for the Rip Again row.
        let back = model.queue.add(DetectedDisc(bsdName: "disk7", volumeLabel: "57032D1D2D3D4", kind: .dvd, source: .device("/dev/rdisk7")))
        try await until { back.state == .needsConfirmation }
        let copy = model.queue.add(DetectedDisc(bsdName: "disk8", volumeLabel: "SAMPLE_FILM", kind: .dvd, source: .device("/dev/rdisk8")))
        try await until { copy.state == .needsConfirmation }
        model.queue.confirm(copy, movie: TMDBMovie(id: 101, title: "Sample Film", releaseDate: "2019-10-04", runtime: 133))
        try await until { if case .waitingForLibrary = copy.state { true } else { false } }
        try render(MenuView(model: model), to: url)
    }

    /// A film and an episode whose drives get stuck.
    static func renderStall(temp: URL, secrets: SecretStore, to url: URL) async throws {
        let config = PipelineConfig(settings: AppSettings(), destinationRoot: temp.appending(path: "library"), workingFolder: temp.appending(path: "work"))
        let model = AppModel(store: SettingsStore(folder: temp.appending(path: "stall")), secrets: secrets, services: {
            JobServices(reader: StuckReader(), processor: SampleProcessor(), lookup: SampleLookup(), performer: DryRunPerformer(), config: config)
        }, live: false)
        model.queue.stallLimit = .milliseconds(200)
        let job = model.queue.add(DetectedDisc(bsdName: "disk4", volumeLabel: "SAMPLE_FILM", kind: .dvd, source: .device("/dev/rdisk4")))
        try await until { job.state == .needsConfirmation }
        model.queue.confirm(job, movie: TMDBMovie(id: 101, title: "Sample Film", releaseDate: "2019-10-04", runtime: 133))
        try await until { job.stall != nil }
        try render(MenuView(model: model), to: url)
        model.queue.cancel(job)
    }

    static func until(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        guard condition() else { throw CocoaError(.featureUnsupported) }
    }

    /// A two-second test picture, for windows that show what the library has.
    static func sampleVideo(at url: URL) async throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try await SystemProcessRunner().runChecked(ToolLocator().locate(.ffmpeg), arguments: [
            "-v", "error", "-nostdin", "-f", "lavfi", "-i", "testsrc=size=1280x720:rate=25", "-f", "lavfi", "-i", "sine", "-t", "2",
            "-c:v", "hevc_videotoolbox", "-c:a", "aac", "-ac", "2", url.path])
    }

    /// For views that load their content with `.task`: on screen for a moment first.
    static func renderAfterLoading<V: View>(_ view: V, to url: URL) async throws {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        try draw(host, window: window, to: nil)
        try await Task.sleep(for: .milliseconds(600))
        try draw(host, window: window, to: url)
    }

    static func draw<V: View>(_ host: NSHostingView<V>, window: NSWindow, to url: URL?) throws {
        host.appearance = NSAppearance(named: .aqua)
        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        host.display()
        guard let url else { window.orderBack(nil); return }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CocoaError(.fileWriteUnknown) }
        host.cacheDisplay(in: host.bounds, to: rep)
        window.orderOut(nil)
        try rep.representation(using: .png, properties: [:])!.write(to: url)
    }

    /// Hosts the view in an offscreen window so AppKit-backed controls draw for real.
    static func render<V: View>(_ view: V, to url: URL) throws {
        // Light appearance and an explicit background: cacheDisplay skips the window's own.
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        host.appearance = NSAppearance(named: .aqua)
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: NSSize(width: max(size.width, 200), height: min(max(size.height, 100), 1400)))
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.backgroundColor = .windowBackgroundColor
        host.layoutSubtreeIfNeeded()
        host.display()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CocoaError(.fileWriteUnknown) }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try png.write(to: url)
    }
}

struct SampleReader: DiscReading {
    static let titles = [
        DiscTitle(index: 0, durationSeconds: 7_984, sizeBytes: 38_400_000_000, chapterCount: 24, sourceFile: "00800.mpls"),
        DiscTitle(index: 1, durationSeconds: 7_990, sizeBytes: 38_500_000_000, chapterCount: 24, sourceFile: "00801.mpls"),
        DiscTitle(index: 2, durationSeconds: 7_979, sizeBytes: 38_300_000_000, chapterCount: 24, sourceFile: "00802.mpls"),
    ]

    func info(_ source: MakeMKVArguments.Source, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> DiscInfo {
        DiscInfo(kind: .bluray, name: "Sample", volumeLabel: nil, titles: [Self.titles[0], DiscTitle(index: 3, durationSeconds: 900)])
    }

    func rip(_ source: MakeMKVArguments.Source, title: Int, into folder: URL, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> URL {
        onProgress?(RipProgress(step: "Saving to MKV file", fraction: 0.42))
        try await Task.sleep(for: .seconds(3600))
        return folder.appending(path: "title_t00.mkv")
    }
}

/// Reports a read error and then nothing more.
struct StuckReader: DiscReading {
    func info(_ source: MakeMKVArguments.Source, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> DiscInfo {
        try await SampleReader().info(source, onProgress: onProgress)
    }
    func rip(_ source: MakeMKVArguments.Source, title: Int, into folder: URL, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> URL {
        onProgress?(RipProgress(step: "Saving to MKV file", fraction: 0.31))
        onProgress?(RipProgress(step: "Saving to MKV file", fraction: 0.31, message: "Error 'Sample read error' occurred while reading the disc"))
        try await Task.sleep(for: .seconds(3600))
        return folder.appending(path: "title_t00.mkv")
    }
}

struct SampleSeriesReader: DiscReading {
    static let titles = [(0, 13_199), (1, 4_360), (2, 2_975), (3, 2_927), (4, 2_937), (5, 310)].map { DiscTitle(index: $0.0, durationSeconds: $0.1, sizeBytes: 1_700_000_000) }
    func info(_ source: MakeMKVArguments.Source, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> DiscInfo {
        DiscInfo(kind: .dvd, name: nil, volumeLabel: nil, titles: Self.titles)
    }
    func rip(_ source: MakeMKVArguments.Source, title: Int, into folder: URL, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> URL {
        try await SampleReader().rip(source, title: title, into: folder, onProgress: onProgress)
    }
}

struct SampleSeriesLookup: SeriesLookup {
    static let episodes = ["Pilot", "The Long Way Round", "Night Shift", "Old Friends", "Out of Office", "Last Orders"].enumerated().map {
        TMDBEpisode(id: $0.offset, name: $0.element, seasonNumber: 1, episodeNumber: $0.offset + 1, runtime: $0.offset == 0 ? 72 : 48)
    }
    func identify(_ query: SeriesQuery) async throws -> [SeriesMatch] {
        [TMDBSeries(id: 201, name: "Sample Series", firstAirDate: "1983-12-15", seasons: [.init(seasonNumber: 0), .init(seasonNumber: 1)]),
         TMDBSeries(id: 202, name: "Sample Series: The Return", firstAirDate: "2004-01-10", seasons: [.init(seasonNumber: 1), .init(seasonNumber: 2)])]
            .map { SeriesMatch(series: $0, score: 1, similarity: 1) }
    }
    func episodes(seriesID: Int, season: Int) async throws -> [TMDBEpisode] { Self.episodes }
}

struct SampleProcessor: FilmProcessing {
    func run(_ job: FilmJob, config: PipelineConfig, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> PipelineReport {
        throw CancellationError()
    }
    func deliver(_ prepared: PreparedFilm, to root: URL, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> PipelineReport {
        throw CancellationError()
    }
}

struct SampleLookup: TitleLookup {
    func identify(query: TitleQuery, discRuntimeSeconds: Int?) async throws -> [TitleMatch] {
        let films = [
            TMDBMovie(id: 101, title: query.title, releaseDate: "2019-10-04", runtime: 133),
            TMDBMovie(id: 102, title: "\(query.title) Returns", releaseDate: "2022-06-17", runtime: 118),
            TMDBMovie(id: 103, title: "\(query.title) (Remake)", releaseDate: "1986-03-01", runtime: 95),
        ]
        return TitleMatcher.rank(films, query: query, discRuntimeSeconds: discRuntimeSeconds)
    }
}

/// Rips instantly into a 1-byte file (snapshot only).
struct QuickReader: DiscReading {
    func info(_ source: MakeMKVArguments.Source, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> DiscInfo {
        try await SampleReader().info(source, onProgress: onProgress)
    }
    func rip(_ source: MakeMKVArguments.Source, title: Int, into folder: URL, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> URL {
        onProgress?(RipProgress(step: "Saving to MKV file", fraction: 0.73))
        try await Task.sleep(for: .milliseconds(300))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "title_t00.mkv")
        try Data([0]).write(to: file)
        return file
    }
}

/// Every eject fails as if another program were using the disc; no real disk is touched.
struct BusyDisc: ActionPerformer {
    let others: LivePerformer
    var isDryRun: Bool { false }
    func perform(_ action: Action, progress: (@Sendable (String) -> Void)?) async throws {
        if case .eject = action {
            throw ProcessError.nonZeroExit(tool: "diskutil", code: 1, stderrTail: """
                Unmount of disk4 failed: at least one volume could not be unmounted
                Unmount was dissented by PID 612 (/Applications/Sample Player.app/Contents/MacOS/Sample Player)
                Dissenter parent PPID 1 (/sbin/launchd)

                """)
        }
        try await others.perform(action, progress: progress)
    }
}

/// Encodes "fine", then finds the share gone (snapshot only).
struct UnreachableLibrary: FilmProcessing {
    func run(_ job: FilmJob, config: PipelineConfig, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> PipelineReport {
        let probe = #"{"streams":[{"index":0,"codec_type":"video","codec_name":"mpeg2video","width":720,"height":576}],"format":{}}"#
        let media = try FFProbeParser.parse(Data(probe.utf8))
        let plan = try MediaPlanner.plan(media, context: PlanningContext(discKind: .dvd, originalLanguage: .english),
                                         preferences: PlanningPreferences())
        let folder = config.workingFolder.appending(path: "job-\(job.item.id)")
        let prepared = PreparedFilm(item: job.item, jobFolder: folder, encoded: folder.appending(path: "film.mkv"), subtitles: [:],
                                    missingSubtitles: [:], plan: plan, scanType: nil, notes: [], settings: config.settings)
        throw PipelineError.libraryUnavailable(prepared, reason: "The share disconnected before the copy (/Volumes/Films is gone). The encoded film is kept.")
    }
    func deliver(_ prepared: PreparedFilm, to root: URL, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> PipelineReport {
        throw CancellationError()
    }
}
