import DiscToPlexCore
import DiskArbitration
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
    /// The same, but for a file the user chose to replace: `old`, at `to` or under another name.
    /// It goes only once the new one is there in full, and comes back if the swap fails.
    case replace(from: URL, to: URL, old: URL)
    case move(from: URL, to: URL)
    /// Delete a file or folder (temp files only; never inside the destination).
    case remove(URL)
    case writeFile(URL, contents: Data)
    /// HTTP request with side effects (Plex library scan, Home Assistant webhook).
    /// Logs show only the method and `redactedURL`; the headers may carry a token.
    case http(HTTPRequest)
    case eject(device: String)

    public var description: String {
        switch self {
        case .runTool(let tool, let args, let writes):
            let shown = args.map { $0.contains(" ") ? "'\($0)'" : $0 }.joined(separator: " ")
            return "run \(tool.rawValue) \(shown)" + (writes.isEmpty ? "" : "  → writes " + writes.map(\.path).joined(separator: ", "))
        case .createDirectory(let url): return "mkdir \(url.path)"
        case .copy(let from, let to): return "copy \(from.path) → \(to.path)"
        case .replace(let from, let to, let old): return "copy \(from.path) → \(to.path), then remove the old \(old.path)"
        case .move(let from, let to): return "move \(from.path) → \(to.path)"
        case .remove(let url): return "remove \(url.path)"
        case .writeFile(let url, let data): return "write \(url.path) (\(data.count) bytes)"
        case .http(let request): return "\(request.method) \(request.redactedURL)"
        case .eject(let device): return "eject \(device)"
        }
    }
}

public enum ActionError: Error, Equatable {
    case destinationExists(URL)
    case refusedOutsideAllowedRoots(URL)
    case httpStatus(Int)
    /// Eject is only for optical discs; anything else (an external drive) is refused.
    case refusedNotOpticalDisc(String)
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
/// folder), and copies never overwrite an existing file. Only `.replace`, which needs the
/// user's choice for that very film or episode, removes the one file it takes the place of.
public struct LivePerformer: ActionPerformer {
    public let log: ActionLog
    let runner: ProcessRunning
    let tools: ToolLocator
    let removableRoots: [URL]
    let transport: HTTPTransport
    public var isDryRun: Bool { false }

    public init(runner: ProcessRunning = SystemProcessRunner(), tools: ToolLocator = ToolLocator(),
                removableRoots: [URL], log: ActionLog = ActionLog(), transport: @escaping HTTPTransport = HTTPTransports.urlSession) {
        self.runner = runner
        self.tools = tools
        self.removableRoots = removableRoots.map(\.standardizedFileURL)
        self.log = log
        self.transport = transport
    }

    /// Whether DiskArbitration describes `bsdName` as DVD, Blu-ray or CD media.
    public static func isOpticalDisc(_ bsdName: String) -> Bool {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName),
              let info = DADiskCopyDescription(disk) as? [CFString: Any],
              let kind = info[kDADiskDescriptionMediaKindKey] as? String else { return false }
        return ["IODVDMedia", "IOBDMedia", "IOCDMedia"].contains(kind)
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
            try fm.moveItem(at: try copyInFull(from, nextTo: to), to: to)

        case .replace(let from, let to, let replaced):
            guard replaced.standardizedFileURL.path == to.standardizedFileURL.path else {
                // Another name: nothing to swap. A finished copy from an earlier try is kept.
                if fm.fileExists(atPath: to.path) {
                    guard isFinishedCopy(from, at: to) else { throw ActionError.destinationExists(to) }
                } else {
                    try fm.moveItem(at: try copyInFull(from, nextTo: to), to: to)
                }
                if fm.fileExists(atPath: replaced.path) { try fm.removeItem(at: replaced) }
                return
            }
            let old = to.appendingPathExtension("replaced")
            if fm.fileExists(atPath: old.path) {
                // An earlier swap was cut off: before the new file came, the old one goes back.
                if fm.fileExists(atPath: to.path) { try fm.removeItem(at: old) } else { try fm.moveItem(at: old, to: to) }
            }
            if fm.fileExists(atPath: to.path), isFinishedCopy(from, at: to) { return }
            let new = try copyInFull(from, nextTo: to)
            guard fm.fileExists(atPath: to.path) else { try fm.moveItem(at: new, to: to); return }
            // Two renames rather than one over the old file: that works on every share.
            try fm.moveItem(at: to, to: old)
            do { try fm.moveItem(at: new, to: to) } catch {
                try? fm.moveItem(at: old, to: to)
                throw error
            }
            try? fm.removeItem(at: old)   // the new file is in place, so no reason to fail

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

        case .http(let request):
            let (_, response) = try await transport(request.urlRequest)
            guard (200..<300).contains(response.statusCode) else { throw ActionError.httpStatus(response.statusCode) }

        case .eject(let device):
            guard Self.isOpticalDisc(device) else { throw ActionError.refusedNotOpticalDisc(device) }
            _ = try await runner.runChecked(URL(fileURLWithPath: "/usr/sbin/diskutil"), arguments: ["eject", device])
        }
    }

    /// Same size, and for small files (subtitles) the same content.
    private func isFinishedCopy(_ file: URL, at dest: URL) -> Bool {
        let fm = FileManager.default
        guard let a = try? fm.attributesOfItem(atPath: file.path)[.size] as? Int,
              let b = try? fm.attributesOfItem(atPath: dest.path)[.size] as? Int, a == b else { return false }
        return a > 10_000_000 || fm.contentsEqual(atPath: file.path, andPath: dest.path)
    }

    /// Copies to `<dest>.partial` and returns that. A cancelled copy never gets its final name
    /// (copying itself can't be interrupted), nor does one that isn't complete.
    private func copyInFull(_ from: URL, nextTo dest: URL) throws -> URL {
        let fm = FileManager.default
        try Task.checkCancellation()
        let partial = dest.appendingPathExtension("partial")
        if fm.fileExists(atPath: partial.path) { try fm.removeItem(at: partial) }   // our own leftover
        try fm.copyItem(at: from, to: partial)
        if Task.isCancelled {
            try? fm.removeItem(at: partial)
            throw CancellationError()
        }
        let sizes = try [from, partial].map { try fm.attributesOfItem(atPath: $0.path)[.size] as? Int }
        guard sizes[0] == sizes[1] else {
            try? fm.removeItem(at: partial)
            throw CocoaError(.fileWriteUnknown)
        }
        return partial
    }
}
