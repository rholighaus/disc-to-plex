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
        try render(TitleWindow(model: model), to: folder.appending(path: "title.png"))
        try render(TitlePicker(job: waiting, titles: SampleReader.titles, pick: { _ in }), to: folder.appending(path: "title-picker.png"))
        try render(GeneralSettings(model: model).frame(width: 560), to: folder.appending(path: "settings-general.png"))
        try render(EncodingSettings(settings: .constant(AppSettings().encoding)).frame(width: 560), to: folder.appending(path: "settings-encoding.png"))
        try render(SubtitleSettings(settings: .constant(AppSettings().subtitles)).frame(width: 560), to: folder.appending(path: "settings-subtitles.png"))
        try render(AccountSettings(secrets: secrets).frame(width: 560), to: folder.appending(path: "settings-accounts.png"))
        try render(UpdateSettings(updater: model.updater).frame(width: 560), to: folder.appending(path: "settings-updates.png"))
        try render(PlexSettings(model: model).frame(width: 560), to: folder.appending(path: "settings-plex.png"))
        try? FileManager.default.removeItem(at: temp)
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

    static func until(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        guard condition() else { throw CocoaError(.featureUnsupported) }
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
        let folder = config.workingFolder.appending(path: "job-\(job.movie.id)")
        let prepared = PreparedFilm(movie: job.movie, jobFolder: folder, encoded: folder.appending(path: "film.mkv"), subtitles: [:],
                                    missingSubtitles: [:], plan: plan, scanType: nil, notes: [], settings: config.settings)
        throw PipelineError.libraryUnavailable(prepared, reason: "The share disconnected before the copy (/Volumes/Films is gone). The encoded film is kept.")
    }
    func deliver(_ prepared: PreparedFilm, to root: URL, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> PipelineReport {
        throw CancellationError()
    }
}
