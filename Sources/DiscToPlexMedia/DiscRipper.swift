import DiscToPlexCore
import Foundation

public enum RipError: Error, Equatable, CustomStringConvertible {
    /// MakeMKV found no titles; `lastMessage` is its last MSG line (e.g. "Failed to open disc").
    case noTitles(lastMessage: String?)
    /// The rip ended without producing a file.
    case noOutput(lastMessage: String?)
    /// makemkvcon crashed or gave an error code; with its last messages.
    case toolFailed(ProcessError, messages: [String])

    public var description: String {
        switch self {
        case .noTitles(let m): return "MakeMKV found no titles" + (m.map { ": \($0)" } ?? "")
        case .noOutput(let m): return "MakeMKV produced no file" + (m.map { ": \($0)" } ?? "")
        case .toolFailed(let error, let messages):
            return "\(error)" + (messages.isEmpty ? "" : "\nMakeMKV said: " + messages.joined(separator: " / "))
        }
    }
}

public struct RipProgress: Sendable, Equatable {
    public var step: String
    public var fraction: Double
    /// Of the current step alone; it moves while `fraction` stands still.
    public var current: Double
    /// Something MakeMKV said just now, e.g. a read error; the rest is as before.
    public var message: String?

    public init(step: String, fraction: Double, current: Double = 0, message: String? = nil) {
        self.step = step
        self.fraction = fraction
        self.current = current
        self.message = message
    }
}

/// Reads discs and rips titles with `makemkvcon`.
///
/// MakeMKV 2.1 exits 0 even when it cannot open the disc, so success is judged by
/// the output (title count, file on disk), never by the exit code alone.
public struct DiscRipper: Sendable {
    let runner: ProcessRunning
    let tools: ToolLocator
    let performer: ActionPerformer

    public init(runner: ProcessRunning = SystemProcessRunner(), tools: ToolLocator = ToolLocator(), performer: ActionPerformer) {
        self.runner = runner
        self.tools = tools
        self.performer = performer
    }

    /// Read-only, so it runs in dry-run as well.
    public func info(_ source: MakeMKVArguments.Source, onProgress: (@Sendable (RipProgress) -> Void)? = nil) async throws -> DiscInfo {
        let tracker = ProgressTracker(onProgress)
        let result = try await runner.run(try tools.locate(.makemkvcon), arguments: MakeMKVArguments.info(source),
                                          onStdoutLine: { tracker.consume($0) })
        let disc = MakeMKVInfoParser.parse(result.stdout)
        guard !disc.titles.isEmpty else { throw RipError.noTitles(lastMessage: tracker.lastMessage) }
        return disc
    }

    /// Rips one title into `folder` and returns the file. In dry-run, returns where the
    /// file would be (MakeMKV names it itself; the name is a placeholder).
    public func rip(_ source: MakeMKVArguments.Source, title: Int, into folder: URL,
                    onProgress: (@Sendable (RipProgress) -> Void)? = nil) async throws -> URL {
        try await performer.perform(.createDirectory(folder))
        let before = Set(mkvFiles(in: folder))
        let tracker = ProgressTracker(onProgress)
        let placeholder = folder.appending(path: "title_t\(String(format: "%02d", title)).mkv")
        do {
            try await performer.perform(.runTool(.makemkvcon,
                arguments: MakeMKVArguments.rip(source, titleIndex: title, outputFolder: folder.path), writes: [placeholder]),
                progress: { tracker.consume($0) })
        } catch let error as ProcessError {
            // MakeMKV gives its reasons as messages on stdout, not on stderr.
            throw RipError.toolFailed(error, messages: tracker.lastMessages)
        }
        if performer.isDryRun { return placeholder }
        let new = mkvFiles(in: folder).filter { !before.contains($0) }
        guard let file = new.max(by: { size($0) < size($1) }), size(file) > 0 else {
            throw RipError.noOutput(lastMessage: tracker.lastMessage)
        }
        return file
    }

    func mkvFiles(in folder: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .filter { $0.pathExtension.lowercased() == "mkv" }
    }

    func size(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }
}

/// Turns robot lines into progress callbacks and remembers the last message.
final class ProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let callback: (@Sendable (RipProgress) -> Void)?
    private var step = ""
    private var last = (fraction: 0.0, current: 0.0)
    private var messages: [String] = []

    init(_ callback: (@Sendable (RipProgress) -> Void)?) { self.callback = callback }

    var lastMessage: String? { lastMessages.last }
    /// The last three; the reason often comes just before a general "failed".
    var lastMessages: [String] { lock.withLock { messages } }

    func consume(_ line: String) {
        var report: RipProgress?
        lock.withLock {
            switch MakeMKVRobotLine.parse(line) {
            case .currentTitle(let t): step = t
            case .totalTitle(let t) where step.isEmpty: step = t
            case .progress(let current, let total):
                last = (min(1, max(0, total)), min(1, max(0, current)))
                report = RipProgress(step: step, fraction: last.fraction, current: last.current)
            case .message(_, let text):
                messages = (messages + [text]).suffix(3)
                report = RipProgress(step: step, fraction: last.fraction, current: last.current, message: text)
            default: break
            }
        }
        if let report { callback?(report) }
    }
}
