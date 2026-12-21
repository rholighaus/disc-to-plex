import Foundation

/// Keeps the Mac from going to sleep by itself while `isActive`. The display may still
/// turn off, and closing a laptop's lid still puts it to sleep.
@MainActor
public final class SleepBlocker {
    private let reason: String
    private var activity: NSObjectProtocol?

    public init(reason: String = "Disc to Plex is working on a film") { self.reason = reason }

    public var isActive: Bool {
        get { activity != nil }
        set {
            guard newValue != isActive else { return }
            if newValue {
                activity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: reason)
            } else if let activity {
                ProcessInfo.processInfo.endActivity(activity)
                self.activity = nil
            }
        }
    }
}
