import DiscToPlexCore
import Foundation
import Testing
@testable import DiscToPlexMedia

/// Replays canned stdout and optionally creates a file, like makemkvcon would.
struct FakeMakeMKV: ProcessRunning {
    var stdout: String
    var createFile: URL?
    var exitCode: Int32 = 0

    func run(_ executable: URL, arguments: [String], onStdoutLine: (@Sendable (String) -> Void)?) async throws -> ProcessResult {
        for line in stdout.split(separator: "\n") { onStdoutLine?(String(line)) }
        if let createFile { try Data(repeating: 1, count: 1000).write(to: createFile) }
        return ProcessResult(exitCode: exitCode, stdout: stdout, stderr: "")
    }
}

@Suite("DiscRipper")
struct DiscRipperTests {
    let tools = ToolLocator(environment: ["DISC_TO_PLEX_MAKEMKVCON": "/bin/echo"])

    final class Seen: @unchecked Sendable {
        let lock = NSLock(); var items: [RipProgress] = []
        func add(_ p: RipProgress) { lock.withLock { items.append(p) } }
    }

    @Test func aFailedRipSaysWhatMakeMKVSaid() {
        let messages = ["Error reading sector 5", "Copy failed"]
        #expect("\(RipError.toolFailed(.nonZeroExit(tool: "makemkvcon", code: 11, stderrTail: ""), messages: messages))"
            == "makemkvcon failed (code 11)\nMakeMKV said: Error reading sector 5 / Copy failed")
        #expect("\(RipError.toolFailed(.crashed(tool: "makemkvcon", signal: 11), messages: []))" == "makemkvcon crashed (signal 11)")
        let tracker = ProgressTracker(nil)
        for n in 1...4 { tracker.consume(#"MSG:5000,0,0,"message \#(n)","",""#) }
        #expect(tracker.lastMessages == ["message 2", "message 3", "message 4"])
    }

    /// The real runner tells a crash from an error code, and the messages come along.
    @Test func realToolFailures() async throws {
        let runner = SystemProcessRunner(), sh = URL(filePath: "/bin/sh")
        await #expect(throws: ProcessError.crashed(tool: "sh", signal: SIGSEGV)) { try await runner.runChecked(sh, arguments: ["-c", "kill -SEGV $$"]) }
        await #expect(throws: ProcessError.nonZeroExit(tool: "sh", code: 11, stderrTail: "")) { try await runner.runChecked(sh, arguments: ["-c", "exit 11"]) }
    }

    @Test func infoParsesTitlesAndReportsProgress() async throws {
        let out = """
        PRGC:3102,0,"Processing title sets"
        PRGV:0,32768,65536
        CINFO:2,0,"SAMPLE_DISC"
        TINFO:0,9,0,"1:58:03"
        TINFO:1,9,0,"0:04:10"
        """
        let seen = Seen()
        let disc = try await DiscRipper(runner: FakeMakeMKV(stdout: out), tools: tools, performer: DryRunPerformer())
            .info(.folder("/x"), onProgress: { seen.add($0) })
        #expect(disc.titles.map(\.durationSeconds) == [7083, 250])
        #expect(seen.items == [RipProgress(step: "Processing title sets", fraction: 0.5)])
    }

    /// makemkvcon exits 0 here; the missing titles are the signal.
    @Test func infoWithoutTitlesFailsWithLastMessage() async {
        let out = #"MSG:5010,0,0,"Failed to open disc","Failed to open disc""# + "\nTCOUNT:0"
        await #expect(throws: RipError.noTitles(lastMessage: "Failed to open disc")) {
            try await DiscRipper(runner: FakeMakeMKV(stdout: out), tools: tools, performer: DryRunPerformer()).info(.folder("/x"))
        }
    }

    @Test func dryRunRipRecordsAndWritesNothing() async throws {
        let dir = try makeTempDir().appending(path: "rip")
        let log = ActionLog()
        let file = try await DiscRipper(runner: FakeMakeMKV(stdout: ""), tools: tools, performer: DryRunPerformer(log: log))
            .rip(.device("/dev/rdisk4"), title: 2, into: dir)
        #expect(file.lastPathComponent == "title_t02.mkv")
        #expect(log.actions.count == 2)
        #expect(log.actions.last?.description.contains("mkv dev:/dev/rdisk4 2") == true)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func liveRipFindsTheNewFile() async throws {
        let dir = try makeTempDir().appending(path: "rip")
        let expected = dir.appending(path: "Sample_t02.mkv")
        let ripper = DiscRipper(runner: FakeMakeMKV(stdout: "PRGV:65536,65536,65536", createFile: expected), tools: tools,
                                performer: LivePerformer(runner: FakeMakeMKV(stdout: "", createFile: expected), tools: tools, removableRoots: [dir]))
        #expect(try await ripper.rip(.device("/dev/rdisk4"), title: 2, into: dir).lastPathComponent == expected.lastPathComponent)
    }

    @Test func liveRipWithoutFileFails() async throws {
        let dir = try makeTempDir().appending(path: "rip")
        let out = #"MSG:5010,0,0,"Failed to open disc","Failed to open disc""#
        let ripper = DiscRipper(runner: FakeMakeMKV(stdout: out), tools: tools,
                                performer: LivePerformer(runner: FakeMakeMKV(stdout: out), tools: tools, removableRoots: [dir]))
        await #expect(throws: RipError.noOutput(lastMessage: "Failed to open disc")) {
            try await ripper.rip(.device("/dev/rdisk4"), title: 0, into: dir)
        }
    }
}
