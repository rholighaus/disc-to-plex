import AppKit
import Observation
import Sparkle

/// In-app updates from the GitHub releases, through Sparkle. Feed address, public key and
/// the signature checks are in the Info.plist (scripts/make-app.sh). Nothing installs
/// without a click, and the app never restarts while films are in the queue.
@MainActor @Observable
final class Updater: NSObject {
    /// A version found by the daily check, shown in the menu until the user looks at it.
    private(set) var availableVersion: String?
    /// "Install" was clicked while a film was in the queue; it happens once the queue is empty.
    private(set) var waitsForQueue = false
    private(set) var checksAutomatically = false
    private(set) var startError: String?

    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private let isBusy: @MainActor () -> Bool
    @ObservationIgnored private let onFound: @MainActor (String) -> Void
    @ObservationIgnored private var installWhenIdle: (() -> Void)?

    /// Only an app bundle made by make-app.sh has a feed; `swift run` and snapshots don't update.
    static var isConfigured: Bool { Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil }
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development" }

    init(isBusy: @escaping @MainActor () -> Bool, onFound: @escaping @MainActor (String) -> Void) {
        self.isBusy = isBusy
        self.onFound = onFound
        super.init()
    }

    var isRunning: Bool { controller != nil }

    func start() {
        guard Self.isConfigured, controller == nil else { return }
        let c = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        do {
            try c.updater.start()
            controller = c
            checksAutomatically = c.updater.automaticallyChecksForUpdates
        } catch {
            startError = error.localizedDescription
        }
    }

    func setChecksAutomatically(_ on: Bool) {
        controller?.updater.automaticallyChecksForUpdates = on
        checksAutomatically = on
    }

    /// Shows Sparkle's window: the update with its notes, or "you're up to date".
    func check() {
        NSApp.activate()
        controller?.checkForUpdates(nil)
    }

    /// Called whenever the queue changes.
    func queueChanged() {
        guard !isBusy(), let install = installWhenIdle else { return }
        installWhenIdle = nil
        waitsForQueue = false
        install()
    }
}

extension Updater: SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard isBusy() else { return false }
        installWhenIdle = installHandler
        waitsForQueue = true
        return true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        installWhenIdle = nil
        waitsForQueue = false
        // Lets the test tell a refused update from one that just hasn't installed yet.
        if UpdateTest.isActive {
            let e = error as NSError
            UserDefaults.standard.set("\(e.domain) \(e.code): \(e.localizedDescription)", forKey: "UpdateTestError")
        }
    }

    /// scripts/test-update.sh only: installs without a click, so a whole update can run unattended.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock install: @escaping () -> Void) -> Bool {
        guard UpdateTest.isActive else { return false }
        install()
        return true
    }
}

/// A menu-bar app's update window would open behind other windows, so a scheduled check
/// tells the user in the menu and with a notification instead.
extension Updater: @preconcurrency SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        immediateFocus
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        guard !handleShowingUpdate, availableVersion != update.displayVersionString else { return }
        availableVersion = update.displayVersionString
        onFound(update.displayVersionString)
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) { availableVersion = nil }
    func standardUserDriverWillFinishUpdateSession() { availableVersion = nil }
}

/// The throwaway app of scripts/test-update.sh has this key in its Info.plist: no disc
/// watching, no Keychain, no real settings, and updates install without a click. For its
/// first seconds it acts as if a film were in progress, which must hold the install back.
@MainActor
enum UpdateTest {
    static var filmInProgress = isActive
    static var isActive: Bool { Bundle.main.object(forInfoDictionaryKey: "DiscToPlexUpdateTest") as? Bool == true }
}
