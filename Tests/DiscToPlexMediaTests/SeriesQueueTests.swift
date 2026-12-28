@testable import DiscToPlexCore
import Foundation
import Testing
@testable import DiscToPlexMedia

struct FakeSeriesLookup: SeriesLookup {
    static let series = TMDBSeries(id: 55, name: "Show", firstAirDate: "1983-12-15", seasons: [.init(seasonNumber: 1)])
    static let season = (1...6).map { TMDBEpisode(id: $0, name: "E\($0)", seasonNumber: 1, episodeNumber: $0) }
    func identify(_ query: SeriesQuery) async throws -> [SeriesMatch] { [SeriesMatch(series: Self.series, score: 1, similarity: 1)] }
    func episodes(seriesID: Int, season: Int) async throws -> [TMDBEpisode] { Self.season }
}

/// Finishes at once, into the episode's own path.
struct InstantProcessor: FilmProcessing {
    func run(_ job: FilmJob, config: PipelineConfig, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> PipelineReport {
        PipelineReport(dryRun: false, plan: MediaPlan(video: VideoPlan(sourceIndex: 0, action: .copy, deinterlace: .none, dynamicRange: .sdr, stripDolbyVision: false, displayAspectRatio: nil), audio: [], subtitles: [], notes: []),
                       scanType: nil, videoPath: config.destinationRoot.appending(path: job.item.videoPath(config.settings)), subtitlePaths: [:],
                       missingSubtitles: [:], actions: [], notes: [])
    }
    func deliver(_ prepared: PreparedFilm, to root: URL, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> PipelineReport { throw CancellationError() }
}

/// Rips when told to; fails the titles in `broken`. Records order and overlap.
final class SteppedReader: DiscReading, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [Int] = []
    var broken: Set<Int> = []
    /// Fails only the first time.
    var shaky: Set<Int> = []
    var slow: Set<Int> = []
    let gate = HTTPGate()
    var ripped: [Int] { lock.withLock { log } }
    let titles = [2500, 2500, 2501].enumerated().map { DiscTitle(index: $0.offset, durationSeconds: $0.element) }
    func info(_ source: MakeMKVArguments.Source, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> DiscInfo {
        DiscInfo(kind: .dvd, name: nil, volumeLabel: "SHOW_S1_D1", titles: titles)
    }
    func rip(_ source: MakeMKVArguments.Source, title: Int, into folder: URL, onProgress: (@Sendable (RipProgress) -> Void)?) async throws -> URL {
        lock.withLock { log.append(title) }
        await gate.wait()
        if slow.contains(title) { try await Task.sleep(for: .seconds(4)) }
        try Task.checkCancellation()
        if shaky.contains(title), ripped.filter({ $0 == title }).count == 1 { throw RipError.noTitles(lastMessage: "hiccup") }
        if broken.contains(title) { throw RipError.noTitles(lastMessage: "scratched") }
        return try await FakeReader(ripDelay: .milliseconds(1)).rip(source, title: title, into: folder, onProgress: nil)
    }
}

/// Records ejects and never passes them on; everything else is real, inside the test folder.
final class EjectRecorder: ActionPerformer, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    private var refusals: [ProcessError] = []
    /// The next ejects fail with these, one each.
    func refuse(_ errors: ProcessError...) { lock.withLock { refusals = errors } }
    /// Runs during an eject, before it answers.
    var duringEject: (@Sendable () async -> Void)?
    let others: LivePerformer
    init(_ others: LivePerformer) { self.others = others }
    var isDryRun: Bool { false }
    var ejects: [String] { lock.withLock { log } }
    func perform(_ action: Action, progress: (@Sendable (String) -> Void)?) async throws {
        if case .eject(let device) = action {
            try Task.checkCancellation()
            lock.withLock { log.append(device) }
            await duringEject?()
            if let error = lock.withLock({ refusals.isEmpty ? nil : refusals.removeFirst() }) { throw error }
            return
        }
        try await others.perform(action, progress: progress)
    }
}

@Suite("Several episodes from one disc", .serialized) @MainActor
struct SeriesQueueTests {
    let disc = DetectedDisc(bsdName: "disktest9", volumeLabel: "SHOW_S1_D1", kind: .dvd, source: .device("/dev/rdisktest9"))
    let reader = SteppedReader(), library = RecordingLibrary()
    let root: URL, performer: EjectRecorder, queue: JobQueue

