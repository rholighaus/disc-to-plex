import AppKit
import DiscToPlexCore
import DiscToPlexMedia
import Foundation
import Observation

/// App state: settings, secrets, the disc watcher and the job queue.
@MainActor @Observable
final class AppModel {
    var settings: AppSettings {
        didSet {
            saveSettings()
            // The Movies folder isn't part of the check.
            var old = oldValue.destination
            old.moviesFolder = settings.destination.moviesFolder
            if settings.destination != old {
                destination = nil       // the last answer was about the old address
                checkDestination()
            }
            var oldTV = oldValue.tvDestination
            oldTV.moviesFolder = settings.tvDestination.moviesFolder
            if settings.tvDestination != oldTV {
                tvDestination = nil
                checkDestination()
            }
        }
    }
    private(set) var tools = ToolStatus()
    /// The job Return confirms in the title window (see `TitleWindowPresenter.show`). Not a
    /// plain yes or no: the same window goes on to the next disc, which needs its own.
    var returnConfirms: Job.ID?
    private(set) var lastError: String?
    /// The library's state as last checked, in the background; nil until the first answer.
    private(set) var destination: Result<URL, DestinationError>?
    /// The same for TV series; stays nil while they have no address.
    private(set) var tvDestination: Result<URL, DestinationError>?
    /// nil until checked.
    private(set) var hasTMDBKey: Bool?
    @ObservationIgnored private lazy var destinationCheck = LatestCheck<Result<URL, DestinationError>> { [weak self] in self?.destination = $0 }
    @ObservationIgnored private lazy var tvDestinationCheck = LatestCheck<Result<URL, DestinationError>?> { [weak self] in self?.tvDestination = $0 }
    @ObservationIgnored private lazy var keyCheck = LatestCheck<Bool> { [weak self] in self?.hasTMDBKey = $0 }
    /// false in snapshot mode: no windows, notifications or disc watching.
    @ObservationIgnored private let live: Bool

    let queue: JobQueue
    let plex: PlexAccount
    private(set) var updater: Updater!
    @ObservationIgnored let secrets: SecretStore
    @ObservationIgnored private let store: SettingsStore
    @ObservationIgnored private var watcher: DiscWatcher?
    @ObservationIgnored private var unlockWatcher: UnlockWatcher?
    /// nil in snapshot mode, which must not post real notifications.
    @ObservationIgnored private var notifier: Notifier?
    @ObservationIgnored private let sleepBlocker = SleepBlocker()

    /// `services` and `live: false` are for the snapshot mode (no disc watching, no notifications).
    init(store: SettingsStore = SettingsStore(), secrets: SecretStore = KeychainSecretStore(),
         services: (@MainActor () -> JobServices)? = nil, live: Bool = true) {
        self.store = store
        self.secrets = secrets
        self.live = live
        let loaded = store.load()
        settings = loaded
        plex = PlexAccount(secrets: secrets)
        // The queue asks for services per job; they are built from the settings at that time.
        let factory = ServicesFactory()
        queue = JobQueue { factory.make!() }
        factory.make = services ?? { [unowned self] in self.makeServices() }
        queue.onChange = { [weak self] job in self?.jobChanged(job) }
        queue.onStall = { [weak self] job in self?.notifier?.post(title: "No progress: \(job.displayName)", body: job.stall ?? "") }

        updater = Updater(isBusy: { [weak self] in self?.queue.holdsUpdates ?? false || UpdateTest.filmInProgress }, onFound: { [weak self] version in
            self?.notifier?.post(title: "Update available", body: "Disc to Plex \(version) is ready to install from the menu.")
        })

        if live || UpdateTest.isActive {
            updater.start()
            followQueueForUpdates()
        }
        if UpdateTest.isActive {
            Task { [updater] in
                try? await Task.sleep(for: .seconds(12))
                UpdateTest.filmInProgress = false
                updater?.queueChanged()
            }
        }
        guard live else { return }
        notifier = Notifier()
        watcher = DiscWatcher()
        watcher?.onInsert = { [weak self] disc in self?.queue.add(disc) }
        watcher?.onRemove = { [weak self] bsd in self?.queue.discRemoved(bsdName: bsd) }
        watcher?.start()
        unlockWatcher = UnlockWatcher { [weak self] in self?.queue.screenUnlocked() }
        notifier?.requestPermission()
        updateSleepBlocker()
    }

