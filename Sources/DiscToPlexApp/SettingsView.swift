import DiscToPlexCore
import DiscToPlexMedia
import SwiftUI

struct SettingsView: View {
    @Bindable var model: AppModel

    var body: some View {
        TabView {
            GeneralSettings(model: model).tabItem { Label("General", systemImage: "gearshape") }
            EncodingSettings(settings: $model.settings.encoding).tabItem { Label("Encoding", systemImage: "film") }
            SubtitleSettings(settings: $model.settings.subtitles).tabItem { Label("Subtitles", systemImage: "captions.bubble") }
            AccountSettings(secrets: model.secrets).tabItem { Label("Accounts", systemImage: "key") }
        }
        .frame(width: 560)
        .padding(20)
    }
}

struct GeneralSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            Section {
                Toggle("Dry run", isOn: $model.settings.behaviour.dryRun)
                Text("Reads discs and plans everything, but writes, moves and deletes nothing. On by default, and switched back on when settings are imported.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Library") {
                Picker("Destination", selection: $model.settings.destination.kind) {
                    Text("SMB share").tag(AppSettings.Destination.Kind.smb)
                    Text("Local folder").tag(AppSettings.Destination.Kind.local)
                }
                if model.settings.destination.kind == .smb {
                    TextField("Share", text: $model.settings.destination.smbURL, prompt: Text("smb://server/share"))
                } else {
                    PathField(title: "Folder", path: $model.settings.destination.localPath)
                }
                TextField("Movies folder", text: $model.settings.destination.moviesFolder)
                switch model.destination {
                case .success(let url): Text("Films go to \(url.appending(path: model.settings.destination.moviesFolder).path)").font(.caption).foregroundStyle(.secondary)
                case .failure(let error): Text(error.description).font(.caption).foregroundStyle(.orange)
                }
            }
            Section("Working folder") {
                PathField(title: "Folder", path: $model.settings.behaviour.workingFolder,
                          placeholder: Paths.workingFolder(AppSettings.Behaviour()).path)
                Toggle("Keep temporary files", isOn: $model.settings.behaviour.keepTempFiles)
            }
            Section("Settings file") {
                HStack {
                    Button("Import…") { model.importSettings() }
                    Button("Export…") { model.exportSettings() }
                    Spacer()
                }
                Text("Exports never contain keys, tokens or passwords; those stay in the Keychain.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct PathField: View {
    let title: String
    @Binding var path: String
    var placeholder = ""

    var body: some View {
        HStack {
            TextField(title, text: $path, prompt: Text(placeholder))
            Button("Choose…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.canCreateDirectories = true
                if panel.runModal() == .OK, let url = panel.url { path = url.path }
            }
        }
    }
}

struct EncodingSettings: View {
    @Binding var settings: AppSettings.Encoding

    var body: some View {
        Form {
            Picker("Video", selection: $settings.videoMode) {
                Text("HEVC 10-bit (VideoToolbox)").tag(PlanningPreferences.VideoMode.hevc)
                Text("Keep original (remux)").tag(PlanningPreferences.VideoMode.remux)
            }
            if settings.videoMode == .hevc {
                LabeledContent("Quality") {
                    HStack {
                        Slider(value: Binding(get: { Double(settings.hevcQuality) }, set: { settings.hevcQuality = Int($0) }), in: 40...90, step: 1)
                        Text("\(settings.hevcQuality)").monospacedDigit().frame(width: 30)
                    }
                }
                Toggle("Copy video that is already HEVC (UHD)", isOn: $settings.copyHEVCSources)
            }
            Toggle("Keep the original audio as a second track", isOn: $settings.keepOriginalAudio)
            Picker("EAC3 bitrate", selection: $settings.eac3BitrateKbps) {
                ForEach([384, 448, 640, 768], id: \.self) { Text("\($0) kbit/s").tag($0) }
            }
        }
        .formStyle(.grouped)
    }
}

struct SubtitleSettings: View {
    @Binding var settings: AppSettings.Subtitles

    var body: some View {
        Form {
            Section("Which subtitles") {
                Toggle("English for foreign-language films", isOn: $settings.englishForForeignFilms)
                Toggle("English SDH for English films", isOn: $settings.sdhForEnglishFilms)
                Toggle("Forced subtitles when the disc has them", isOn: $settings.forced)
            }
            Section("Sources") {
                Toggle("Read image subtitles with OCR", isOn: $settings.useOCR)
                Toggle("Download from OpenSubtitles when the disc has none", isOn: $settings.useOpenSubtitles)
            }
            Text("Subtitles are saved as .srt files next to the film, never inside it.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}

/// Secrets are read from and written to the Keychain directly; they are never part
/// of `Settings`.
struct AccountSettings: View {
    let secrets: SecretStore
    @State private var values: [SecretKey: String] = [:]
    @State private var saved = false
    @State private var error: String?

    private let fields: [(SecretKey, String, Bool)] = [
        (.tmdbCredential, "TMDB API key or read token", true),
        (.openSubtitlesAPIKey, "OpenSubtitles API key", true),
        (.openSubtitlesUsername, "OpenSubtitles username", false),
        (.openSubtitlesPassword, "OpenSubtitles password", true),
    ]

    var body: some View {
        Form {
            Section {
                ForEach(fields, id: \.0) { key, label, secure in
                    if secure {
                        SecureField(label, text: binding(key))
                    } else {
                        TextField(label, text: binding(key))
                    }
                }
            } footer: {
                Text("Get a TMDB key at themoviedb.org/settings/api and an OpenSubtitles key at opensubtitles.com/consumers. Plex sign-in and Home Assistant come in a later version.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if let error { Text(error).foregroundStyle(.red).font(.caption) }
                else if saved { Text("Saved to the Keychain").foregroundStyle(.secondary).font(.caption) }
                Spacer()
                Button("Save") { save() }.keyboardShortcut(.defaultAction)
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: load)
    }

    private func binding(_ key: SecretKey) -> Binding<String> {
        Binding(get: { values[key] ?? "" }, set: { values[key] = $0; saved = false })
    }

    private func load() {
        for (key, _, _) in fields { values[key] = (try? secrets.get(key)).flatMap { $0 } ?? "" }
    }

    private func save() {
        do {
            for (key, _, _) in fields {
                let value = values[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                try secrets.set(value.isEmpty ? nil : value, for: key)
            }
            error = nil
            saved = true
        } catch {
            self.error = "Keychain error: \(error)"
        }
    }
}
