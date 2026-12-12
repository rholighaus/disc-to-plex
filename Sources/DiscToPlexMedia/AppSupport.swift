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
    case notMounted(String)
    case missingFolder(String)

    public var description: String {
        switch self {
        case .notConfigured: return "No destination set in Settings."
        case .notMounted(let share): return "The share \(share) is not mounted. Mount it in Finder (automatic mounting comes in a later version)."
        case .missingFolder(let path): return "The folder \(path) does not exist."
        }
    }
}

public enum Paths {
    /// Library root that `Movies/…` goes under.
    public static func destinationRoot(_ d: Settings.Destination, volumesFolder: URL = URL(filePath: "/Volumes"),
                                       fileManager: FileManager = .default) -> Result<URL, DestinationError> {
        switch d.kind {
        case .local:
            guard !d.localPath.isEmpty else { return .failure(.notConfigured) }
            let url = URL(filePath: (d.localPath as NSString).expandingTildeInPath)
            return fileManager.fileExists(atPath: url.path) ? .success(url) : .failure(.missingFolder(url.path))
        case .smb:
            // smb://host/share/sub/path → /Volumes/share/sub/path once Finder has mounted it.
            guard let url = URL(string: d.smbURL), url.scheme?.lowercased() == "smb", url.host() != nil else {
                return .failure(.notConfigured)
            }
            let parts = url.path().split(separator: "/").map { $0.removingPercentEncoding ?? String($0) }
            guard let share = parts.first else { return .failure(.notConfigured) }
            let mount = volumesFolder.appending(path: share)
            guard fileManager.fileExists(atPath: mount.path) else { return .failure(.notMounted(share)) }
            return .success(parts.dropFirst().reduce(mount) { $0.appending(path: $1) })
        }
    }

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
