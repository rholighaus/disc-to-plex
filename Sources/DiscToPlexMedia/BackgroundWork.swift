import DiscToPlexCore
import Foundation

/// Runs blocking calls on their own threads, so neither the menu nor Swift's small shared
/// thread pool waits for them.
public enum BackgroundWork {
    /// One at a time and in order: a Keychain call blocks while macOS asks for permission, and
    /// a sign-out must not overtake the sign-in before it.
    static let keychain = DispatchQueue(label: "Disc to Plex Keychain", qos: .userInitiated)
    /// Checks on the library: a share whose server has gone can block for a minute or more.
    static let files = DispatchQueue(label: "Disc to Plex library checks", qos: .userInitiated, attributes: .concurrent)

    static func run<T: Sendable>(on queue: DispatchQueue, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in queue.async { c.resume(with: Result { try work() }) } }
    }

    /// For work that reads several secrets at once.
    public static func withKeychain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in keychain.async { c.resume(returning: work()) } }
    }

    public static func fileExists(_ url: URL) async -> Bool {
        await withCheckedContinuation { c in files.async { c.resume(returning: FileManager.default.fileExists(atPath: url.path)) } }
    }
}

extension SecretStore {
    /// Off the main thread; throws when the Keychain refuses.
    public func read(_ key: SecretKey) async throws -> String? {
        try await BackgroundWork.run(on: BackgroundWork.keychain) { try self.get(key) }
    }

    /// Off the main thread; nil when there is nothing or the Keychain refuses.
    public func value(_ key: SecretKey) async -> String? { (try? await read(key)) ?? nil }

    public func write(_ value: String?, for key: SecretKey) async throws {
        try await BackgroundWork.run(on: BackgroundWork.keychain) { try self.set(value, for: key) }
    }
}

/// Repeats a slow check without piling up: while one runs, only the newest request waits,
/// and a result that a newer request has replaced is dropped.
@MainActor
public final class LatestCheck<Value: Sendable> {
    private let apply: (Value) -> Void
    private var running = false
    private var next: (@Sendable () async -> Value)?

    public init(apply: @escaping (Value) -> Void) { self.apply = apply }

    public func request(_ check: @escaping @Sendable () async -> Value) {
        next = check
        guard !running else { return }
        running = true
        Task {
            while let check = next {
                next = nil
                let value = await check()
                if next == nil { apply(value) }
            }
            running = false
        }
    }
}
