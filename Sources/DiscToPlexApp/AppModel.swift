import AppKit
import DiscToPlexCore
import DiscToPlexMedia
import Foundation
import Observation

/// App state: settings, secrets, the disc watcher and the job queue.
@MainActor @Observable
final class AppModel {
    var settings: AppSettings {
        didSet { saveSettings() }
    }
    private(set) var tools = ToolStatus()
    private(set) var lastError: String?
    /// Raised when a job needs the title window; the menu view opens it.
    var wantsTitleWindow = false

    let queue: JobQueue
    @ObservationIgnored let secrets: SecretStore
    @ObservationIgnored private let store: SettingsStore
    @ObservationIgnored private var watcher: DiscWatcher?
    /// nil in snapshot mode, which must not post real notifications.
    @ObservationIgnored private var notifier: Notifier?

    /// `services` and `live: false` are for the snapshot mode (no disc watching, no notifications).
    init(store: SettingsStore = SettingsStore(), secrets: SecretStore = KeychainSecretStore(),
         services: (@MainActor () -> JobServices)? = nil, live: Bool = true) {
        self.store = store
        self.secrets = secrets
        let loaded = store.load()
        settings = loaded
        // The queue asks for services per job; they are built from the settings at that time.
        let factory = ServicesFactory()
        queue = JobQueue { factory.make!() }
        factory.make = services ?? { [unowned self] in self.makeServices() }
        queue.onChange = { [weak self] job in self?.jobChanged(job) }

        guard live else { return }
        notifier = Notifier()
        watcher = DiscWatcher()
        watcher?.onInsert = { [weak self] disc in self?.queue.add(disc) }
        watcher?.onRemove = { [weak self] bsd in
            guard let self, let job = self.queue.job(forBSDName: bsd), !job.state.isFinished else { return }
            switch job.state {
            case .reading, .needsConfirmation, .needsTitlePick, .waitingToRip, .ripping: self.queue.cancel(job)
            default: break   // already ripped: processing goes on
            }
        }
        watcher?.start()
        notifier?.requestPermission()
    }

    // MARK: Status

    var destination: Result<URL, DestinationError> { Paths.destinationRoot(settings.destination) }

    var problems: [String] {
        var p = tools.problems
        if case .failure(let e) = destination { p.append(e.description) }
        if (try? secrets.get(.tmdbCredential)) == nil { p.append("No TMDB key: titles can't be looked up. Add one in Settings → Accounts.") }
        return p
    }

    var jobNeedingUser: Job? { queue.jobs.first { $0.state.needsUser } }

    func refreshTools() { tools = ToolStatus() }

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

    // MARK: Services

    private func makeServices() -> JobServices {
        let s = settings
        let working = Paths.workingFolder(s.behaviour)
        let root = (try? destination.get()) ?? URL(filePath: "/Volumes/Disc to Plex destination unavailable")
        let config = PipelineConfig(settings: s, destinationRoot: root, workingFolder: working)
        let log = ActionLog()
        let performer: ActionPerformer = s.behaviour.dryRun
            ? DryRunPerformer(log: log)
            : LivePerformer(removableRoots: [working], log: log)
        let lookup = (try? secrets.get(.tmdbCredential)).flatMap { $0 }.map {
            TitleIdentifier(tmdb: TMDBClient(credential: $0))
        }
        let pipeline = FilmPipeline(performer: performer, log: log, downloader: OpenSubtitlesService.fromSecrets(secrets))
        return JobServices(reader: DiscRipper(performer: performer), processor: pipeline,
                           lookup: lookup, performer: performer, config: config)
    }

    private func saveSettings() {
        do { try store.save(settings) } catch { lastError = "Could not save settings: \(error)" }
    }

    private func jobChanged(_ job: Job) {
        switch job.state {
        case .needsConfirmation, .needsTitlePick:
            wantsTitleWindow = true
            notifier?.post(title: "Confirm the title", body: job.disc.volumeLabel ?? "Disc inserted")
        case .done:
            notifier?.post(title: job.isDryRun ? "Dry run finished" : "Ready in Plex", body: job.displayName)
        case .failed(let reason):
            notifier?.post(title: "Failed: \(job.displayName)", body: reason)
        default:
            break
        }
    }
}

/// SwiftUI has a `Settings` scene too.
typealias AppSettings = DiscToPlexCore.Settings

/// Lets the queue call back into the model, which is created after the queue.
@MainActor
private final class ServicesFactory {
    var make: (@MainActor () -> JobServices)?
}