    /// Follows the setting and the queue: runs again whenever either changes.
    private func updateSleepBlocker() {
        sleepBlocker.isActive = withObservationTracking {
            settings.behaviour.keepAwake && queue.isWorking
        } onChange: { [weak self] in
            Task { @MainActor in self?.updateSleepBlocker() }
        }
    }

    /// Lets a postponed update install once the last film is done.
    private func followQueueForUpdates() {
        _ = withObservationTracking { queue.holdsUpdates } onChange: { [weak self] in
            Task { @MainActor in self?.followQueueForUpdates() }
        }
        updater.queueChanged()
    }

    // MARK: Status

    /// Looks again at everything the menu warns about. Both checks can block (a server that
    /// has gone, a Keychain question), so the menu shows the last answers meanwhile.
    func refreshStatus() {
        tools = ToolStatus()
        checkDestination()
        checkKeys()
    }

    func checkDestination() {
        let destination = Destination(settings.destination)
        destinationCheck.request { await destination.checkStatus() }
        let tv = settings.tvDestination.isSetUp ? Destination(settings.tvDestination) : nil
        tvDestinationCheck.request { await tv?.checkStatus() }
    }

    func checkKeys() {
        let secrets = secrets
        keyCheck.request { await secrets.value(.tmdbCredential) != nil }
    }

    var problems: [String] {
        var p = tools.problems
        if case .failure(let e)? = destination, e.isProblem { p.append(e.description) }
        if case .failure(let e)? = tvDestination, e.isProblem { p.append("TV series: \(e.description)") }
        if hasTMDBKey == false { p.append("No TMDB key: titles can't be looked up. Add one in Settings → Accounts.") }
        return p
    }

    var needsUser: Bool { queue.jobs.contains { $0.state.needsUser } }

    // MARK: Actions

