import Foundation

public struct ProcessResult: Sendable, Equatable {
    public var exitCode: Int32
    public var stdout: String
    /// The last part of stderr (bounded, for error messages and idet summaries).
    public var stderr: String
    /// Ended by a signal, whose number is then `exitCode`: it crashed or was killed.
    public var crashed: Bool

    public init(exitCode: Int32, stdout: String, stderr: String, crashed: Bool = false) {
        self.crashed = crashed
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum ProcessError: Error, Equatable, CustomStringConvertible {
    case launchFailed(String)
    case nonZeroExit(tool: String, code: Int32, stderrTail: String)
    case crashed(tool: String, signal: Int32)

    /// Shown to the user as is: the tool's own words, with real line breaks.
    public var description: String {
        switch self {
        case .launchFailed(let reason): return "could not start: \(reason)"
        case .nonZeroExit(let tool, let code, let stderrTail):
            let said = stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(tool) failed (code \(code))" + (said.isEmpty ? "" : ":\n\(said)")
        case .crashed(let tool, let signal): return "\(tool) crashed (signal \(signal))"
        }
    }

    /// `diskutil` names who refused an eject; the lock screen belongs to loginwindow.
    var isRefusedByLockScreen: Bool {
        guard case .nonZeroExit("diskutil", _, let said) = self else { return false }
        return said.contains("dissented") && said.contains("/loginwindow.app/")
    }
}

public protocol ProcessRunning: Sendable {
    /// Runs a tool to completion. `onStdoutLine` receives each stdout line as it arrives.
    /// Cancelling the calling task terminates the process; `run` returns (throwing
    /// `CancellationError`) only once it has really ended.
    func run(_ executable: URL, arguments: [String], onStdoutLine: (@Sendable (String) -> Void)?) async throws -> ProcessResult
}

extension ProcessRunning {
    public func run(_ executable: URL, arguments: [String]) async throws -> ProcessResult {
        try await run(executable, arguments: arguments, onStdoutLine: nil)
    }

    /// Runs and throws on a non-zero exit.
    public func runChecked(_ executable: URL, arguments: [String], onStdoutLine: (@Sendable (String) -> Void)? = nil) async throws -> ProcessResult {
        let result = try await run(executable, arguments: arguments, onStdoutLine: onStdoutLine)
        if result.crashed { throw ProcessError.crashed(tool: executable.lastPathComponent, signal: result.exitCode) }
        guard result.exitCode == 0 else {
            throw ProcessError.nonZeroExit(tool: executable.lastPathComponent, code: result.exitCode,
                                           stderrTail: String(result.stderr.suffix(2000)))
        }
        return result
    }
}

/// Foundation `Process` with line-buffered output and cancellation.
public struct SystemProcessRunner: ProcessRunning {
    private let running: RunningTools

    public init(running: RunningTools = .shared) { self.running = running }

    public func run(_ executable: URL, arguments: [String], onStdoutLine: (@Sendable (String) -> Void)?) async throws -> ProcessResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let out = LineCollector(keepLimit: 4_000_000, onLine: onStdoutLine)
        let err = LineCollector(keepLimit: 256_000, onLine: nil)
        for (pipe, collector) in [(outPipe, out), (errPipe, err)] {
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {                       // the end: nothing more can come
                    handle.readabilityHandler = nil
                    collector.reachedEnd.signal()
                } else {
                    collector.consume(data)
                }
            }
        }

        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<ProcessResult, Error>) in
                process.terminationHandler = { [running] p in
                    running.ended(p)
                    // The last output may still be on its way through a handler. Not for ever: a
                    // process the tool left behind can hold the pipes open.
                    let deadline = DispatchTime.now() + 2
                    _ = out.reachedEnd.wait(timeout: deadline)
                    _ = err.reachedEnd.wait(timeout: deadline)
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    out.finish(); err.finish()
                    cont.resume(returning: ProcessResult(exitCode: p.terminationStatus, stdout: out.text, stderr: err.text,
                                                       crashed: p.terminationReason == .uncaughtSignal))
                }
                do {
                    try running.start(process)
                    // Cancelled before the launch: the handler below found nothing to stop.
                    if Task.isCancelled { Self.stop(process) }
                } catch {
                    process.terminationHandler = nil
                    cont.resume(throwing: ProcessError.launchFailed("\(executable.path): \(error.localizedDescription)"))
                }
            }
        } onCancel: {
            Self.stop(process)
        }
        try Task.checkCancellation()
        return result
    }

    /// Asks the tool to end, then insists: makemkvcon can hang on a drive that has gone.
    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
}

/// Every tool that is running now, so that quitting the app ends them too: a child process
/// outlives its parent, and a left-over makemkvcon keeps the drive busy.
public final class RunningTools: @unchecked Sendable {
    public static let shared = RunningTools()

    private let lock = NSLock()
    private var processes: [Process] = []
    private var closed = false

    public init() {}

    /// Launches inside the lock, so no tool can slip past `stopAll`.
    func start(_ process: Process) throws {
        try lock.withLock {
            guard !closed else { throw CancellationError() }
            try process.run()
            processes.append(process)
        }
    }

    func ended(_ process: Process) {
        lock.withLock { processes.removeAll { $0 === process } }
    }

    /// Ends all tools and starts no more. Blocks, for `grace` seconds at most: the app is about to go.
    public func stopAll(grace: TimeInterval = 2) {
        let all = lock.withLock { closed = true; return processes }
        all.filter(\.isRunning).forEach { $0.terminate() }
        let deadline = Date.now.addingTimeInterval(grace)
        while all.contains(where: \.isRunning), Date.now < deadline { usleep(20_000) }
        for process in all where process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
}

/// Splits a byte stream into lines, forwards them, and keeps a bounded tail.
final class LineCollector: @unchecked Sendable {
    /// Signalled once everything has been consumed.
    let reachedEnd = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var pending = Data()
    private var kept = ""
    private let keepLimit: Int
    private let onLine: (@Sendable (String) -> Void)?

    init(keepLimit: Int, onLine: (@Sendable (String) -> Void)?) {
        self.keepLimit = keepLimit
        self.onLine = onLine
    }

    func consume(_ data: Data) {
        guard !data.isEmpty else { return }
        var lines: [String] = []
        lock.withLock {
            pending.append(data)
            while let nl = pending.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                let line = String(decoding: pending[pending.startIndex..<nl], as: UTF8.self)
                pending.removeSubrange(pending.startIndex...nl)
                if !line.isEmpty { lines.append(line) }
            }
            for line in lines { append(line) }
        }
        lines.forEach { onLine?($0) }
    }

    func finish() {
        var last: String?
        lock.withLock {
            if !pending.isEmpty {
                last = String(decoding: pending, as: UTF8.self)
                pending.removeAll()
                append(last!)
            }
        }
        if let last { onLine?(last) }
    }

    var text: String { lock.withLock { kept } }

    private func append(_ line: String) {
        kept += line + "\n"
        if kept.utf8.count > keepLimit { kept = String(kept.suffix(keepLimit / 2)) }
    }
}
