import AppKit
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
            DiscToPlexApp.main()
        }
    }
}

struct DiscToPlexApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuView(model: model)
        } label: {
            MenuLabel(model: model)
        }
        .menuBarExtraStyle(.window)

        Window("Confirm Title", id: WindowID.title) {
            TitleWindow(model: model)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Settings {
            SettingsView(model: model)
        }
    }

}

/// The status-item icon. It is always alive (unlike the menu content), so it is also
/// where the title window gets opened when a disc needs confirming.
struct MenuLabel: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(systemName: icon)
            .onChange(of: model.wantsTitleWindow) { _, wants in
                guard wants else { return }
                model.wantsTitleWindow = false
                openWindow(id: WindowID.title)
                NSApp.activate()
            }
    }

    private var icon: String {
        if model.jobNeedingUser != nil { return "opticaldisc.fill" }
        return model.queue.isBusy ? "opticaldiscdrive.fill" : "opticaldiscdrive"
    }
}

enum WindowID {
    static let title = "title"
}
