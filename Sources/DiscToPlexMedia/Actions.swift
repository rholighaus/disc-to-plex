import Foundation

/// A side effect: anything that writes, moves, uploads, deletes or ejects.
///
/// Read-only work (ffprobe, idet, `makemkvcon info`) runs directly through a
/// `ProcessRunning`; everything else is expressed as an `Action` and handed to an
/// `ActionPerformer`, so dry-run is one swap of implementation.
public enum Action: Sendable, Equatable, CustomStringConvertible {
    /// Run a tool that writes the given files.
    case runTool(Tool, arguments: [String], writes: [URL])
    case createDirectory(URL)
    /// Copy without ever overwriting: written to `<dest>.partial`, then renamed.
    case copy(from: URL, to: URL)
    case move(from: URL, to: URL)
    /// Delete a file or folder (temp files only; never inside the destination).
    case remove(URL)
    case writeFile(URL, contents: Data)
    /// HTTP request with side effects (Plex library scan, Home Assistant webhook).
    /// `redactedURL` is what logs show; the real URL may carry a token.
    case http(method: String, url: URL, redactedURL: String)
    case eject(device: String)

    public var description: String {
        switch self {
        case .runTool(let tool, let args, let writes):
            let shown = args.map { $0.contains(" ") ? "'\($0)'" : $0 }.joined(separator: " ")
            return "run \(tool.rawValue) \(shown)" + (writes.isEmpty ? "" : "  → writes " + writes.map(\.path).joined(separator: ", "))
        case .createDirectory(let url): return "mkdir \(url.path)"
        case .copy(let from, let to): return "copy \(from.path) → \(to.path)"
        case .move(let from, let to): return "move \(from.path) → \(to.path)"
        case .remove(let url): return "remove \(url.path)"
        case .writeFile(let url, let data): return "write \(url.path) (\(data.count) bytes)"
        case .http(let method, _, let redacted): return "\(method) \(redacted)"
        case .eject(let device): return "eject \(device)"
        }
    }
}

public enum ActionError: Error, Equatable {
    case destinationExists(URL)
    case refusedOutsideAllowedRoots(URL)
    case httpStatus(Int)
}

public protocol ActionPerformer: Sendable {
    var isDryRun: Bool { get }
    /// Performs the action. `progress` receives tool stdout lines (ffmpeg `-progress`).
    func perform(_ action: Action, progress: (@Sendable (String) -> Void)?) async throws
}

extension ActionPerformer {
    public func perform(_ action: Action) async throws { try await perform(action, progress: nil) }
}

/// Thread-safe record of what was (or would have been) done.
public final class ActionLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [Action] = []
    public init() {}
    public func append(_ action: Action) { lock.withLock { entries.append(action) } }
    public var actions: [Action] { lock.withLock { entries } }
}

/// Records every action and does nothing.
public struct DryRunPerformer: ActionPerformer {
    public let log: ActionLog
    public var isDryRun: Bool { true }

    public init(log: ActionLog = ActionLog()) { self.log = log }

    public func perform(_ action: Action, progress: (@Sendable (String) -> Void)?) async throws {
        log.append(action)
    }
}

/// Does the real thing, and records it.
///
/// Safety rails: deletes are only allowed inside `removableRoots` (the working
/// folder), and copies never overwrite an existing file.
public struct LivePerformer: ActionPerformer {
    public let log: ActionLog
    let runner: ProcessRunning
    let tools: ToolLocator
    let removableRoots: [URL]
    let session: URLSession
    public var isDryRun: Bool { false }

    public init(runner: ProcessRunning = SystemProcessRunner(), tools: ToolLocator = ToolLocator(),
                removableRoots: [URL], log: ActionLog = ActionLog(), session: URLSession = .shared) {
        self.runner = runner
        self.tools = tools
        self.removableRoots = removableRoots.map(\.standardizedFileURL)
        self.log = log
        self.session = session
    }

    public func perform(_ action: Action, progress: (@Sendable (String) -> Void)?) async throws {
        log.append(action)
        let fm = FileManager.default
        switch action {
        case .runTool(let tool, let args, _):
            _ = try await runner.runChecked(try tools.locate(tool), arguments: args, onStdoutLine: progress)

        case .createDirectory(let url):
            try fm.createDirectory(at: url, withIntermediateDirectories: true)

        case .copy(let from, let to):
            guard !fm.fileExists(atPath: to.path) else { throw ActionError.destinationExists(to) }
            let partial = to.appendingPathExtension("partial")
            if fm.fileExists(atPath: partial.path) { try fm.removeItem(at: partial) }   // our own leftover
            try fm.copyItem(at: from, to: partial)
            try fm.moveItem(at: partial, to: to)

        case .move(let from, let to):
            guard !fm.fileExists(atPath: to.path) else { throw ActionError.destinationExists(to) }
            try fm.moveItem(at: from, to: to)

        case .remove(let url):
            let target = url.standardizedFileURL.path
            guard removableRoots.contains(where: { target.hasPrefix($0.path + "/") }) else {
                throw ActionError.refusedOutsideAllowedRoots(url)
            }
            if fm.fileExists(atPath: target) { try fm.removeItem(at: url) }

        case .writeFile(let url, let data):
            guard !fm.fileExists(atPath: url.path) else { throw ActionError.destinationExists(url) }
            try data.write(to: url, options: .withoutOverwriting)

        case .http(let method, let url, _):
            var request = URLRequest(url: url)
            request.httpMethod = method
            let (_, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard (200..<300).contains(status) else { throw ActionError.httpStatus(status) }

        case .eject(let device):
            _ = try await runner.runChecked(URL(fileURLWithPath: "/usr/sbin/diskutil"), arguments: ["eject", device])
        }
    }
}
