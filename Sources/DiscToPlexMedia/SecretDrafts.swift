import DiscToPlexCore
import Foundation
import Observation

/// Keychain values being edited in Settings. Only changes are saved, so a value that isn't
/// loaded yet, or that the Keychain refused to show, is never wiped by a Save.
@MainActor @Observable
public final class SecretDrafts {
    /// What the fields show.
    public var text: [SecretKey: String] = [:]
    /// What the Keychain holds; nil until read.
    private var stored: [SecretKey: String]?

    @ObservationIgnored private let secrets: SecretStore
    @ObservationIgnored private let keys: [SecretKey]

    public init(_ keys: [SecretKey], secrets: SecretStore) {
        self.keys = keys
        self.secrets = secrets
    }

    public var isLoaded: Bool { stored != nil }

    /// Reads the values once; returns the keys the Keychain refused to show.
    public func load() async -> [SecretKey: Error] {
        guard stored == nil else { return [:] }
        var found: [SecretKey: String] = [:], refused: [SecretKey: Error] = [:]
        for key in keys {
            do { found[key] = try await secrets.read(key) } catch { refused[key] = error }
        }
        // Another load may have finished meanwhile, and the user may have typed since.
        guard stored == nil else { return [:] }
        text = found
        stored = found
        return refused
    }

    public func trimmed(_ key: SecretKey) -> String {
        (text[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Does nothing until loaded.
    public func save() async throws {
        guard stored != nil else { return }
        for key in keys {
            let value = trimmed(key)
            guard value != stored?[key] ?? "" else { continue }
            try await secrets.write(value.isEmpty ? nil : value, for: key)
            stored?[key] = value
        }
    }
}