    init() throws {
        let root = try makeTempDir("series")
        self.root = root
        var settings = testSettings()
        settings.behaviour.ejectWhenDone = true         // `EjectRecorder` never passes it on
        let config = PipelineConfig(settings: settings, destinationRoot: root.appending(path: "films"), workingFolder: root.appending(path: "work"))
        let performer = EjectRecorder(LivePerformer(removableRoots: [config.workingFolder]))
        self.performer = performer
        let reader = reader, library = library
        queue = JobQueue {
            var s = JobServices(reader: reader, processor: InstantProcessor(), lookup: nil, performer: performer, config: config)
            s.seriesLookup = FakeSeriesLookup()
            s.tvDestination = FixedDestination(root.appending(path: "tv"))
            s.tvLibrary = library
            return s
        }
        queue.ripRetryDelay = .milliseconds(1)
        queue.unlockDelay = .milliseconds(1)
    }

    func confirmed() async throws -> [Job] {
        let job = queue.add(disc)
        try await waitUntil { job.state == .needsConfirmation }
        #expect(job.looksLikeSeries && job.seriesMatches.first?.series.id == 55)
        queue.startConfirming(job)
        let jobs = queue.confirm(job, series: FakeSeriesLookup.series, picks: EpisodePlan(titles: reader.titles).picks(in: FakeSeriesLookup.season))
        #expect(jobs.count == 3 && queue.jobs.count == 3 && queue.confirming == nil)
        return jobs
    }

    @Test func oneAfterAnotherThenEject() async throws {
        let jobs = try await confirmed()
        try await waitUntil { reader.ripped == [0] }
        #expect(jobs.map(\.state) == [.ripping, .waitingToRip, .waitingToRip] && performer.ejects.isEmpty)
        reader.gate.open()
        try await waitUntil { jobs.allSatisfy { $0.state == .done } && !queue.isBusy }
        #expect(reader.ripped == [0, 1, 2] && performer.ejects == ["disktest9"])
        #expect(library.added == [55, 55, 55])
        #expect(jobs[1].report?.videoPath.path.hasSuffix("/tv/TV Shows/Show (1983) {tmdb-55}/Season 01/Show (1983) - s01e02 - E2.mkv") == true)
    }

    @Test func oneBadEpisodeDoesNotStopTheRest() async throws {
        reader.broken = [1]
        let jobs = try await confirmed()
        reader.gate.open()
        try await waitUntil { jobs.allSatisfy(\.state.isFinished) && !queue.isBusy }
        guard case .failed = jobs[1].state else { Issue.record("expected a failure, got \(jobs[1].state)"); return }
        #expect(jobs[0].state == .done && jobs[2].state == .done && performer.ejects.count == 1)
        #expect(reader.ripped == [0, 1, 1, 2])
    }

    @Test func aSecondTryCanSaveARip() async throws {
        reader.shaky = [0]
        let jobs = try await confirmed()
        reader.gate.open()
        try await waitUntil { jobs.allSatisfy(\.state.isFinished) && !queue.isBusy }
        #expect(jobs.allSatisfy { $0.state == .done } && reader.ripped == [0, 0, 1, 2])
        #expect(jobs[0].notes.contains { $0.hasPrefix("First try failed") } && jobs[0].warnings.isEmpty)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: "work").path)) ?? []
        #expect(left.isEmpty)
    }

    /// Cancelled after the first episode was ripped: the disc still comes out.
    @Test func cancelAllLaterStillEjects() async throws {
        reader.slow = [1]
        reader.gate.open()
        let jobs = try await confirmed()
        try await waitUntil { reader.ripped.count == 2 && jobs[1].state == .ripping }
        queue.cancelDisc(jobs[1])
        try await waitUntil { !queue.isBusy }
        #expect(performer.ejects == ["disktest9"] && jobs.allSatisfy(\.warnings.isEmpty))
    }

    /// What `diskutil` said when the screen was locked, word for word.
    static let locked = ProcessError.nonZeroExit(tool: "diskutil", code: 1, stderrTail: """
        Unmount of disk4 failed: at least one volume could not be unmounted
        Unmount was dissented by PID 635 (/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow)
        Dissenter parent PPID 1 (/sbin/launchd)
        """)

    func rippedWhileLocked() async throws -> Job {
        reader.gate.open()
        let jobs = try await confirmed()
        try await waitUntil { jobs.allSatisfy { $0.state == .done } && !queue.isBusy }
        return try #require(jobs.last)
    }

    @Test func aLockedScreenDelaysTheEject() async throws {
        performer.refuse(Self.locked, Self.locked)      // the second one just after the unlock
        let job = try await rippedWhileLocked()
        #expect(job.ejectsAfterUnlock && job.warnings.isEmpty && performer.ejects.count == 1 && queue.holdsUpdates)
        queue.screenUnlocked()
        try await waitUntil { performer.ejects.count == 3 }
        try await waitUntil { !queue.holdsUpdates }
        #expect(!job.ejectsAfterUnlock && job.warnings.isEmpty)
        queue.screenUnlocked()                          // nothing left to do
        try await Task.sleep(for: .milliseconds(50))
        #expect(performer.ejects.count == 3)
    }

