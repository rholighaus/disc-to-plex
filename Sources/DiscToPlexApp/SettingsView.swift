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
            DestinationSection(model: model, tv: false)
            DestinationSection(model: model, tv: true)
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

/// Where films, or TV series, go.
struct DestinationSection: View {
    @Bindable var model: AppModel
    let tv: Bool

    private var address: Binding<AppSettings.Destination> { tv ? $model.settings.tvDestination : $model.settings.destination }
    private var status: Result<URL, DestinationError>? { tv ? model.tvDestination : model.destination }

    var body: some View {
        Section(tv ? "TV series" : "Films") {
            Picker("Destination", selection: address.kind) {
                Text("SMB share").tag(AppSettings.Destination.Kind.smb)
                Text("Local folder").tag(AppSettings.Destination.Kind.local)
            }
            if address.wrappedValue.kind == .smb {
                TextField("Share", text: address.smbURL, prompt: Text("smb://server/share"))
                ConnectRow(model: model, tv: tv)
            } else {
                PathField(title: "Folder", path: address.localPath)
            }
            TextField(tv ? "Series folder" : "Movies folder", text: address.moviesFolder, prompt: Text("Top of the share"))
            if tv, !address.wrappedValue.isSetUp {
                Text("Only needed for TV discs. Use the folder your Plex TV library uses.").font(.caption).foregroundStyle(.secondary)
            } else {
                switch status {
                case nil: Text("Checking the library…").font(.caption).foregroundStyle(.secondary)
                case .success(let url): Text("\(tv ? "Series" : "Films") go to \(url.appending(path: address.wrappedValue.moviesFolder).path)").font(.caption).foregroundStyle(.secondary)
                case .failure(let error): Text(error.description).font(.caption).foregroundStyle(error.isProblem ? .orange : .secondary)
                }
            }
        }
    }
}

struct ConnectRow: View {
    let model: AppModel
    var tv = false
    @State private var result: String?
    @State private var busy = false

