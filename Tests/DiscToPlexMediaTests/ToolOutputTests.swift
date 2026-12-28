import Foundation
import Testing
@testable import DiscToPlexMedia

@Suite("Tool output", .serialized) struct ToolOutputTests {
    /// A tool may end while its last output is still being read; none of it may get lost.
    @Test func allOutputArrives() async throws {
        let runner = SystemProcessRunner(running: RunningTools())
        var lost = 0
        for _ in 0..<60 {
            lost += try await withThrowingTaskGroup(of: Int.self) { group in
                for _ in 0..<16 {
                    group.addTask {
                        let r = try await runner.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "echo out; echo err >&2"])
                        return r.stdout == "out\n" && r.stderr == "err\n" ? 0 : 1
                    }
                }
                return try await group.reduce(0, +)
            }
        }
        #expect(lost == 0)
    }

    @Test func aLeftoverChildDoesNotHoldUsUp() async throws {
        let start = ContinuousClock.now
        let r = try await SystemProcessRunner(running: RunningTools()).run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "sleep 8 & echo done"])
        #expect(r.stdout == "done\n" && ContinuousClock.now - start < .seconds(6))
    }
}