    @Test func aDiscTakenOutByHandIsForgotten() async throws {
        performer.refuse(Self.locked)
        let job = try await rippedWhileLocked()
        queue.discRemoved(bsdName: "disktest9")
        #expect(!job.ejectsAfterUnlock && !queue.holdsUpdates)
        queue.screenUnlocked()                          // the next disc has the same device name
        try await Task.sleep(for: .milliseconds(50))
        #expect(performer.ejects.count == 1)
    }

    /// Removed just before the refusal arrives: the next disc must not pay for it.
    @Test func aDiscTakenOutDuringTheRefusalIsForgotten() async throws {
        performer.refuse(Self.locked)
        let queue = queue
        performer.duringEject = { await queue.discRemoved(bsdName: "disktest9") }
        let job = try await rippedWhileLocked()
        #expect(!job.ejectsAfterUnlock && !queue.holdsUpdates && job.warnings.isEmpty)
        queue.screenUnlocked()
        try await Task.sleep(for: .milliseconds(50))
        #expect(performer.ejects.count == 1)
    }

    /// The drive drops out, the disc goes back in, and only then does the old rip end.
    @Test func aLateEndingRipDoesNotEjectTheNextDisc() async throws {
        reader.gate.open()
        reader.slow = [1]
        let jobs = try await confirmed()
        try await waitUntil { jobs[0].state == .done && reader.ripped.count == 2 }
        queue.discRemoved(bsdName: "disktest9")
        let back = queue.add(disc)
        queue.removeFinished()
        try await waitUntil { back.state == .needsConfirmation && !queue.jobs.contains { $0 === jobs[1] } }
        try await Task.sleep(for: .milliseconds(100))
        #expect(performer.ejects.isEmpty)
    }

    @Test func anotherReasonAfterTheUnlockIsShown() async throws {
        let busy = ProcessError.nonZeroExit(tool: "diskutil", code: 1, stderrTail: "Unmount was dissented by PID 612 (/Applications/Player.app/Contents/MacOS/Player)")
        performer.refuse(Self.locked, busy)
        let job = try await rippedWhileLocked()
        queue.screenUnlocked()
        try await waitUntil { !job.warnings.isEmpty }
        #expect(!job.ejectsAfterUnlock && job.warnings[0].contains("Player") && performer.ejects.count == 2)
    }

    /// Unlocked between the refusal and its arrival: that unlock counts.
    @Test func anUnlockDuringTheRefusalCounts() async throws {
        performer.refuse(Self.locked)
        let queue = queue
        performer.duringEject = { await queue.screenUnlocked() }
        let job = try await rippedWhileLocked()
        try await waitUntil { performer.ejects.count == 2 && !job.ejectsAfterUnlock }
        #expect(job.warnings.isEmpty)
    }

    @Test func unlockNotificationsArrive() async throws {
        let name = "disc-to-plex.test.\(UUID().uuidString)"
        var count = 0
        let watcher = UnlockWatcher(name: name) { count += 1 }
        DistributedNotificationCenter.default().postNotificationName(.init(name), object: "501", userInfo: nil, deliverImmediately: true)
        try await waitUntil { count == 1 }
        withExtendedLifetime(watcher) {}
    }

    @Test func episodesAlreadyThereAreSkipped() async throws {
        let there = root.appending(path: "tv/TV Shows/Show (1983) {tmdb-55}/Season 01/Show (1983) - s01e01 - E1.mkv")
        try FileManager.default.createDirectory(at: there.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: there)
        reader.gate.open()
        let jobs = try await confirmed()
        try await waitUntil { jobs.allSatisfy(\.state.isFinished) && !queue.isBusy }
        #expect(jobs[0].state == .skipped("Already in the library: Show (1983) - s01e01 - E1.mkv") && reader.ripped == [1, 2])
        #expect(library.failed.isEmpty && performer.ejects.count == 1)
    }

