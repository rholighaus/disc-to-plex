import Testing
@testable import DiscToPlexCore

@Suite("MakeMKV commands")
struct MakeMKVArgumentsTests {
    @Test func sources() {
        #expect(MakeMKVArguments.Source.device("/dev/rdisk4").argument == "dev:/dev/rdisk4")
        #expect(MakeMKVArguments.Source.folder("/x/Backup").argument == "file:/x/Backup")
        #expect(MakeMKVArguments.Source.iso("/x/a.iso").argument == "iso:/x/a.iso")
    }

    @Test func infoAndRip() {
        #expect(MakeMKVArguments.info(.device("/dev/rdisk4")) == ["-r", "--progress=-same", "--noscan", "--minlength=120", "info", "dev:/dev/rdisk4"])
        #expect(MakeMKVArguments.rip(.device("/dev/rdisk4"), titleIndex: 3, outputFolder: "/w").suffix(4) == ["mkv", "dev:/dev/rdisk4", "3", "/w"])
    }

    // Lines as printed by MakeMKV 2.1.0 (captured on this machine).
    @Test(arguments: [
        (#"PRGT:5018,0,"Scanning CD-ROM devices""#, MakeMKVRobotLine.totalTitle("Scanning CD-ROM devices")),
        (#"PRGC:3102,0,"Processing title sets""#, .currentTitle("Processing title sets")),
        ("PRGV:0,32768,65536", .progress(current: 0, total: 0.5)),
        ("PRGV:1,2,0", .other),
        (#"MSG:5010,0,0,"Failed to open disc","Failed to open disc""#, .message(code: 5010, text: "Failed to open disc")),
        (#"DRV:0,256,999,0,"","","""#, .other),
    ])
    func robotLines(line: String, expected: MakeMKVRobotLine) {
        #expect(MakeMKVRobotLine.parse(line) == expected)
    }
}
