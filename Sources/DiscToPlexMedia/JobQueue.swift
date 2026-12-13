import DiscToPlexCore
import Foundation
import Observation

// MARK: - Seams (real implementations below; tests use fakes)

public protocol DiscReading: Sendable {
    func info(_ source: MakeMKVArguments.Source, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> DiscInfo
    func rip(_ source: MakeMKVArguments.Source, title: Int, into folder: URL, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> URL
}

public protocol FilmProcessing: Sendable {
    func run(_ job: FilmJob, config: PipelineConfig, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> PipelineReport
}

public protocol TitleLookup: Sendable {
    func identify(query: TitleQuery, discRuntimeSeconds: Int?) async throws -> [TitleMatch]
}

extension DiscRipper: DiscReading {}
extension FilmPipeline: FilmProcessing {}
extension TitleIdentifier: TitleLookup {}

/// What one job needs, built from the settings in force when the job starts.
public struct JobServices: Sendable {
    public var reader: DiscReading
    public var processor: FilmProcessing
    public var lookup: TitleLookup?
    public var performer: ActionPerformer
    public var config: PipelineConfig
    /// Mounts the share if needed; its answer replaces `config.destinationRoot`.
    public var destination: DestinationResolving
    /// Plex scan and Home Assistant; nil to skip both.
    public var library: LibraryNotifying?

    public init(reader: DiscReading, processor: FilmProcessing, lookup: TitleLookup?, performer: ActionPerformer, config: PipelineConfig,
                destination: DestinationResolving? = nil, library: LibraryNotifying? = nil) {
        self.reader = reader
        self.processor = processor
        self.lookup = lookup
        self.performer = performer
        self.config = config
        self.destination = destination ?? FixedDestination(config.destinationRoot)
        self.library = library
    }
}

/// A destination that is already there (tests, snapshots).
public struct FixedDestination: DestinationResolving {
    let url: URL
    public init(_ url: URL) { self.url = url }
    public func root() async throws -> URL { url }
}

// MARK: - Job

public enum JobState: Sendable, Equatable {
    case reading
    /// Waiting for the user to confirm the film (title window).
    case needsConfirmation
    /// The film is known but several disc titles fit; the user picks one.
    case needsTitlePick([DiscTitle])
    case waitingToRip
    case ripping
    case waitingToProcess
    case processing
    case done
    case failed(String)
    case cancelled

    public var isFinished: Bool {
        switch self {
        case .done, .failed, .cancelled: return true
        default: return false
        }
    }

    public var needsUser: Bool {
        switch self {
        case .needsConfirmation, .needsTitlePick: return true
        default: return false
        }
    }
}

@MainActor @Observable
public final class Job: Identifiable {
    public let id = UUID()
    public let disc: DetectedDisc
    public let services: JobServices
    public internal(set) var state: JobState = .reading
    public internal(set) var discInfo: DiscInfo?
    /// Ranked TMDB suggestions (best first); empty without a TMDB key.
    public internal(set) var matches: [TitleMatch] = []
    public internal(set) var movie: TMDBMovie?
    public internal(set) var title: DiscTitle?
    public internal(set) var titleReason: MainTitleSelector.Reason?
    public internal(set) var step = ""
    public internal(set) var progress: Double?
    public internal(set) var rippedFile: URL?
    public internal(set) var report: PipelineReport?
    public internal(set) var notes: [String] = []

    public var isDryRun: Bool { services.performer.isDryRun }

    init(disc: DetectedDisc, services: JobServices) {
        self.disc = disc
        self.services = services
    }

    public var displayName: String {
        if let movie { return movie.year.map { "\(movie.title) (\($0))" } ?? movie.title }
        return disc.volumeLabel ?? "Disc"
    }
}

// MARK: - Queue

/// Runs jobs through read → confirm → rip → process. One rip and one process run at
/// a time, so the next disc rips while the previous one encodes.
@MainActor @Observable
public final class JobQueue {
    public private(set) var jobs: [Job] = []
    /// Called when a job needs the user, finishes or fails (notifications).
    @ObservationIgnored public var onChange: ((Job) -> Void)?

    @ObservationIgnored private let makeServices: @MainActor () -> JobServices
    @ObservationIgnored private var ripTask: Task<Void, Never>?
    @ObservationIgnored private var processTask: Task<Void, Never>?
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored let currentYear = Calendar.current.component(.year, from: Date())

    public init(makeServices: @escaping @MainActor () -> JobServices) {
        self.makeServices = makeServices
    }

    public var isBusy: Bool { jobs.contains { !$0.state.isFinished } }

    // MARK: Entry points

    @discardableResult
    public func add(_ disc: DetectedDisc) -> Job {
        let job = Job(disc: disc, services: makeServices())
        jobs.append(job)
        tasks[job.id] = Task { await self.read(job) }
        return job
    }

    /// The user confirmed the film in the title window.
    public func confirm(_ job: Job, movie: TMDBMovie) {
        guard job.state == .needsConfirmation, let info = job.discInfo else { return }
        job.movie = movie
        switch MainTitleSelector.select(from: info.titles, tmdbRuntimeMinutes: movie.runtime) {
        case .selected(let title, let reason):
            job.title = title
            job.titleReason = reason
            set(job, .waitingToRip)
        case .ambiguous(let titles):
            set(job, .needsTitlePick(titles))
        case .noTitles:
            set(job, .failed("The disc has no usable titles."))
        }
        pump()
    }

    public func pickTitle(_ job: Job, _ title: DiscTitle) {
        guard case .needsTitlePick = job.state else { return }
        job.title = title
        set(job, .waitingToRip)
        pump()
    }

    /// Manual search from the title window.
    public func search(_ job: Job, text: String) async throws {
        guard let lookup = job.services.lookup,
              let query = LabelCleaner.clean(text, currentYear: currentYear, keepCase: true) else { return }
        job.matches = try await lookup.identify(query: query, discRuntimeSeconds: job.discInfo?.titles.map(\.durationSeconds).max())
    }

    public func cancel(_ job: Job) {
        guard !job.state.isFinished else { return }
        tasks[job.id]?.cancel()
        set(job, .cancelled)
        pump()
    }

    public func removeFinished() {
        jobs.removeAll { $0.state.isFinished }
    }

    public func job(forBSDName bsd: String) -> Job? {
        jobs.last { $0.disc.bsdName == bsd && !$0.state.isFinished }
    }

    // MARK: Stages

    private func read(_ job: Job) async {
        job.step = "Reading disc"
        do {
            let info = try await job.services.reader.info(job.disc.source, onProgress: progressSink(job))
            job.discInfo = info
            job.progress = nil
            if let lookup = job.services.lookup,
               let query = LabelCleaner.query(volumeLabel: job.disc.volumeLabel ?? info.volumeLabel, discName: info.name, currentYear: currentYear) {
                do {
                    job.matches = try await lookup.identify(query: query, discRuntimeSeconds: info.titles.map(\.durationSeconds).max())
                } catch {
                    job.notes.append("TMDB lookup failed: \(error)")
                }
            }
            guard job.state == .reading else { return }
            set(job, .needsConfirmation)
        } catch {
            guard job.state == .reading else { return }
            set(job, .failed("Could not read the disc: \(error)"))
        }
    }

    private func pump() {
        if ripTask == nil, let next = jobs.first(where: { $0.state == .waitingToRip }) {
            set(next, .ripping)
            ripTask = Task {
                await self.rip(next)
                self.ripTask = nil
                self.pump()
            }
        }
        if processTask == nil, let next = jobs.first(where: { $0.state == .waitingToProcess }) {
            set(next, .processing)
            processTask = Task {
                await self.process(next)
                self.processTask = nil
                self.pump()
            }
        }
    }

    private func rip(_ job: Job) async {
        guard let title = job.title, let movie = job.movie else { return }
        // Connect to the library first (mounting the share, in dry-run too) and stop a
        // duplicate before the rip rather than after the encode.
        job.step = "Checking the library"
        do {
            let root = try await job.services.destination.root()
            let existing = root.appending(path: job.services.config.settings.naming.moviePath(title: movie.title, year: movie.year, tmdbID: movie.id))
            if FileManager.default.fileExists(atPath: existing.path) {
                guard job.state == .ripping else { return }
                set(job, .failed("Already in the library: \(existing.path)"))
                return
            }
        } catch {
            guard job.state == .ripping else { return }
            set(job, .failed("Library unavailable: \(error)"))
            return
        }
        guard job.state == .ripping else { return }
        job.step = "Ripping title \(title.index) (\(title.formattedDuration))"
        job.progress = 0
        let folder = job.services.config.workingFolder.appending(path: "rip-\(movie.id)-\(job.id.uuidString.prefix(8))")
        do {
            let file = try await job.services.reader.rip(job.disc.source, title: title.index, into: folder, onProgress: progressSink(job))
            guard job.state == .ripping else { return }
            job.rippedFile = file
            job.progress = nil
            set(job, .waitingToProcess)
            await ejectIfWanted(job)
        } catch {
            guard job.state == .ripping else { return }
            set(job, .failed("Rip failed: \(error)"))
        }
    }

    private func process(_ job: Job) async {
        guard let file = job.rippedFile, let movie = job.movie else { return }
        let services = job.services
        // A dry-run rip writes nothing, so there is no file to probe and plan from.
        if services.performer.isDryRun && !FileManager.default.fileExists(atPath: file.path) {
            job.notes.append("Dry run: the encode plan needs the ripped file, so this job stops after the rip step.")
            set(job, .done)
            return
        }
        job.step = "Connecting to the library"
        var config = services.config
        do {
            config.destinationRoot = try await services.destination.root()
        } catch {
            guard job.state == .processing else { return }
            set(job, .failed("Library unavailable: \(error)"))
            return
        }
        guard job.state == .processing else { return }
        job.step = "Processing"
        let filmJob = FilmJob(rippedFile: file, movie: movie, discKind: job.discInfo?.kind ?? job.disc.kind)
        do {
            let report = try await services.processor.run(filmJob, config: config, onEvent: { event in
                Task { @MainActor in Self.apply(event, to: job) }
            })
            guard job.state == .processing else { return }
            job.report = report
            job.notes += report.notes
            if !services.config.settings.behaviour.keepTempFiles {
                try? await services.performer.perform(.remove(file.deletingLastPathComponent()))
            }
            if let library = services.library {
                job.step = "Updating Plex"
                job.progress = nil
                job.notes += await library.filmAdded(movie: movie, videoPath: report.videoPath)
            }
            job.progress = nil
            set(job, .done)
        } catch {
            guard job.state == .processing else { return }
            set(job, .failed("Processing failed: \(error)"))
        }
    }

    // MARK: Helpers

    private func set(_ job: Job, _ state: JobState) {
        job.state = state
        if state.isFinished { tasks[job.id] = nil }
        if state.isFinished || state.needsUser { onChange?(job) }
        if case .failed(let reason) = state, let library = job.services.library {
            let movie = job.movie, label = job.displayName
            Task {
                let notes = await library.jobFailed(movie: movie, label: label, reason: reason)
                job.notes += notes
            }
        }
    }

    /// Ejects a real disc once it is ripped, so the next one can go in while this one encodes.
    private func ejectIfWanted(_ job: Job) async {
        guard job.services.config.settings.behaviour.ejectWhenDone, case .device = job.disc.source,
              let device = job.disc.bsdName else { return }
        do {
            try await job.services.performer.perform(.eject(device: device))
            if job.isDryRun { job.notes.append("Dry run: would eject the disc.") }
        } catch {
            job.notes.append("Could not eject the disc: \(error)")
        }
    }

    private func progressSink(_ job: Job) -> @Sendable (RipProgress) -> Void {
        { p in Task { @MainActor in
            if !p.step.isEmpty { job.step = p.step }
            job.progress = p.fraction
        } }
    }

    static func apply(_ event: PipelineEvent, to job: Job) {
        switch event {
        case .probing: job.step = "Checking streams"; job.progress = nil
        case .measuringInterlace: job.step = "Checking for interlacing"
        case .planned: break
        case .encoding(let f): job.step = "Encoding"; job.progress = f
        case .subtitles(let kind): job.step = "Subtitles (\(kind.rawValue))"; job.progress = nil
        case .copying: job.step = "Copying to library"; job.progress = nil
        case .finished: job.step = "Finished"
        }
    }
}