    /// Seen in the window: the first one is left out, the second replaced.
    @Test func theChoiceReachesTheRip() async throws {
        let season = root.appending(path: "tv/TV Shows/Show (1983) {tmdb-55}/Season 01")
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        for n in 1...2 { try Data([1]).write(to: season.appending(path: "Show S01E0\(n).mp4")) }
        reader.gate.open()
        let job = queue.add(disc)
        try await waitUntil { job.state == .needsConfirmation }
        let items = FakeSeriesLookup.season.map { LibraryItem.episode(FakeSeriesLookup.series, $0) }
        let there = try #require(await job.services.libraryCopies(of: items))
        #expect(there.count == 2)
        var plan = EpisodePlan(titles: reader.titles)
        plan.setInLibrary([1: there[items[0].id]!, 2: there[items[1].id]!])
        let old = "TV Shows/Show (1983) {tmdb-55}/Season 01/Show S01E02.mp4"
        plan.choose(.replace(old), for: 2)
        let picks = plan.picks(in: FakeSeriesLookup.season)
        #expect(picks.map(\.episode.episodeNumber) == [2, 3] && picks.map(\.existing) == [.replace(old), .skip])
        let jobs = queue.confirm(job, series: FakeSeriesLookup.series, picks: picks)
        try await waitUntil { jobs.allSatisfy(\.state.isFinished) && !queue.isBusy }
        #expect(jobs.allSatisfy { $0.state == .done } && reader.ripped == [1, 2])
    }

    /// The file named in the window has gone and another one came: skipped, not replaced.
    @Test func aChoiceThatNoLongerFitsIsNotUsed() async throws {
        let season = root.appending(path: "tv/TV Shows/Show (1983)/Season 01")
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        try Data([1]).write(to: season.appending(path: "s01e01 new.mkv"))
        reader.gate.open()
        let job = queue.add(disc)
        try await waitUntil { job.state == .needsConfirmation }
        let jobs = queue.confirm(job, series: FakeSeriesLookup.series, picks: [
            EpisodePick(title: reader.titles[0], episode: FakeSeriesLookup.season[0], existing: .replace("TV Shows/Show (1983)/Season 01/s01e01 old.mkv"))])
        try await waitUntil { jobs.allSatisfy(\.state.isFinished) && !queue.isBusy }
        #expect(jobs[0].state == .skipped("Already in the library: s01e01 new.mkv") && reader.ripped.isEmpty)
    }

    /// The drive drops off in the second rip; the same disc comes back.
    @Test func ripAgainTakesOnlyWhatIsMissing() async throws {
        let jobs = try await confirmed()
        try await waitUntil { reader.ripped == [0] }
        var told: [Job] = []
        queue.onChange = { told.append($0) }
        queue.discRemoved(bsdName: "disktest9")
        #expect(jobs.allSatisfy(\.canResume) && told.count == 1 && queue.holdsUpdates)
        reader.gate.open()
        try await waitUntil { !queue.isBusy }
        #expect(performer.ejects.isEmpty)
        queue.onChange = nil

        let back = queue.add(disc)
        try await waitUntil { back.state == .needsConfirmation }
        #expect(back.earlierName == "3 episodes of Show")
        queue.ripAgain(back)
        #expect(queue.jobs.count == 3 && queue.jobs.allSatisfy { $0.item?.isEpisode == true })
        try await waitUntil { queue.jobs.allSatisfy { $0.state == .done } && !queue.isBusy }
        #expect(performer.ejects.count == 1)
    }

    @Test func cancelAllStopsEverythingAndLeavesTheDisc() async throws {
        let jobs = try await confirmed()
        try await waitUntil { reader.ripped == [0] }
        queue.cancelDisc(jobs[1])
        reader.gate.open()
        try await waitUntil { !queue.isBusy }
        #expect(jobs.allSatisfy { $0.state == .cancelled } && reader.ripped == [0] && performer.ejects.isEmpty)
    }

    @Test func theHeaderFollowsTheRowsThatAreLeft() async throws {
        let jobs = try await confirmed()
        #expect(jobs.map(queue.isFirstOfDisc) == [true, false, false])
        reader.gate.open()
        try await waitUntil { jobs.allSatisfy(\.state.isFinished) && !queue.isBusy }
        queue.removeFinished()
        #expect(queue.jobs.isEmpty && jobs.map(queue.isFirstOfDisc) == [false, false, false])
    }

    @Test func withoutATVAddressNothingStarts() async throws {
        let q = JobQueue { [queue] in _ = queue; return JobServices(reader: SteppedReader(), processor: InstantProcessor(), lookup: nil, performer: DryRunPerformer(),
            config: PipelineConfig(settings: testSettings(), destinationRoot: root, workingFolder: root)) }
        let job = q.add(disc)
        try await waitUntil { job.state == .needsConfirmation }
        #expect(q.confirm(job, series: FakeSeriesLookup.series, picks: [EpisodePick(title: reader.titles[0], episode: FakeSeriesLookup.season[0])]).isEmpty)
        #expect(job.state == .needsConfirmation)
    }
}
