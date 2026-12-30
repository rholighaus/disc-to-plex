import Foundation

/// Everything the user can configure, except secrets.
///
/// Secrets (API keys, tokens, passwords, the Home Assistant webhook URL) are never
/// fields here; they live in the Keychain behind `SecretStore`. That keeps the
/// exported settings file safe to hand to another Mac by construction.
public struct Settings: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion = Settings.currentSchemaVersion
    public var destination = Destination()
    /// TV series have their own address: a film share may hold nothing but films.
    public var tvDestination = Destination.tv
    public var plex = Plex()
    public var encoding = Encoding()
    public var subtitles = Subtitles()
    public var behaviour = Behaviour()

    public init() {}

    public struct Destination: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable { case smb, local }
        public var kind: Kind = .smb
        /// e.g. "smb://plex.local/media"; credentials are kept by macOS when mounting.
        public var smbURL = ""
        public var localPath = ""
        public var moviesFolder = "Movies"
        public init() {}

        /// Not set up until it has an address; `moviesFolder` is then the TV folder.
        public static var tv: Destination {
            var d = Destination()
            d.moviesFolder = "TV Shows"
            return d
        }

        /// Whether there is an address at all (it may still be unreachable).
        public var isSetUp: Bool {
            switch kind {
            case .smb: return SMBShare(smbURL) != nil
            case .local: return !localPath.trimmingCharacters(in: .whitespaces).isEmpty
            }
        }

        /// The name of the folder that holds the film folders: the Movies folder, or
        /// when that is empty, the last folder of the share or local path. Used to find
        /// the same folder among the Plex library's folders.
        public var libraryFolderName: String? {
            let trimmed = moviesFolder.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return PlexNaming.sanitize(trimmed) }
            switch kind {
            case .smb:
                guard let share = SMBShare(smbURL) else { return nil }
                return share.subpath.last ?? share.share
            case .local:
                let last = URL(filePath: (localPath as NSString).expandingTildeInPath).lastPathComponent
                return localPath.isEmpty || last == "/" ? nil : last
            }
        }
    }

    public struct Plex: Codable, Sendable, Equatable {
        /// e.g. "http://plex.local:32400". The token comes from the PIN sign-in.
        public var serverURL = ""
        /// Library section to scan; chosen after sign-in.
        public var librarySectionID: String?
        /// Shown in Settings; chosen with the library.
        public var serverName = ""
        public var libraryTitle = ""
        /// The TV library to scan.
        public var tvLibrarySectionID: String?
        public var tvLibraryTitle = ""
        public init() {}
    }

    public struct Encoding: Codable, Sendable, Equatable {
        public var videoMode: PlanningPreferences.VideoMode = .hevc
        /// VideoToolbox `-q:v` for HD and 4K sources; 60 calibrated on two real Blu-rays, not on 4K (docs/DECISIONS.md).
        public var hevcQuality = 60
        /// `-q:v` for SD (DVD) sources; 53 calibrated on a real DVD (docs/DECISIONS.md).
        public var hevcQualitySD = 53
        public var copyHEVCSources = false
        public var keepOriginalAudio = true
        public var eac3BitrateKbps = 640
        public init() {}
    }

    public struct Subtitles: Codable, Sendable, Equatable {
        public var englishForForeignFilms = true
        public var sdhForEnglishFilms = true
        public var forced = true
        public var useOCR = true
        public var useOpenSubtitles = true
        public init() {}
    }

    public struct Behaviour: Codable, Sendable, Equatable {
        public var ejectWhenDone = true
        public var keepTempFiles = false
        /// No idle sleep while a disc is read, ripped, encoded or copied.
        public var keepAwake = true
        /// On by default: nothing is written, moved, uploaded or deleted until the user turns it off.
        public var dryRun = true
        /// Where rips and encodes are staged; empty = ~/Movies/Disc to Plex.
        public var workingFolder = ""
        public var notifyHomeAssistant = false
        public init() {}
    }

    /// Settings → planner inputs.
    public var planningPreferences: PlanningPreferences {
        var p = PlanningPreferences()
        p.videoMode = encoding.videoMode
        p.hevcQuality = min(max(encoding.hevcQuality, 1), 100)
        p.hevcQualitySD = min(max(encoding.hevcQualitySD, 1), 100)
        p.copyHEVCSources = encoding.copyHEVCSources
        p.keepOriginalAudio = encoding.keepOriginalAudio
        p.eac3BitrateKbps = encoding.eac3BitrateKbps
        p.englishSubtitlesForForeignFilms = subtitles.englishForForeignFilms
        p.sdhSubtitlesForEnglishFilms = subtitles.sdhForEnglishFilms
        p.forcedSubtitles = subtitles.forced
        p.useOCR = subtitles.useOCR
        p.useOpenSubtitles = subtitles.useOpenSubtitles
        return p
    }

    public var naming: PlexNaming { PlexNaming(moviesFolder: destination.moviesFolder) }
    public var tvNaming: TVNaming { TVNaming(folder: tvDestination.moviesFolder) }
}

// MARK: - Decoding with defaults

