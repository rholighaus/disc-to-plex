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
            PlexSettings(model: model).tabItem { Label("Plex", systemImage: "play.rectangle") }
            AccountSettings(secrets: model.secrets, onSave: model.checkKeys).tabItem { Label("Accounts", systemImage: "key") }
            UpdateSettings(updater: model.updater).tabItem { Label("Updates", systemImage: "arrow.down.circle") }
        }
        .frame(width: 560)
        .padding(20)
    }
}

struct UpdateSettings: View {
    let updater: Updater

    var body: some View {
        Form {
            Section {
                Toggle("Check for new versions once a day", isOn: Binding(get: { updater.checksAutomatically },
                                                                          set: { updater.setChecksAutomatically($0) }))
                    .disabled(!updater.isRunning)
                LabeledContent("Version \(Updater.version)") {
                    Button("Check for Updates…") { updater.check() }.disabled(!updater.isRunning)
                }
                Text(updater.startError ?? "New versions come from the project's GitHub page. You decide when to install one; the app never restarts while a film is in progress.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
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
                    ConnectRow(model: model)
                } else {
                    PathField(title: "Folder", path: $model.settings.destination.localPath)
                }
                TextField("Movies folder", text: $model.settings.destination.moviesFolder, prompt: Text("Top of the share"))
                switch model.destination {
                case nil: Text("Checking the library…").font(.caption).foregroundStyle(.secondary)
                case .success(let url): Text("Films go to \(url.appending(path: model.settings.destination.moviesFolder).path)").font(.caption).foregroundStyle(.secondary)
                case .failure(let error): Text(error.description).font(.caption).foregroundStyle(error.isProblem ? .orange : .secondary)
                }
            }
            Section("While working") {
                Toggle("Keep the Mac awake until films are done", isOn: $model.settings.behaviour.keepAwake)
                Text("The display can still turn off. Closing a laptop's lid still puts it to sleep.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("When a disc is done") {
                Toggle("Eject the disc once it is ripped", isOn: $model.settings.behaviour.ejectWhenDone)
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
        .textFieldStyle(.roundedBorder)
    }
}

struct ConnectRow: View {
    let model: AppModel
    @State private var result: String?
    @State private var busy = false

    var body: some View {
        HStack {
            Button("Connect") {
                busy = true
                Task { result = await model.connectDestination(); busy = false }
            }
            .disabled(busy || model.settings.destination.smbURL.isEmpty)
            if busy { ProgressView().controlSize(.small) }
            if let result { Text(result).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
            Spacer()
        }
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
                LabeledContent("Quality, DVD") {
                    HStack {
                        Slider(value: Binding(get: { Double(settings.hevcQualitySD) }, set: { settings.hevcQualitySD = Int($0) }), in: 40...90, step: 1)
                        Text("\(settings.hevcQualitySD)").monospacedDigit().frame(width: 30)
                    }
                }
                LabeledContent("Quality, HD and 4K") {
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
        .textFieldStyle(.roundedBorder)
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
        .textFieldStyle(.roundedBorder)
    }
}

/// Secrets are read from and written to the Keychain directly; they are never part
/// of `Settings`.
struct AccountSettings: View {
    let secrets: SecretStore
    var onSave: () -> Void = {}
    @State private var values: [SecretKey: String] = [:]
    /// What the Keychain holds; nil until read. Only changes are saved, so a key that
    /// couldn't be read is never wiped by saving another.
    @State private var stored: [SecretKey: String]?
    @State private var saved = false
    @State private var error: String?

    private let fields: [(SecretKey, String, String, Bool)] = [
        (.tmdbCredential, "TMDB API key or read token", "Paste your key", true),
        (.openSubtitlesAPIKey, "OpenSubtitles API key", "Paste your key", true),
        (.openSubtitlesUsername, "OpenSubtitles username", "Username", false),
        (.openSubtitlesPassword, "OpenSubtitles password", "Password", true),
    ]

    var body: some View {
        Form {
            Section {
                ForEach(fields, id: \.0) { key, label, placeholder, secure in
                    if secure {
                        SecureField(label, text: binding(key), prompt: Text(placeholder))
                    } else {
                        TextField(label, text: binding(key), prompt: Text(placeholder))
                    }
                }
            } footer: {
                Text("Get a TMDB key at themoviedb.org/settings/api and an OpenSubtitles key at opensubtitles.com/consumers. Plex sign-in is under Plex.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if let error { Text(error).foregroundStyle(.red).font(.caption) }
                else if saved { Text("Saved to the Keychain").foregroundStyle(.secondary).font(.caption) }
                Spacer()
                Button("Save") { Task { await save() } }.keyboardShortcut(.defaultAction)
            }
        }
        .disabled(stored == nil)
        .formStyle(.grouped)
        .textFieldStyle(.roundedBorder)
        .task { await load() }
    }

    private func binding(_ key: SecretKey) -> Binding<String> {
        Binding(get: { values[key] ?? "" }, set: { values[key] = $0; saved = false })
    }

    private func load() async {
        guard stored == nil else { return }
        var found: [SecretKey: String] = [:]
        for (key, label, _, _) in fields {
            do { found[key] = try await secrets.read(key) }
            catch { self.error = "Could not read the \(label) from the Keychain: \(error)" }
        }
        values = found
        stored = found
    }

    private func save() async {
        do {
            for (key, _, _, _) in fields {
                let value = values[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard value != stored?[key] ?? "" else { continue }
                try await secrets.write(value.isEmpty ? nil : value, for: key)
                stored?[key] = value
            }
            error = nil
            saved = true
        } catch {
            self.error = "Keychain error: \(error)"
        }
        onSave()
    }
}

/// Plex sign-in, server and library, and the Home Assistant webhook.
struct PlexSettings: View {
    @Bindable var model: AppModel
    @State private var webhook = ""
    @State private var webhookResult: String?
    @State private var sending = false

    private var account: PlexAccount { model.plex }

    var body: some View {
        Form {
            Section("Plex account") {
                switch account.state {
                case .signedOut, .failed:
                    HStack {
                        Button("Sign in with Plex…") { account.signIn { NSWorkspace.shared.open($0) } }
                        Spacer()
                    }
                    if case .failed(let reason) = account.state { Text(reason).font(.caption).foregroundStyle(.orange) }
                    Text("Opens plex.tv in your browser. Approve Disc to Plex there and come back; no token to copy.")
                        .font(.caption).foregroundStyle(.secondary)
                case .checking:
                    ProgressView().controlSize(.small)
                case .waiting(let url):
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Waiting for you to approve in the browser…")
                        Spacer()
                        Button("Open Again") { NSWorkspace.shared.open(url) }
                        Button("Cancel") { account.cancelSignIn() }
                    }
                case .signedIn(let name):
                    HStack {
                        Text("Signed in as \(name)")
                        Spacer()
                        Button("Sign Out") {
                            account.signOut()
                            model.settings.plex.librarySectionID = nil
                            model.settings.plex.libraryTitle = ""
                        }
                    }
                }
            }
            if case .signedIn = account.state {
                Section("Server and library") {
                    if !account.servers.isEmpty {
                        Picker("Server", selection: Binding(
                            get: { account.servers.first { $0.name == model.settings.plex.serverName }?.id ?? "" },
                            set: { id in
                                guard let server = account.servers.first(where: { $0.id == id }) else { return }
                                Task {
                                    if let url = await account.choose(server) {
                                        model.settings.plex.serverName = server.name
                                        model.settings.plex.serverURL = url.absoluteString
                                    }
                                }
                            })) {
                            if model.settings.plex.serverName.isEmpty { Text("Choose…").tag("") }
                            ForEach(account.servers) { Text($0.name).tag($0.id) }
                        }
                    }
                    HStack {
                        TextField("Address", text: $model.settings.plex.serverURL, prompt: Text("http://server:32400"))
                        Button("Load Libraries") {
                            if let url = URL(string: model.settings.plex.serverURL) { Task { await account.loadSections(server: url) } }
                        }
                        .disabled(URL(string: model.settings.plex.serverURL)?.host() == nil)
                    }
                    Picker("Film library", selection: Binding(
                        get: { model.settings.plex.librarySectionID ?? "" },
                        set: { id in
                            model.settings.plex.librarySectionID = id.isEmpty ? nil : id
                            model.settings.plex.libraryTitle = account.sections.first { $0.id == id }?.title ?? ""
                        })) {
                        Text("None").tag("")
                        if let id = model.settings.plex.librarySectionID, !account.sections.contains(where: { $0.id == id }) {
                            Text(model.settings.plex.libraryTitle.isEmpty ? "Library \(id)" : model.settings.plex.libraryTitle).tag(id)
                        }
                        ForEach(account.sections) { section in
                            Text(section.title + (section.locations.isEmpty ? "" : "  (" + section.locations.joined(separator: ", ") + ")")).tag(section.id)
                        }
                    }
                    if account.busy { ProgressView().controlSize(.small) }
                    if let message = account.message { Text(message).font(.caption).foregroundStyle(.secondary) }
                    Text("After copying, Plex scans just the film's folder when one of the library's folders is called \(model.settings.destination.libraryFolderName ?? "like your Movies folder"); otherwise the whole library.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Home Assistant") {
                Toggle("Tell Home Assistant when a film is done or fails", isOn: $model.settings.behaviour.notifyHomeAssistant)
                SecureField("Webhook URL", text: $webhook, prompt: Text("http://homeassistant.local:8123/api/webhook/…"))
                    .onSubmit { Task { await saveWebhook() } }
                HStack {
                    Button("Save") { Task { await saveWebhook() } }
                    Button("Send Test") {
                        sending = true
                        Task {
                            await saveWebhook()
                            webhookResult = await model.sendHomeAssistantTest()
                            sending = false
                        }
                    }
                    .disabled(sending || webhook.isEmpty)
                    if sending { ProgressView().controlSize(.small) }
                    Spacer()
                }
                if let webhookResult { Text(webhookResult).font(.caption).foregroundStyle(.secondary) }
                Text("Sends JSON with event (film_done, film_failed), title, year, tmdb_id, path and dry_run. The URL is kept in the Keychain. Dry runs don't send it; Send Test always does.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .textFieldStyle(.roundedBorder)
        .task {
            if let saved = await model.secrets.value(.homeAssistantWebhookURL), webhook.isEmpty { webhook = saved }
            await account.refresh()
            if case .signedIn = account.state {
                await account.loadServers()
                if let url = URL(string: model.settings.plex.serverURL), url.host() != nil { await account.loadSections(server: url) }
            }
        }
    }

    private func saveWebhook() async {
        let value = webhook.trimmingCharacters(in: .whitespaces)
        if value.isEmpty {
            try? await model.secrets.write(nil, for: .homeAssistantWebhookURL)
            webhookResult = nil
            return
        }
        do {
            _ = try HomeAssistantWebhook.validate(value)
            try await model.secrets.write(value, for: .homeAssistantWebhookURL)
            webhookResult = "Saved to the Keychain."
        } catch {
            webhookResult = "\(error)"
        }
    }
}
