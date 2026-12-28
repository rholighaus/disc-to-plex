import AppKit
import DiscToPlexMedia
import SwiftUI

@main
enum Launcher {
    @MainActor static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot"), args.indices.contains(i + 1) {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            Task { @MainActor in
                do {
                    try await Snapshot.run(to: URL(filePath: args[i + 1]))
                    exit(0)
                } catch {
                    FileHandle.standardError.write(Data("snapshot failed: \(error)\n".utf8))
                    exit(1)
                }
            }
            app.run()
        } else {
            // Also covers log out and the restart after an update.
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
                RunningTools.shared.stopAll()
            }
            DiscToPlexApp.main()
        }
    }
}

struct DiscToPlexApp: App {
    @State private var model = UpdateTest.isActive ? Snapshot.emptyModel() : AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuView(model: model)
        } label: {
            MenuLabel(model: model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(model: model)
        }
    }

}

/// The status-item icon.
struct MenuLabel: View {
    let model: AppModel

    var body: some View {
        Image(systemName: icon)
    }

    private var icon: String {
        if model.needsUser { return "opticaldisc.fill" }
        return model.queue.isBusy ? "opticaldiscdrive.fill" : "opticaldiscdrive"
    }
}