extension Settings {
    // Missing keys fall back to defaults so older exports keep importing.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Settings.currentSchemaVersion
        destination = try c.decodeIfPresent(Destination.self, forKey: .destination) ?? Destination()
        tvDestination = try c.decodeIfPresent(Destination.self, forKey: .tvDestination) ?? .tv
        plex = try c.decodeIfPresent(Plex.self, forKey: .plex) ?? Plex()
        encoding = try c.decodeIfPresent(Encoding.self, forKey: .encoding) ?? Encoding()
        subtitles = try c.decodeIfPresent(Subtitles.self, forKey: .subtitles) ?? Subtitles()
        behaviour = try c.decodeIfPresent(Behaviour.self, forKey: .behaviour) ?? Behaviour()
    }
}

// MARK: - Import / export

public enum SettingsFile {
    public enum ImportError: Error, Equatable {
        case unreadable(String)
        case newerSchema(found: Int, supported: Int)
    }

    public static func export(_ settings: Settings) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(settings)
    }

    /// Imported settings keep dry-run switched on, so a copied configuration never acts
    /// on a new Mac before the user has checked it.
    public static func importSettings(_ data: Data) throws -> Settings {
        var settings: Settings
        do { settings = try JSONDecoder().decode(Settings.self, from: data) }
        catch { throw ImportError.unreadable(String(describing: error)) }
        guard settings.schemaVersion <= Settings.currentSchemaVersion else {
            throw ImportError.newerSchema(found: settings.schemaVersion, supported: Settings.currentSchemaVersion)
        }
        settings.schemaVersion = Settings.currentSchemaVersion
        settings.behaviour.dryRun = true
        return settings
    }
}

// MARK: - Secrets

public enum SecretKey: String, CaseIterable, Sendable {
    case tmdbCredential
    case plexToken
    /// The chosen server's own access token (from plex.tv resources).
    case plexServerToken
    case plexClientIdentifier
    case openSubtitlesAPIKey
    case openSubtitlesUsername
    case openSubtitlesPassword
    case homeAssistantWebhookURL
}

/// Keychain in the app; in-memory in tests.
public protocol SecretStore: Sendable {
    func get(_ key: SecretKey) throws -> String?
    func set(_ value: String?, for key: SecretKey) throws
}

public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private var values: [SecretKey: String] = [:]
    private let lock = NSLock()
    public init() {}
    public func get(_ key: SecretKey) throws -> String? { lock.withLock { values[key] } }
    public func set(_ value: String?, for key: SecretKey) throws { lock.withLock { values[key] = value } }
}

// MARK: - Tolerant decoding of each section
//
// Every field falls back to its default when missing or of the wrong type, so a
// settings file from an older or newer build still imports.

extension KeyedDecodingContainer {
    func value<T: Decodable>(_ key: Key, or fallback: T) -> T {
        ((try? decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
    }
}

extension Settings.Destination {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self), d = Self()
        self.init()
        kind = c.value(.kind, or: d.kind)
        smbURL = c.value(.smbURL, or: d.smbURL)
        localPath = c.value(.localPath, or: d.localPath)
        moviesFolder = c.value(.moviesFolder, or: d.moviesFolder)
    }
}

extension Settings.Plex {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self), d = Self()
        self.init()
        serverURL = c.value(.serverURL, or: d.serverURL)
        librarySectionID = c.value(.librarySectionID, or: d.librarySectionID)
        serverName = c.value(.serverName, or: d.serverName)
        libraryTitle = c.value(.libraryTitle, or: d.libraryTitle)
        tvLibrarySectionID = c.value(.tvLibrarySectionID, or: d.tvLibrarySectionID)
        tvLibraryTitle = c.value(.tvLibraryTitle, or: d.tvLibraryTitle)
    }
}

extension Settings.Encoding {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self), d = Self()
        self.init()
        videoMode = c.value(.videoMode, or: d.videoMode)
        hevcQuality = c.value(.hevcQuality, or: d.hevcQuality)
        hevcQualitySD = c.value(.hevcQualitySD, or: d.hevcQualitySD)
        copyHEVCSources = c.value(.copyHEVCSources, or: d.copyHEVCSources)
        keepOriginalAudio = c.value(.keepOriginalAudio, or: d.keepOriginalAudio)
        eac3BitrateKbps = c.value(.eac3BitrateKbps, or: d.eac3BitrateKbps)
    }
}

extension Settings.Subtitles {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self), d = Self()
        self.init()
        englishForForeignFilms = c.value(.englishForForeignFilms, or: d.englishForForeignFilms)
        sdhForEnglishFilms = c.value(.sdhForEnglishFilms, or: d.sdhForEnglishFilms)
        forced = c.value(.forced, or: d.forced)
        useOCR = c.value(.useOCR, or: d.useOCR)
        useOpenSubtitles = c.value(.useOpenSubtitles, or: d.useOpenSubtitles)
    }
}

extension Settings.Behaviour {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self), d = Self()
        self.init()
        ejectWhenDone = c.value(.ejectWhenDone, or: d.ejectWhenDone)
        keepAwake = c.value(.keepAwake, or: d.keepAwake)
        keepTempFiles = c.value(.keepTempFiles, or: d.keepTempFiles)
        dryRun = c.value(.dryRun, or: d.dryRun)
        workingFolder = c.value(.workingFolder, or: d.workingFolder)
        notifyHomeAssistant = c.value(.notifyHomeAssistant, or: d.notifyHomeAssistant)
    }
}