    var body: some View {
        HStack {
            Button("Connect") {
                busy = true
                Task { result = await model.connectDestination(tv: tv); busy = false }
            }
            .disabled(busy || (tv ? model.settings.tvDestination : model.settings.destination).smbURL.isEmpty)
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
    var onSave: () -> Void
    @State private var drafts: SecretDrafts
    @State private var saved = false
    @State private var error: String?

    private let fields: [(SecretKey, String, String, Bool)] = [
        (.tmdbCredential, "TMDB API key or read token", "Paste your key", true),
        (.openSubtitlesAPIKey, "OpenSubtitles API key", "Paste your key", true),
        (.openSubtitlesUsername, "OpenSubtitles username", "Username", false),
        (.openSubtitlesPassword, "OpenSubtitles password", "Password", true),
    ]

    init(secrets: SecretStore, onSave: @escaping () -> Void = {}) {
        self.onSave = onSave
        _drafts = State(initialValue: SecretDrafts(fields.map(\.0), secrets: secrets))
    }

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
        .disabled(!drafts.isLoaded)
        .formStyle(.grouped)
        .textFieldStyle(.roundedBorder)
        .task { await load() }
    }

    private func binding(_ key: SecretKey) -> Binding<String> {
        Binding(get: { drafts.text[key] ?? "" }, set: { drafts.text[key] = $0; saved = false })
    }

    private func load() async {
        let refused = await drafts.load()
        for (key, label, _, _) in fields {
            if let reason = refused[key] { error = "Could not read the \(label) from the Keychain: \(reason)" }
        }
    }

    private func save() async {
        do {
            try await drafts.save()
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
    @State private var drafts: SecretDrafts
    @State private var webhookResult: String?
    @State private var sending = false

    private var account: PlexAccount { model.plex }
    private let webhookKey = SecretKey.homeAssistantWebhookURL

    init(model: AppModel) {
        self.model = model
        _drafts = State(initialValue: SecretDrafts([.homeAssistantWebhookURL], secrets: model.secrets))
    }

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
                            model.settings.plex.tvLibrarySectionID = nil
                            model.settings.plex.tvLibraryTitle = ""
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
                    libraryPicker("Film library", id: $model.settings.plex.librarySectionID, title: $model.settings.plex.libraryTitle, sections: account.sections)
                    libraryPicker("TV library", id: $model.settings.plex.tvLibrarySectionID, title: $model.settings.plex.tvLibraryTitle, sections: account.tvSections)
                    if account.busy { ProgressView().controlSize(.small) }
                    if let message = account.message { Text(message).font(.caption).foregroundStyle(.secondary) }
                    Text("After copying, Plex scans just the film's or series' folder when one of the library's folders is called \(model.settings.destination.libraryFolderName ?? "like your Movies folder"); otherwise the whole library.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Home Assistant") {
                Toggle("Tell Home Assistant when a film is done or fails", isOn: $model.settings.behaviour.notifyHomeAssistant)
                SecureField("Webhook URL", text: Binding(get: { drafts.text[webhookKey] ?? "" }, set: { drafts.text[webhookKey] = $0 }),
                            prompt: Text("http://homeassistant.local:8123/api/webhook/…"))
                    .disabled(!drafts.isLoaded)
                    .onSubmit { Task { await saveWebhook() } }
                HStack {
                    Button("Save") { Task { await saveWebhook() } }
                        .disabled(!drafts.isLoaded)
                    Button("Send Test") {
                        sending = true
                        Task {
                            if await saveWebhook() { webhookResult = await model.sendHomeAssistantTest() }
                            sending = false
                        }
                    }
                    .disabled(sending || drafts.trimmed(webhookKey).isEmpty)
                    if sending { ProgressView().controlSize(.small) }
                    Spacer()
                }
                if let webhookResult { Text(webhookResult).font(.caption).foregroundStyle(.secondary) }
                Text("Sends JSON with event (film_done, film_failed, episode_done, episode_failed), title, year, tmdb_id, path and dry_run; for episodes also season, episode and episode_title. The URL is kept in the Keychain. Dry runs don't send it; Send Test always does.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .textFieldStyle(.roundedBorder)
        .task {
            if let reason = await drafts.load()[webhookKey] { webhookResult = "Could not read the webhook URL from the Keychain: \(reason)" }
        }
        .task {
            await account.refresh()
            if case .signedIn = account.state {
                await account.loadServers()
                if let url = URL(string: model.settings.plex.serverURL), url.host() != nil { await account.loadSections(server: url) }
            }
        }
    }

    private func libraryPicker(_ label: String, id: Binding<String?>, title: Binding<String>, sections: [PlexClient.Section]) -> some View {
        Picker(label, selection: Binding(
            get: { id.wrappedValue ?? "" },
            set: { new in
                id.wrappedValue = new.isEmpty ? nil : new
                title.wrappedValue = sections.first { $0.id == new }?.title ?? ""
            })) {
            Text("None").tag("")
            if let id = id.wrappedValue, !sections.contains(where: { $0.id == id }) {
                Text(title.wrappedValue.isEmpty ? "Library \(id)" : title.wrappedValue).tag(id)
            }
            ForEach(sections) { section in
                Text(section.title + (section.locations.isEmpty ? "" : "  (" + section.locations.joined(separator: ", ") + ")")).tag(section.id)
            }
        }
    }

    /// False when nothing usable was saved.
    @discardableResult
    private func saveWebhook() async -> Bool {
        let value = drafts.trimmed(webhookKey)
        do {
            if !value.isEmpty { _ = try HomeAssistantWebhook.validate(value) }
            try await drafts.save()
            webhookResult = value.isEmpty ? nil : "Saved to the Keychain."
            return !value.isEmpty
        } catch {
            webhookResult = "\(error)"
            return false
        }
    }
}
