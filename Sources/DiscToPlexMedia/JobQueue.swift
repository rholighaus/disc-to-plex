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
    /// Copies an already encoded film into the library (retry after the library was unreachable).
    func deliver(_ prepared: PreparedFilm, to root: URL, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> PipelineReport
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
    /// Encoded, but the library couldn't be reached; the files wait for "Retry copy".
    case waitingForLibrary(String)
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
    /// The encoded film while it waits for the library (`.waitingForLibrary`).
    public internal(set) var prepared: PreparedFilm?
    /// The drive disconnected during this job's rip, or the disk was too full to start it;
    /// the same disc put back in can pick up the confirmed film from here.
    public internal(set) var canResume = false
    /// The unfinished job for this same disc (`canResume`), for "Rip Again".
    public internal(set) var earlierAttempt: Job?
    /// Why this job isn't ripping yet, while films ahead of it still use the disk.
    public internal(set) var waitingForSpace: String?
    public internal(set) var notes: [String] = []
    /// What the user should see in the menu (a failed eject, missing subtitles), unlike
    /// `notes`, which also log every routine step.
    public internal(set) var warnings: [String] = []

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
    @ObservationIgnored private let freeSpace: @MainActor (URL) -> Int64?
    @ObservationIgnored private var ripTask: Task<Void, Never>?
    @ObservationIgnored private var processTask: Task<Void, Never>?
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored let currentYear = Calendar.current.component(.year, from: Date())

    /// `freeSpace` is replaced in tests.
    public init(freeSpace: @escaping @MainActor (URL) -> Int64? = { FreeSpace.available(at: $0) },
                makeServices: @escaping @MainActor () -> JobServices) {
        self.freeSpace = freeSpace
        self.makeServices = makeServices
    }

    public var isBusy: Bool { jobs.contains { !$0.state.isFinished } }

    /// Something is running, as opposed to waiting for the user, the library or disk space.
    public var isWorking: Bool {
        jobs.contains {
            switch $0.state {
            case .reading, .ripping, .waitingToProcess, .processing: return true
            default: return false
            }
        }
    }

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

    /// "Retry copy": reconnects (the sign-in window may show: the user asked) and copies
    /// the kept encode into the library. No re-encode.
    public func retryDelivery(_ job: Job) {
        guard case .waitingForLibrary = job.state, let prepared = job.prepared else { return }
        set(job, .processing)
        job.step = "Connecting to the library"
        tasks[job.id] = Task {
            let services = job.services
            do {
                let root = try await services.destination.root(allowUI: true)
                guard job.state == .processing else { return }
                let report = try await services.processor.deliver(prepared, to: root, onEvent: { event in
                    Task { @MainActor in Self.apply(event, to: job) }
                })
                guard job.state == .processing else { return }
                job.prepared = nil
                await finish(job, report: report)
            } catch {
                guard job.state == .processing else { return }
                failOrWait(job, error)
            }
            pump()   // a disc may be waiting for the space this film used
        }
    }

    /// The disc vanished while ripping (usually a USB drive dropping off). Unlike a
    /// cancel, it says so, and the confirmed film is kept for when the disc comes back.
    public func driveLost(_ job: Job) {
        guard job.state == .ripping else { cancel(job); return }
        let percent = job.progress.map { " at \(Int($0 * 100))%" } ?? ""
        tasks[job.id]?.cancel()
        job.canResume = true
        job.progress = nil
        set(job, .failed("The drive disconnected during the rip\(percent). Check the cable or port, then put the disc back in."))
        pump()
    }

    /// "Rip Again" for a disc whose earlier rip was cut off: the film and title confirmed
    /// then, no new confirmation. The old row goes.
    public func ripAgain(_ job: Job) {
        guard job.state == .needsConfirmation, let earlier = job.earlierAttempt,
              let movie = earlier.movie, let title = earlier.title,
              let same = job.discInfo?.titles.first(where: { $0.index == title.index }) else { return }
        job.movie = movie
        job.title = same
        job.titleReason = earlier.titleReason
        job.earlierAttempt = nil
        jobs.removeAll { $0 === earlier }
        set(job, .waitingToRip)
        pump()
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
                    job.warnings.append("TMDB lookup failed: \(error)")
                }
            }
            guard job.state == .reading else { return }
            job.earlierAttempt = jobs.last { earlier in
                earlier.canResume && earlier.movie != nil && earlier.title != nil
                    && earlier.discInfo.map { $0.isSameDisc(as: info) } == true
            }
            set(job, .needsConfirmation)
        } catch {
            guard job.state == .reading else { return }
            set(job, .failed("Could not read the disc: \(error)"))
        }
    }

    private func pump() {
        while ripTask == nil, let next = jobs.first(where: { $0.state == .waitingToRip }) {
            guard hasSpace(for: next) else {
                if next.state == .waitingToRip { break }   // waits for the films ahead of it
                continue                                   // failed: on to the next disc
            }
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

    /// Checks the working folder's disk before a rip. Too full: the job waits while other
    /// films will still free space, and fails otherwise. A dry run only warns.
    private func hasSpace(for job: Job) -> Bool {
        job.waitingForSpace = nil
        let others = jobs.filter { $0 !== job && !$0.isDryRun }
        let unencoded = others.filter { $0.state == .waitingToProcess || $0.state == .processing }
        guard let needed = SpaceCheck.bytesNeeded(titleBytes: job.title?.sizeBytes ?? 0,
                                                  unencodedRips: unencoded.map { $0.title?.sizeBytes ?? 0 }),
              let free = freeSpace(job.services.config.workingFolder), free < needed else { return true }
        let amounts = "about \(needed.formatted(.byteCount(style: .file))) needed, \(free.formatted(.byteCount(style: .file))) free"
        if job.isDryRun {
            job.warnings.append("Not enough disk space for a real run: \(amounts).")
            return true
        }
        let waitsForLibrary = others.contains { if case .waitingForLibrary = $0.state { true } else { false } }
        if !unencoded.isEmpty || waitsForLibrary {
            job.waitingForSpace = "Waiting for disk space until earlier films are in the library (\(amounts))"
        } else {
            job.canResume = true
            set(job, .failed("Not enough disk space for this disc: \(amounts). Free some space, then put the disc back in."))
        }
        return false
    }

    private func rip(_ job: Job) async {
        guard let title = job.title, let movie = job.movie else { return }
        // Connect to the library first (mounting the share, in dry-run too) and stop a
        // duplicate before the rip rather than after the encode.
        job.step = "Checking the library"
        do {
            // The user just confirmed the film, so a sign-in window is fine here.
            let root = try await job.services.destination.root(allowUI: true)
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
        // Silent: nobody may be at the Mac when a long encode ends.
        let destination = services.destination
        config.reconnect = { try await destination.root() }
        let filmJob = FilmJob(rippedFile: file, movie: movie, discKind: job.discInfo?.kind ?? job.disc.kind)
        do {
            let report = try await services.processor.run(filmJob, config: config, onEvent: { event in
                Task { @MainActor in Self.apply(event, to: job) }
            })
            guard job.state == .processing else { return }
            await finish(job, report: report)
        } catch {
            guard job.state == .processing else { return }
            failOrWait(job, error)
        }
    }

    /// After the copy: remove the rip, tell Plex, done.
    private func finish(_ job: Job, report: PipelineReport) async {
        let services = job.services
        job.report = report
        job.notes += report.notes
        for (kind, reason) in report.missingSubtitles.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            job.warnings.append("No \(kind.rawValue) subtitles: \(reason)")
        }
        if let file = job.rippedFile, !services.config.settings.behaviour.keepTempFiles {
            try? await services.performer.perform(.remove(file.deletingLastPathComponent()))
        }
        if let library = services.library, let movie = job.movie {
            job.step = "Updating Plex"
            job.progress = nil
            job.notes += await library.filmAdded(movie: movie, videoPath: report.videoPath)
        }
        job.progress = nil
        set(job, .done)
    }

    /// An unreachable library keeps the encode and waits for "Retry copy"; anything else fails.
    private func failOrWait(_ job: Job, _ error: Error) {
        if case PipelineError.libraryUnavailable(let prepared, let reason) = error {
            job.prepared = prepared
            job.progress = nil
            set(job, .waitingForLibrary(reason))
        } else {
            set(job, .failed("Processing failed: \(error)"))
        }
    }

    // MARK: Helpers

    private func set(_ job: Job, _ state: JobState) {
        job.state = state
        if state.isFinished { tasks[job.id] = nil }
        if state.isFinished || state.needsUser { onChange?(job) }
        if case .waitingForLibrary = state { onChange?(job) }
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
            job.warnings.append("Could not eject the disc: \(error)")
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