    func openDiscFile() {
        let panel = NSOpenPanel()
        panel.message = "Choose a disc folder (with VIDEO_TS or BDMV) or an ISO image."
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.init(filenameExtension: "iso")!, .folder]
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let disc = DetectedDisc.fromFile(url) else {
            lastError = "\(url.lastPathComponent) is not a DVD or Blu-ray folder."
            return
        }
        lastError = nil
        queue.add(disc)
    }

    func importSettings() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            settings = try SettingsFile.importSettings(try Data(contentsOf: url))
            lastError = nil
        } catch {
            lastError = "Import failed: \(error)"
        }
    }

    func exportSettings() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Disc to Plex settings.json"
        panel.allowedContentTypes = [.json]
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            // Saving a file the user asked for is not a media write; secrets are never in it.
            try SettingsFile.export(settings).write(to: url, options: .atomic)
        } catch {
            lastError = "Export failed: \(error)"
        }
    }

    /// Settings → "Connect": mounts the share now (macOS may ask for the password).
    func connectDestination(tv: Bool = false) async -> String {
        defer { checkDestination() }
        let address = tv ? settings.tvDestination : settings.destination
        do {
            let root = try await Destination(address).root(allowUI: true)
            return "Connected: \(tv ? "series" : "films") go to \(root.appending(path: address.moviesFolder).path)"
        } catch {
            return "\(error)"
        }
    }

    /// Settings → "Send test": the one webhook call made outside a job, and in dry-run too,
    /// because the user asked for it.
    func sendHomeAssistantTest() async -> String {
        guard let url = await secrets.value(.homeAssistantWebhookURL).flatMap({ try? HomeAssistantWebhook.validate($0) }) else { return HomeAssistantWebhook.URLError.invalid.description }
        do {
            let request = try HomeAssistantWebhook.request(url: url, event: .init(event: .test, title: "Test from Disc to Plex", dryRun: settings.behaviour.dryRun))
            let (_, response) = try await HTTPTransports.urlSession(request.urlRequest)
            return (200..<300).contains(response.statusCode)
                ? "Home Assistant answered \(response.statusCode). It answers 200 even for unknown webhook ids, so check that your automation ran."
                : "Home Assistant answered HTTP \(response.statusCode)."
        } catch {
            return "Could not reach Home Assistant: \(error.localizedDescription)"
        }
    }

    // MARK: Services

    /// The services as far as the settings go; `complete` adds what needs the Keychain.
    private func makeServices() -> JobServices {
        let s = settings, secrets = secrets
        let working = Paths.workingFolder(s.behaviour)
        // The real root comes from `destination` when the job reaches the library.
        let config = PipelineConfig(settings: s, destinationRoot: URL(filePath: "/Volumes/Disc to Plex destination unavailable"),
                                    workingFolder: working)
        let log = ActionLog()
        let performer: ActionPerformer = s.behaviour.dryRun
            ? DryRunPerformer(log: log)
            : LivePerformer(removableRoots: [working], log: log)
        var basic = JobServices(reader: DiscRipper(performer: performer), processor: FilmPipeline(performer: performer, log: log),
                                lookup: nil, performer: performer, config: config, destination: Destination(s.destination))
        if s.tvDestination.isSetUp { basic.tvDestination = Destination(s.tvDestination) }
        var services = basic
        services.complete = { [basic] in
            await BackgroundWork.withKeychain {
                func secret(_ key: SecretKey) -> String? { (try? secrets.get(key)) ?? nil }
                var full = basic
                if let tmdb = secret(.tmdbCredential).map({ TMDBClient(credential: $0) }) {
                    full.lookup = TitleIdentifier(tmdb: tmdb)
                    full.seriesLookup = SeriesIdentifier(tmdb: tmdb)
                }
                full.processor = FilmPipeline(performer: performer, log: log, downloader: OpenSubtitlesService.fromSecrets(secrets))
                let webhook = s.behaviour.notifyHomeAssistant
                    ? secret(.homeAssistantWebhookURL).flatMap { try? HomeAssistantWebhook.validate($0) } : nil
                full.library = LibraryUpdater(performer: performer, plex: PlexTarget.from(s.plex, secrets: secrets), webhook: webhook,
                                              libraryFolderName: s.destination.libraryFolderName)
                full.tvLibrary = LibraryUpdater(performer: performer, plex: PlexTarget.from(s.plex, tv: true, secrets: secrets), webhook: webhook,
                                                libraryFolderName: s.tvDestination.libraryFolderName)
                return full
            }
        }
        return services
    }

    private func saveSettings() {
        do { try store.save(settings) } catch { lastError = "Could not save settings: \(error)" }
    }

    private func jobChanged(_ job: Job) {
        switch job.state {
        case .needsConfirmation where job.earlierAttempt != nil:
            // The menu row offers "Rip Again"; no title window for a disc already confirmed.
            notifier?.post(title: "Same disc as before", body: "Rip \(job.earlierName ?? "it") again from the menu.")
        case .needsConfirmation, .needsTitlePick:
            if live { TitleWindowPresenter.shared.show(self, job: job) }
            notifier?.post(title: "Confirm the title", body: job.disc.volumeLabel ?? "Disc inserted")
        case .skipped(let reason) where job.item?.isEpisode != true:
            notifier?.post(title: "Not ripped: \(job.displayName)", body: reason)
        case .done where job.item?.isEpisode == true, .skipped:
            // One message per disc, when its last episode is through.
            let disc = queue.jobs.filter { $0 === job || $0.sharesDisc(with: job) }
            guard disc.allSatisfy(\.state.isFinished) else { return }
            let done = disc.filter { $0.state == .done }.count
            guard done > 0 else { return }
            notifier?.post(title: job.isDryRun ? "Dry run finished" : "Ready in Plex",
                           body: done == 1 ? disc.first { $0.state == .done }!.displayName : "\(done) episodes of \(job.item?.title ?? "the series")")
        case .done:
            notifier?.post(title: job.isDryRun ? "Dry run finished" : "Ready in Plex", body: job.displayName)
        case .failed(let reason):
            notifier?.post(title: "Failed: \(job.displayName)", body: reason)
        case .waitingForLibrary(let reason):
            notifier?.post(title: "Not copied yet: \(job.displayName)", body: reason)
        default:
            break
        }
    }
}

/// SwiftUI has a `Settings` scene too.
typealias AppSettings = DiscToPlexCore.Settings
/// SwiftUI has a `LibraryItem` too.
typealias LibraryItem = DiscToPlexCore.LibraryItem

/// Lets the queue call back into the model, which is created after the queue.
@MainActor
private final class ServicesFactory {
    var make: (@MainActor () -> JobServices)?
}
