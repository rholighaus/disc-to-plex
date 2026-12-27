import Testing
@testable import DiscToPlexMedia

@Suite("ProcessError") struct ProcessErrorTests {
    @Test func showsTheToolsWholeMessage() {
        let e = ProcessError.nonZeroExit(tool: "diskutil", code: 1, stderrTail: "Unmount of disk4 failed\nUnmount was dissented by PID 612 (/usr/bin/x)\n")
        #expect("\(e)" == "diskutil failed (code 1):\nUnmount of disk4 failed\nUnmount was dissented by PID 612 (/usr/bin/x)")
        #expect("\(ProcessError.nonZeroExit(tool: "x", code: 2, stderrTail: " \n"))" == "x failed (code 2)")
    }
}
