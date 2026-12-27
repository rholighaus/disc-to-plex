import DiscToPlexCore
import Foundation

/// Settings on disk: `~/Library/Application Support/Disc to Plex/settings.json`.
/// A missing or unreadable file gives defaults, which means dry-run on.
public struct SettingsStore: Sendable {
    public let file: URL

    public init(folder: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "Disc to Plex")) {
        file = folder.appending(path: "settings.json")
    }

    public func load() -> Settings {
        guard let data = try? Data(contentsOf: file),
              let settings = try? JSONDecoder().decode(Settings.self, from: data) else { return Settings() }
        return settings
    }

    /// The app's own preferences file: written in dry-run too, since it is configuration,
    /// not media (docs/DECISIONS.md).
    public func save(_ settings: Settings) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SettingsFile.export(settings).write(to: file, options: .atomic)
    }
}

public enum DestinationError: Error, Equatable, CustomStringConvertible {
    case notConfigured
    /// Not an error for a job: the share is mounted when a film needs it.
    case notMounted(String)
    case missingFolder(String)
    case mountFailed(String)

    public var description: String {
        switch self {
        case .notConfigured: return "No destination set in Settings."
        case .notMounted(let share): return "The share \(share) is not mounted yet; it is connected when a film is copied."
        case .missingFolder(let path): return "The folder \(path) does not exist."
        case .mountFailed(let reason): return reason
        }
    }

    /// Whether this stops a job (an unmounted share doesn't).
    public var isProblem: Bool {
        if case .notMounted = self { return false }
        return true
    }
}

public protocol DestinationResolving: Sendable {
    /// The library root, mounting the share if needed, silently (saved password only).
    func root() async throws -> URL
    /// The same, but macOS may show its sign-in window if the silent try fails. Only for
    /// something the user just did (Connect, Confirm, Retry).
    func root(allowUI: Bool) async throws -> URL
}

extension DestinationResolving {
    public func root(allowUI: Bool) async throws -> URL { try await root() }
}

/// Where `Movies/…` goes: a local folder, or a folder on an SMB share.
public struct Destination: DestinationResolving {
    public let settings: Settings.Destination
    let mounter: SMBMounting
    public init(_ settings: Settings.Destination, mounter: SMBMounting = SMBMounter()) {
        self.settings = settings
        self.mounter = mounter
    }

    /// `status` off the main thread: a share whose server has gone can block for a long time.
    public func checkStatus() async -> Result<URL, DestinationError> {
        await withCheckedContinuation { c in BackgroundWork.files.async { c.resume(returning: status) } }
    }

    /// Current state without mounting anything (for the menu and Settings).
    public var status: Result<URL, DestinationError> {
        switch settings.kind {
        case .local: return local()
        case .smb:
            guard let share = SMBShare(settings.smbURL) else { return .failure(.notConfigured) }
            guard let mount = mounter.mountPoint(for: share) else { return .failure(.notMounted(share.share)) }
            return existing(share.root(in: mount))
        }
    }

    public func root() async throws -> URL { try await root(allowUI: false) }

    public func root(allowUI: Bool) async throws -> URL {
        switch settings.kind {
        case .local: return try local().get()
        case .smb:
            guard let share = SMBShare(settings.smbURL) else { throw DestinationError.notConfigured }
            let mount: URL
            do { mount = try await mounter.mount(share, allowUI: allowUI) }
            catch { throw DestinationError.mountFailed(String(describing: error)) }
            return try existing(share.root(in: mount)).get()
        }
    }

    private func local() -> Result<URL, DestinationError> {
        guard !settings.localPath.isEmpty else { return .failure(.notConfigured) }
        return existing(URL(filePath: (settings.localPath as NSString).expandingTildeInPath))
    }

    private func existing(_ url: URL) -> Result<URL, DestinationError> {
        FileManager.default.fileExists(atPath: url.path) ? .success(url) : .failure(.missingFolder(url.path))
    }
}

public enum Paths {
    public static func workingFolder(_ b: Settings.Behaviour) -> URL {
        b.workingFolder.isEmpty
            ? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appending(path: "Disc to Plex")
            : URL(filePath: (b.workingFolder as NSString).expandingTildeInPath)
    }
}

/// Which external tools are present (first-run check).
public struct ToolStatus: Sendable, Equatable {
    public var makemkvcon: URL?
    public var ffmpeg: URL?
    public var ffprobe: URL?

    public init(locator: ToolLocator = ToolLocator()) {
        makemkvcon = try? locator.locate(.makemkvcon)
        ffmpeg = try? locator.locate(.ffmpeg)
        ffprobe = try? locator.locate(.ffprobe)
    }

    public var problems: [String] {
        var p: [String] = []
        if makemkvcon == nil { p.append("MakeMKV not found. Install it from makemkv.com into /Applications.") }
        if ffmpeg == nil || ffprobe == nil { p.append("ffmpeg not found. The app bundle should include it; reinstall the app.") }
        return p
    }
}
