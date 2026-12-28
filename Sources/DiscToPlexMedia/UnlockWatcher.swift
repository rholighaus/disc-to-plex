import Foundation

/// Tells when the user unlocks the Mac: while the screen is locked, macOS refuses every eject.
///
/// Apple doesn't document this notification. If it ever stopped coming, a refused eject would
/// go on waiting and the user would take the disc out by hand.
@MainActor
public final class UnlockWatcher: NSObject {
    private let onUnlock: () -> Void

    /// `name` is replaced in tests.
    public init(name: String = "com.apple.screenIsUnlocked", onUnlock: @escaping () -> Void) {
        self.onUnlock = onUnlock
        super.init()
        // `deliverImmediately`: AppKit holds these back while an app isn't in front, and a
        // menu-bar app hardly ever is.
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(unlocked), name: .init(name), object: nil,
                                                            suspensionBehavior: .deliverImmediately)
    }

    @objc private func unlocked() { onUnlock() }
}
