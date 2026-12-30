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

public protocol SeriesLookup: Sendable {
    func identify(_ query: SeriesQuery) async throws -> [SeriesMatch]
    func episodes(seriesID: Int, season: Int) async throws -> [TMDBEpisode]
}

extension SeriesIdentifier: SeriesLookup {}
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
    public var seriesLookup: SeriesLookup?
    /// Where episodes go; nil until TV series have an address in Settings.
    public var tvDestination: DestinationResolving?
    public var tvLibrary: LibraryNotifying?
    /// Adds what needs the Keychain (TMDB, OpenSubtitles, Plex). Run once, off the main
    /// thread, before the disc is read; nil when there is nothing to add.
    public var complete: (@Sendable () async -> JobServices)?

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
    /// Nothing to do: the film or episode is already in the library.
    case skipped(String)
    case failed(String)
    case cancelled

    public var isFinished: Bool {
        switch self {
        case .done, .skipped, .failed, .cancelled: return true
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

/// What the episodes ripped from one disc share.
@MainActor
final class DiscRun {
    var anyRipped = false
    var ejected = false
}

/// A disc from going in to coming out. The next one gets the same device name, so only this
/// tells whether the disc in the drive is still the job's.
@MainActor
final class DiscStay {
    var isOver = false
}

/// Everything that changes while a drive delivers data. As long as one of them does, it isn't stuck.
struct RipMovement: Equatable {
    var step = ""
    var fraction = 0.0
    var current = 0.0
    var bytes = 0
}

@MainActor @Observable
public final class Job: Identifiable {
    public let id = UUID()
    public let disc: DetectedDisc
    public internal(set) var services: JobServices
    public internal(set) var state: JobState = .reading
    public internal(set) var discInfo: DiscInfo?
    /// Ranked TMDB suggestions (best first); empty without a TMDB key.
    public internal(set) var matches: [TitleMatch] = []
    /// The confirmed film or episode.
    public internal(set) var item: LibraryItem?
    /// What the user chose for a version already in the library.
    public internal(set) var existing: ExistingChoice = .skip
    /// What the label says when read as a TV disc's, and TMDB's suggestions for it.
    public internal(set) var seriesQuery: SeriesQuery?
    public internal(set) var seriesMatches: [SeriesMatch] = []
    /// The disc looks like TV, so the window starts with series.
    public internal(set) var looksLikeSeries = false
    /// Shared with the other episodes from this disc; nil for a film.
    @ObservationIgnored var run: DiscRun?
    @ObservationIgnored let stay: DiscStay
    public internal(set) var title: DiscTitle?
    public internal(set) var titleReason: MainTitleSelector.Reason?
    public internal(set) var step = ""
    public internal(set) var progress: Double?
    public internal(set) var rippedFile: URL?
    /// Where this job rips to; removed when the job ends, however it ends.
    var ripFolder: URL?
    public internal(set) var report: PipelineReport?
    /// The encoded film while it waits for the library (`.waitingForLibrary`).
    public internal(set) var prepared: PreparedFilm?
    /// The drive disconnected during this job's rip, or the disk was too full to start it;
    /// the same disc put back in can pick up the confirmed film from here.
    public internal(set) var canResume = false
    /// The unfinished job for this same disc (`canResume`), for "Rip Again"; several when
    /// they are episodes.
    public internal(set) var earlierAttempts: [Job] = []
    public var earlierAttempt: Job? { earlierAttempts.first }
    /// Why this job isn't ripping yet, while films ahead of it still use the disk.
    public internal(set) var waitingForSpace: String?
    public internal(set) var notes: [String] = []
    /// What the user should see in the menu (a failed eject, missing subtitles), unlike
    /// `notes`, which also log every routine step.
    public internal(set) var warnings: [String] = []
    /// macOS refused to eject the disc because the screen is locked; it comes out after that.
    public internal(set) var ejectsAfterUnlock = false
    /// Set while the drive makes no progress, for the user to decide; gone as soon as it moves on.
    public internal(set) var stall: String?
    @ObservationIgnored var movement = RipMovement()
    @ObservationIgnored var stallNoticeAt: SuspendingClock.Instant?
    /// The last trouble MakeMKV reported.
    @ObservationIgnored var toolTrouble: (text: String, at: SuspendingClock.Instant)?

    public var isDryRun: Bool { services.performer.isDryRun }

    init(disc: DetectedDisc, services: JobServices, stay: DiscStay) {
        self.stay = stay
        self.disc = disc
        self.services = services
    }

    public var movie: TMDBMovie? { item?.movie }

    public var displayName: String { item?.displayName ?? disc.volumeLabel ?? "Disc" }

    /// For "Rip Again": the film, or how many episodes are missing.
    public var earlierName: String? {
        guard let first = earlierAttempts.first else { return nil }
        guard let item = first.item, earlierAttempts.count > 1 else { return first.displayName }
        return "\(earlierAttempts.count) episodes of \(item.title)"
    }

    /// Two episodes came from the same disc.
    public func sharesDisc(with other: Job) -> Bool { run != nil && run === other.run }
}

// MARK: - Queue

/// Runs jobs through read → confirm → rip → process. One rip and one process run at
/// a time, so the next disc rips while the previous one encodes.
@MainActor @Observable
public final class JobQueue {
    public private(set) var jobs: [Job] = []
    /// The job the title window shows. It stays until that job is dealt with, even when
    /// another disc (in a second drive) becomes ready meanwhile; nil while the window is closed.
    public private(set) var confirming: Job?
    /// Called when a job needs the user, finishes or fails (notifications).
    @ObservationIgnored public var onChange: ((Job) -> Void)?
    /// Called once each time a drive gets stuck (`Job.stall`).
    @ObservationIgnored public var onStall: ((Job) -> Void)?
    /// Without any progress for this long, a drive counts as stuck. Rips have quiet phases of about two minutes.
    @ObservationIgnored public var stallLimit: Duration = .seconds(300)
    /// A drive that creeps along gets stuck again and again: no more than one notification in this time.
    @ObservationIgnored var stallNoticeGap: Duration = .seconds(1800)
    /// Cancelled or given up, but `makemkvcon` hasn't ended yet (a stuck drive can hold it).
    /// Not while only the library check or an eject still runs: then no drive is at fault.
    public var stoppingRip: Job? { ripToolRuns && ripping?.state.isFinished == true ? ripping : nil }
    private var ripToolRuns = false

    @ObservationIgnored private let makeServices: @MainActor () -> JobServices
    @ObservationIgnored private let freeSpace: @MainActor (URL) -> Int64?
    /// Jobs whose work is really running. A cancelled job stays here until its tool has
    /// ended and its files are gone, although its row already says "Cancelled".
    private var ripping: Job?
    private var processing: Job?
    private var delivering: [UUID: Job] = [:]
    /// Cancelled while only waiting; their files are being removed.
    private var cleaning: Set<UUID> = []
    @ObservationIgnored private var ripTask: Task<Void, Never>?
    @ObservationIgnored private var processTask: Task<Void, Never>?
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    /// Before a failed rip's second try; shorter in tests.
    @ObservationIgnored var ripRetryDelay: Duration = .seconds(5)
    /// The discs in the drives, by device.
    @ObservationIgnored private var stays: [String: DiscStay] = [:]
    /// Discs to eject once the screen is unlocked, by device (`disk4`).
    private var waitingEjects: [String: Job] = [:]
    @ObservationIgnored private var unlocks = 0
    /// Between the unlock and each try; shorter in tests.
    @ObservationIgnored var unlockDelay: Duration = .seconds(2)
    @ObservationIgnored let currentYear = Calendar.current.component(.year, from: Date())

    /// `freeSpace` is replaced in tests.
    public init(freeSpace: @escaping @MainActor (URL) -> Int64? = { FreeSpace.available(at: $0) },
                makeServices: @escaping @MainActor () -> JobServices) {
        self.freeSpace = freeSpace
        self.makeServices = makeServices
    }

    public var isBusy: Bool { hasActiveWork || jobs.contains { !$0.state.isFinished } }

    /// Quitting now would lose something: work in progress, a film "Rip Again" still knows, or
    /// a disc still to be ejected.
    public var holdsUpdates: Bool { isBusy || jobs.contains { $0.canResume } || !waitingEjects.isEmpty }

    private var hasActiveWork: Bool { ripping != nil || processing != nil || !delivering.isEmpty || !cleaning.isEmpty }

    /// Something is running, as opposed to waiting for the user, the library or disk space.
    public var isWorking: Bool {
        hasActiveWork || jobs.contains {
            switch $0.state {
            case .reading, .ripping, .waitingToProcess, .processing: return true
            default: return false
            }
        }
    }

    // MARK: Entry points

    @discardableResult
    public func add(_ disc: DetectedDisc) -> Job {
        let stay = disc.bsdName.flatMap { stays[$0] } ?? DiscStay()
        if let device = disc.bsdName { stays[device] = stay }
        let job = Job(disc: disc, services: makeServices(), stay: stay)
        jobs.append(job)
        tasks[job.id] = Task { await self.read(job) }
        return job
    }

    /// The title window opens for `job`. A disc that just became ready doesn't push out the one
    /// already shown; `replacing` does, for "Confirm…" in a job's row.
    public func startConfirming(_ job: Job, replacing: Bool = false) {
        guard job.state.needsUser, replacing || confirming == nil else { return }
        confirming = job
    }

    /// The title window was closed; whatever it showed keeps waiting in the menu.
    public func stopConfirming() { confirming = nil }

    /// A disc that offers "Rip Again" in the menu doesn't ask by itself.
    private var nextToConfirm: Job? {
        jobs.first { $0.state.needsUser && !($0.state == .needsConfirmation && $0.earlierAttempt != nil) }
    }

    /// The user confirmed the film in the title window.
    public func confirm(_ job: Job, movie: TMDBMovie, existing: ExistingChoice = .skip) {
        guard job.state == .needsConfirmation, let info = job.discInfo else { return }
        job.item = .film(movie)
        job.existing = existing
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

    /// The user confirmed the episodes: the disc's job becomes one job per episode, in its
    /// place in the list. They rip one after another and the disc comes out after the last.
    @discardableResult
    public func confirm(_ job: Job, series: TMDBSeries, picks: [EpisodePick]) -> [Job] {
        guard job.state == .needsConfirmation, !picks.isEmpty, job.services.tvDestination != nil else { return [] }
        return replace(job, with: picks.map { (.episode(series, $0.episode), $0.title, $0.existing) })
    }

    private func replace(_ job: Job, with episodes: [(LibraryItem, DiscTitle, ExistingChoice)]) -> [Job] {
        guard let index = jobs.firstIndex(where: { $0 === job }) else { return [] }
        var services = job.services
        services.destination = services.tvDestination ?? services.destination
        services.library = services.tvLibrary
        let run = DiscRun()
        let new = episodes.map { item, title, existing in
            let episode = Job(disc: job.disc, services: services, stay: job.stay)
            episode.discInfo = job.discInfo
            episode.item = item
            episode.existing = existing
            episode.title = title
            episode.run = run
            episode.state = .waitingToRip
            return episode
        }
        tasks[job.id] = nil
        jobs.replaceSubrange(index...index, with: new)
        if confirming === job { confirming = nextToConfirm }
        pump()
        return new
    }

    /// Takes up settings changed while the disc waits (a TV address, a TMDB key).
    public func reloadServices(_ job: Job) async {
        guard job.state == .needsConfirmation else { return }
        let services = makeServices()
        let complete = await services.complete?() ?? services
        guard job.state == .needsConfirmation else { return }
        job.services = complete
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

    public func searchSeries(_ job: Job, text: String) async throws {
        guard let lookup = job.services.seriesLookup, var query = SeriesLabel.parse(text, currentYear: currentYear) else { return }
        // The disc still knows its season and number when the user corrects the name.
        query.season = query.season ?? job.seriesQuery?.season
        query.disc = query.disc ?? job.seriesQuery?.disc
        job.seriesMatches = try await lookup.identify(query)
        job.seriesQuery = query
    }

    /// "Retry copy": reconnects (the sign-in window may show: the user asked) and copies
    /// the kept encode into the library. No re-encode.
    public func retryDelivery(_ job: Job) {
        guard case .waitingForLibrary = job.state, let prepared = job.prepared else { return }
        set(job, .processing)
        job.step = "Connecting to the library"
        delivering[job.id] = job
        tasks[job.id] = Task {
            defer {
                delivering[job.id] = nil
                pump()   // a disc may be waiting for the space this film used
            }
            let services = job.services
            do {
                let root = try await services.destination.root(allowUI: true)
                try Task.checkCancellation()
                let report = try await services.processor.deliver(prepared, to: root, onEvent: { event in
                    Task { @MainActor in Self.apply(event, to: job) }
                })
                job.prepared = nil
                guard job.state == .processing else { await copiedDespiteCancel(job, report); return }
                await finish(job, report: report)
            } catch {
                // Never lose the finished encode to a failed retry: wait for the next one. After a
                // cancel it stays in the working folder, like giving up on the copy.
                if job.state == .processing {
                    let reason = if case PipelineError.libraryUnavailable(_, let why) = error { why }
                        else { "Couldn't copy to the library: \(error). The encoded film is kept." }
                    job.progress = nil
                    set(job, .waitingForLibrary(reason))
                } else {
                    await cleanUp(job)
                }
            }
        }
    }

    /// The disc vanished while ripping (usually a USB drive dropping off). Unlike a
    /// cancel, it says so, and the confirmed film is kept for when the disc comes back.
    public func driveLost(_ job: Job) {
        guard job.state == .ripping else { cancel(job); return }
        let percent = job.progress.map { " at \(Int($0 * 100))%" } ?? ""
        if ripping === job { ripTask?.cancel() }
        // The episodes that were still to come from this disc go with it, without a message each.
        for other in jobs where other !== job && other.sharesDisc(with: job) && other.state == .waitingToRip {
            other.canResume = true
            set(other, .failed("Not ripped: the drive disconnected."), quietly: true)
        }
        job.canResume = true
        job.progress = nil
        set(job, .failed("The drive disconnected during the rip\(percent). Check the cable or port, then put the disc back in."))
        pump()
    }

    /// The disc is out of the drive, or the drive is gone. Whatever is already ripped goes on.
    public func discRemoved(bsdName: String) {
        // From here on nothing may eject on behalf of this disc: it would hit the next one.
        stays.removeValue(forKey: bsdName)?.isOver = true
        waitingEjects.removeValue(forKey: bsdName)?.ejectsAfterUnlock = false
        let affected = jobs.filter { $0.disc.bsdName == bsdName && !$0.state.isFinished }
        if let job = affected.first(where: { $0.state == .ripping }) { driveLost(job) }
        for job in affected {
            switch job.state {
            case .reading, .needsConfirmation, .needsTitlePick, .waitingToRip: cancel(job)
            default: break
            }
        }
    }

    /// "Rip Again" for a disc whose earlier rip was cut off: the film and title confirmed
    /// then, no new confirmation. The old row goes.
    public func ripAgain(_ job: Job) {
        guard job.state == .needsConfirmation, let earlier = job.earlierAttempt, let item = earlier.item else { return }
        if item.isEpisode {
            let missing = job.earlierAttempts
            if job.services.tvDestination == nil { job.services.tvDestination = earlier.services.destination }
            jobs.removeAll { old in missing.contains { $0 === old } }
            _ = replace(job, with: missing.compactMap { old in
                guard let item = old.item, let title = old.title else { return nil }
                return (item, title, old.existing)
            })
            return
        }
        guard let title = earlier.title,
              let same = job.discInfo?.titles.first(where: { $0.index == title.index }) else { return }
        job.item = item
        job.existing = earlier.existing
        job.title = same
        job.titleReason = earlier.titleReason
        job.earlierAttempts = []
        jobs.removeAll { $0 === earlier }
        set(job, .waitingToRip)
        pump()
    }

    public func cancel(_ job: Job) {
        guard !job.state.isFinished else { return }
        tasks[job.id]?.cancel()
        if ripping === job, job.state == .ripping { ripTask?.cancel() }
        if processing === job { processTask?.cancel() }
        set(job, .cancelled)
        // Running work cleans up when it has stopped; a job that only waited does it here.
        if ripping !== job, processing !== job, delivering[job.id] == nil {
            cleaning.insert(job.id)
            Task {
                await cleanUp(job)
                cleaning.remove(job.id)
                await ejectAfterLastEpisode(job)
                pump()
            }
        }
        pump()
    }

    /// Everything of this disc that isn't in the library yet.
    public func cancelDisc(_ job: Job) {
        // Waiting ones first, or the next would start ripping as soon as the current one stops.
        for other in jobs where other.sharesDisc(with: job) && other.state == .waitingToRip { cancel(other) }
        for other in jobs where other.sharesDisc(with: job) { cancel(other) }
    }

    /// The first row of a disc's episodes. Safe for a job that has just left the list: a view
    /// may still ask about it (an index would crash there).
    public func isFirstOfDisc(_ job: Job) -> Bool {
        jobs.first { $0.sharesDisc(with: job) } === job
    }

    public func removeFinished() {
        jobs.removeAll { $0.state.isFinished }
    }

    // MARK: Stages

    private func read(_ job: Job) async {
        if let complete = job.services.complete {
            job.step = "Getting your keys from the Keychain"
            let services = await complete()
            guard job.state == .reading else { return }
            job.services = services
        }
        job.step = "Reading disc"
        do {
            let info = try await watchingForStall(job) { try await job.services.reader.info(job.disc.source, onProgress: progressSink(job)) }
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
            job.seriesQuery = SeriesLabel.query(volumeLabel: job.disc.volumeLabel ?? info.volumeLabel, discName: info.name, currentYear: currentYear)
            job.looksLikeSeries = EpisodeFinder.looksLikeSeries(info.titles, label: job.seriesQuery)
            if job.looksLikeSeries, let lookup = job.services.seriesLookup, let query = job.seriesQuery {
                do { job.seriesMatches = try await lookup.identify(query) }
                catch { job.warnings.append("TMDB lookup failed: \(error)") }
            }
            guard job.state == .reading else { return }
            if let earlier = jobs.last(where: { earlier in
                earlier.canResume && earlier.item != nil && earlier.title != nil
                    && earlier.discInfo.map { $0.isSameDisc(as: info) } == true
            }) {
                job.earlierAttempts = earlier.run == nil ? [earlier] : jobs.filter { $0.canResume && $0.sharesDisc(with: earlier) }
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
            ripping = next
            ripTask = Task {
                await self.rip(next)
                await self.ejectAfterLastEpisode(next)
                if next.state.isFinished, self.processing !== next { await self.cleanUp(next) }
                self.ripTask = nil
                self.ripping = nil
                self.pump()
            }
        }
        if processTask == nil, let next = jobs.first(where: { $0.state == .waitingToProcess }) {
            set(next, .processing)
            processing = next
            processTask = Task {
                await self.process(next)
                if next.state.isFinished { await self.cleanUp(next) }
                self.processTask = nil
                self.processing = nil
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
        // A cancelled film counts too until its files are gone; each of these pumps when it ends.
        let stillStopping = processing != nil || !delivering.isEmpty || !cleaning.isEmpty
        if !unencoded.isEmpty || waitsForLibrary || stillStopping {
            job.waitingForSpace = "Waiting for disk space until earlier films are in the library (\(amounts))"
        } else {
            job.canResume = true
            set(job, .failed("Not enough disk space for this disc: \(amounts). Free some space, then put the disc back in."))
        }
        return false
    }

    private func rip(_ job: Job) async {
        guard let title = job.title, let item = job.item else { return }
        // Connect to the library first (mounting the share, in dry-run too) and stop a
        // duplicate before the rip rather than after the encode.
        job.step = "Checking the library"
        do {
            // The user just confirmed the film, so a sign-in window is fine here.
            let root = try await job.services.destination.root(allowUI: true)
            let settings = job.services.config.settings
            let there = try await LibraryFinder.find([item], root: root, settings: settings)[item.id] ?? []
            guard job.state == .ripping else { return }
            // Only a choice that still fits what is there now counts.
            if !there.isEmpty, job.existing == .skip || !item.choices(for: there, settings: settings).contains(job.existing) {
                set(job, .skipped("Already in the library: \(there[0].fileName)"))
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
        do {
            let file: URL
            do {
                file = try await rip(job, title: title, name: "rip-\(item.id)-\(job.id.uuidString.prefix(8))")
            } catch {
                // Once more: a single failure is often a hiccup of the drive or of MakeMKV.
                guard job.state == .ripping, !(error is CancellationError) else { throw error }
                job.notes.append("First try failed: \(error)")
                job.step = "The rip failed; trying once more"
                job.progress = nil
                try await Task.sleep(for: ripRetryDelay)
                await cleanUp(job)
                guard job.state == .ripping else { return }
                file = try await rip(job, title: title, name: "rip-\(item.id)-\(job.id.uuidString.prefix(8))-2")
            }
            guard job.state == .ripping else { return }
            job.rippedFile = file
            job.progress = nil
            job.run?.anyRipped = true
            set(job, .waitingToProcess)
            if job.run == nil { await ejectIfWanted(job) }
        } catch {
            guard job.state == .ripping else { return }
            set(job, .failed("Rip failed twice: \(error)"))
        }
    }

    /// Into a folder of its own: a half-written file from another try must not be in the way.
    private func rip(_ job: Job, title: DiscTitle, name: String) async throws -> URL {
        let folder = job.services.config.workingFolder.appending(path: name)
        job.ripFolder = folder
        ripToolRuns = true
        defer { ripToolRuns = false }
        return try await watchingForStall(job) {
            try await job.services.reader.rip(job.disc.source, title: title.index, into: folder, onProgress: progressSink(job))
        }
    }

    /// Runs `work` and meanwhile sets `job.stall` when nothing moves any more. It only tells the
    /// user: a drive sometimes gets past a bad spot after many minutes.
    private func watchingForStall<T>(_ job: Job, _ work: () async throws -> T) async rethrows -> T {
        let state = job.state
        job.movement = RipMovement()
        job.toolTrouble = nil
        let watch = Task { [stallLimit] in
            let clock = SuspendingClock()            // stands still while the Mac sleeps
            var seen = job.movement, since = clock.now, told = false
            while true {
                try await clock.sleep(for: stallLimit / 20)
                let folder = job.ripFolder
                // Off the main thread, in case the disk itself is slow.
                let bytes = await Task.detached { folder.map(Self.bytes(in:)) ?? 0 }.value
                try Task.checkCancellation()
                guard job.state == state else { return }        // cancelled or given up; the tool may still be stopping
                job.movement.bytes = bytes
                if job.movement != seen {
                    (seen, since, told) = (job.movement, clock.now, false)
                    job.stall = nil
                } else if clock.now - since >= stallLimit {
                    // Trouble from just before the last movement still belongs to this stall.
                    let trouble = job.toolTrouble.flatMap { $0.at >= since - .seconds(30) ? $0.text : nil }
                    let text = Self.stallText(job, after: clock.now - since, trouble: trouble)
                    if job.stall != text { job.stall = text }
                    if !told, job.stallNoticeAt.map({ clock.now - $0 >= stallNoticeGap }) ?? true {
                        job.stallNoticeAt = clock.now
                        told = true                 // held back: a stall that lasts is still told later
                        onStall?(job)
                    }
                }
            }
        }
        defer {
            watch.cancel()
            job.stall = nil
        }
        return try await work()
    }

    static func stallText(_ job: Job, after time: Duration, trouble: String?) -> String {
        let minutes = max(1, Int(time.components.seconds / 60))
        // Cancelling one episode goes straight on to the next, so the disc can't be taken out yet.
        // Not "Cancel All": that would drop the episodes already ripped as well.
        let choice = switch job.item?.isEpisode {
        case true?: "You can wait, or cancel this episode. To clean the disc, cancel the episodes that aren't ripped yet; the others carry on."
        case false?: "You can wait, or cancel this film and clean the disc."
        case nil: "You can wait, or cancel and clean the disc."
        }
        return "No progress for \(minutes) minute\(minutes == 1 ? "" : "s"). The disc may be dirty or damaged. \(choice)"
            + (trouble.map { "\nMakeMKV said: \($0)" } ?? "")
    }

    nonisolated static func bytes(in folder: URL) -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    private func process(_ job: Job) async {
        guard let file = job.rippedFile, let item = job.item else { return }
        let services = job.services
        // A dry-run rip writes nothing, so there is no file to probe and plan from.
        if services.performer.isDryRun && !FileManager.default.fileExists(atPath: file.path) {
            job.notes.append("Dry run: the encode plan needs the ripped file, so this job stops after the rip step.")
            set(job, .done)
            return
        }
        job.step = "Connecting to the library"
        var config = services.config
        // As set now, not when the disc went in: the user may have changed them meanwhile.
        let current = makeServices().config.settings
        config.settings.encoding = current.encoding
        config.settings.subtitles = current.subtitles
        // Not reachable right now: encode anyway. It is looked up again before the copy, and
        // the encode then waits for "Retry Copy" if need be.
        if let root = try? await services.destination.root() { config.destinationRoot = root }
        guard job.state == .processing else { return }
        job.step = "Processing"
        // Silent: nobody may be at the Mac when a long encode ends.
        let destination = services.destination
        config.reconnect = { try await destination.root() }
        var filmJob = FilmJob(rippedFile: file, item: item, discKind: job.discInfo?.kind ?? job.disc.kind)
        filmJob.existing = job.existing
        do {
            let report = try await services.processor.run(filmJob, config: config, onEvent: { event in
                Task { @MainActor in Self.apply(event, to: job) }
            })
            guard job.state == .processing else { await copiedDespiteCancel(job, report); return }
            await finish(job, report: report)
        } catch PipelineError.libraryUnavailable(let prepared, _) where job.state != .processing {
            await cleanUp(job, encode: prepared)       // cancelled just as the library went
        } catch {
            guard job.state == .processing else { return }
            failOrWait(job, error)
        }
    }

    /// The cancel came after the film was in place. The app never deletes from the library, so say so.
    private func copiedDespiteCancel(_ job: Job, _ report: PipelineReport) async {
        if !report.dryRun {
            job.warnings.append("Cancelled too late: the film is already in the library (\(report.videoPath.path)).")
        }
        await cleanUp(job)
    }

    /// Removes what a job left in the working folder: its rip and, if given, its encode.
    private func cleanUp(_ job: Job, encode: PreparedFilm? = nil) async {
        guard !job.services.config.settings.behaviour.keepTempFiles else { return }
        for folder in [job.ripFolder, encode?.jobFolder].compactMap({ $0 }) {
            do { try await job.services.performer.perform(.remove(folder)) }
            catch { job.warnings.append("Could not remove \(folder.path): \(error)") }
        }
        job.ripFolder = nil
    }

    /// After the copy: remove the rip, tell Plex, done.
    private func finish(_ job: Job, report: PipelineReport) async {
        let services = job.services
        job.report = report
        job.notes += report.notes
        job.warnings += report.warnings
        // One line per reason: a hang usually costs all kinds at once.
        for (reason, kinds) in Dictionary(grouping: report.missingSubtitles.keys, by: { report.missingSubtitles[$0]! }).sorted(by: { $0.key < $1.key }) {
            job.warnings.append("No \(kinds.map(\.rawValue).sorted().joined(separator: " or ")) subtitles: \(reason)")
        }
        await cleanUp(job)
        if let library = services.library, let item = job.item {
            job.step = "Updating Plex"
            job.progress = nil
            job.notes += await library.added(item, videoPath: report.videoPath)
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

    /// `quietly`: no notification, for what another job's message already covers.
    private func set(_ job: Job, _ state: JobState, quietly: Bool = false) {
        job.state = state
        if state.isFinished { tasks[job.id] = nil }
        job.stall = nil
        if confirming === job, !state.needsUser { confirming = nextToConfirm }
        if quietly { return }
        if state.isFinished || state.needsUser { onChange?(job) }
        if case .waitingForLibrary = state { onChange?(job) }
        if case .failed(let reason) = state, let library = job.services.library {
            let item = job.item, label = job.displayName
            Task {
                let notes = await library.jobFailed(item, label: label, reason: reason)
                job.notes += notes
            }
        }
    }

    /// Once no episode of the disc is waiting to be ripped any more, whether ripped, failed or
    /// cancelled. Not when none was ripped: then the user may want to try again.
    private func ejectAfterLastEpisode(_ job: Job) async {
        // A cancelled rip may still be stopping; it comes here itself afterwards.
        if let ripping, ripping !== job, ripping.sharesDisc(with: job) { return }
        guard let run = job.run, run.anyRipped, !run.ejected,
              !jobs.contains(where: { $0.sharesDisc(with: job) && ($0.state == .waitingToRip || $0.state == .ripping) }),
              !jobs.contains(where: { $0.sharesDisc(with: job) && $0.canResume }) else { return }
        run.ejected = true
        // On its own: after "Cancel All" this runs in the cancelled rip's task.
        await Task { await ejectIfWanted(job) }.value
    }

    /// Ejects a real disc once it is ripped, so the next one can go in while this one encodes.
    private func ejectIfWanted(_ job: Job) async {
        guard job.services.config.settings.behaviour.ejectWhenDone, case .device = job.disc.source,
              let device = job.disc.bsdName, !job.stay.isOver else { return }
        let before = unlocks
        do {
            try await job.services.performer.perform(.eject(device: device))
            if job.isDryRun { job.notes.append("Dry run: would eject the disc.") }
        } catch where job.stay.isOver {
            return      // taken out by hand meanwhile
        } catch let error as ProcessError where error.isRefusedByLockScreen {
            waitingEjects[device] = job
            job.ejectsAfterUnlock = true
            // Unlocked while macOS was still refusing: nobody will tell us again.
            if unlocks != before { Task { await ejectWaiting(device) } }
        } catch {
            job.notes.append("Could not eject the disc: \(error)")
            job.warnings.append("Could not eject the disc: \(error)")
        }
    }

    /// The user unlocked the Mac: discs that couldn't be ejected before come out now.
    public func screenUnlocked() {
        unlocks += 1
        for device in waitingEjects.keys { Task { await ejectWaiting(device) } }
    }

    /// Three tries, as the lock screen may take a moment to let go. If it still refuses (locked
    /// again), the disc waits for the next unlock.
    private func ejectWaiting(_ device: String) async {
        for _ in 1...3 {
            try? await Task.sleep(for: unlockDelay)
            // Gone from the list: taken out by hand, or ejected after another unlock.
            guard let job = waitingEjects.removeValue(forKey: device) else { return }
            job.ejectsAfterUnlock = false
            await ejectIfWanted(job)
        }
    }

    private func progressSink(_ job: Job) -> @Sendable (RipProgress) -> Void {
        { p in Task { @MainActor in
            if let message = p.message {
                if Self.isTrouble(message) { job.toolTrouble = (message, SuspendingClock().now) }
                return
            }
            if !p.step.isEmpty { job.step = p.step }
            job.progress = p.fraction
            (job.movement.step, job.movement.fraction, job.movement.current) = (p.step, p.fraction, p.current)
        } }
    }

    /// MakeMKV also reports routine things ("Title #2 was added"), which would only confuse here.
    nonisolated static func isTrouble(_ message: String) -> Bool {
        // "Copy complete. 1 titles saved, 0 failed."
        !message.contains(" 0 failed") && ["error", "fail", "corrupt", "unable"].contains { message.localizedCaseInsensitiveContains($0) }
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
