import AppKit
import DiscToPlexCore
import DiscToPlexMedia
import SwiftUI

/// `DiscToPlex --snapshot <folder>` renders the main views with sample data to PNGs and
/// quits. For checking layouts and making screenshots; it uses a throwaway settings
/// folder, an in-memory secret store and dry-run, so it touches nothing real.
@MainActor
enum Snapshot {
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

        try render(MenuView(model: model), to: folder.appending(path: "menu.png"))
        try render(TitleWindow(model: model), to: folder.appending(path: "title.png"))
        try render(TitlePicker(job: waiting, titles: SampleReader.titles, pick: { _ in }), to: folder.appending(path: "title-picker.png"))
        try render(GeneralSettings(model: model).frame(width: 560), to: folder.appending(path: "settings-general.png"))
        try render(EncodingSettings(settings: .constant(AppSettings().encoding)).frame(width: 560), to: folder.appending(path: "settings-encoding.png"))
        try render(SubtitleSettings(settings: .constant(AppSettings().subtitles)).frame(width: 560), to: folder.appending(path: "settings-subtitles.png"))
        try render(AccountSettings(secrets: secrets).frame(width: 560), to: folder.appending(path: "settings-accounts.png"))
        try render(PlexSettings(model: model).frame(width: 560), to: folder.appending(path: "settings-plex.png"))
        try? FileManager.default.removeItem(at: temp)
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
