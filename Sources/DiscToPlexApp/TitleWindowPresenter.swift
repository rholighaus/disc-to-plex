import AppKit
import DiscToPlexMedia
import SwiftUI

/// Shows the title window from AppKit. A SwiftUI `Window` scene can only be opened with
/// `openWindow` from a live view, and neither the menu-bar label nor the closed menu is
/// one, so a disc needing confirmation never brought the window up by itself.
@MainActor
final class TitleWindowPresenter: NSObject, NSWindowDelegate {
    static let shared = TitleWindowPresenter()
    private var window: NSWindow?

    private weak var queue: JobQueue?

    /// A disc already in the window stays, unless `replacing` (the user asked for this one).
    func show(_ model: AppModel, job: Job, replacing: Bool = false) {
        queue = model.queue
        model.queue.startConfirming(job, replacing: replacing)
        // The window comes up by itself and takes the keyboard: a Return meant for another app
        // must not start a rip. It counts once the user asked for the window or searched in it.
        if replacing || window == nil { model.returnConfirms = replacing ? job.id : nil }
        if window == nil {
            let host = NSHostingController(rootView: TitleWindow(model: model, close: { [weak self] in self?.close() }))
            host.sizingOptions = [.preferredContentSize]
            let w = NSWindow(contentViewController: host)
            w.title = "Confirm Title"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            // A disc is waiting on this window: keep it above other apps' windows. Since
            // macOS 14 an app in the background may only ask to come forward, and the
            // request is often ignored, so the window opened behind everything else.
            w.level = .floating
            w.delegate = self
            window = w
            w.center()
        }
        NSApp.activate()
        window?.orderFrontRegardless()
        window?.makeKey()
    }

    func close() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        window = nil
        queue?.stopConfirming()
    }
}
