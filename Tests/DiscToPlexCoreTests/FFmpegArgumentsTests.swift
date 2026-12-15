import Foundation
import Testing
@testable import DiscToPlexCore

@Suite("FFmpegArguments")
struct FFmpegArgumentsTests {
    func plan(_ fixtureName: String, kind: DiscKind = .bluray, lang: String = "en", prefs: PlanningPreferences = PlanningPreferences(), scan: ScanType? = nil) throws -> MediaPlan {
        try MediaPlanner.plan(try FFProbeParser.parse(fixture(fixtureName)),
                              context: PlanningContext(discKind: kind, originalLanguage: Language(lang), scanType: scan),
                              preferences: prefs)
    }

    /// Value following `flag` in the list.
    func value(_ args: [String], _ flag: String) -> String? {
        args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    }

    @Test func blurayEncode() throws {
        let args = FFmpegArguments.encode(plan: try plan("ffprobe-bluray.json"), input: "/in.mkv", output: "/out.mkv", title: "Sample (2020)")
        #expect(args.last == "/out.mkv")
        #expect(args.contains("-n"))
        #expect(!args.contains("-y"))
        // Maps: video 0, then audio 1 twice (EAC3 + original). No subtitle streams.
        let maps = args.indices.filter { args[$0] == "-map" }.map { args[$0 + 1] }
        #expect(maps == ["0:0", "0:1", "0:1"])
        #expect(value(args, "-c:v") == "hevc_videotoolbox")
        #expect(value(args, "-profile:v") == "main10")
        #expect(value(args, "-vf") == "setfield=prog,format=p010le")
        #expect(value(args, "-c:a:0") == "eac3")
        #expect(value(args, "-b:a:0") == "640k")
        #expect(value(args, "-ac:a:0") == "6")
        #expect(value(args, "-c:a:1") == "copy")
        #expect(value(args, "-disposition:a:0") == "default")
        #expect(value(args, "-disposition:a:1") == "0")
        #expect(value(args, "-disposition:v:0") == "default")
        #expect(value(args, "-metadata") == "title=Sample (2020)")
        #expect(!args.contains("-aspect"))
        #expect(!args.contains("-color_trc"))
    }

    @Test func dvdDeinterlacesAndKeepsAspect() throws {
        let args = FFmpegArguments.encode(plan: try plan("ffprobe-dvd.json", kind: .dvd, lang: "de"), input: "i", output: "o", title: nil)
        #expect(value(args, "-vf") == "bwdif=mode=send_frame:parity=auto:deint=all,setfield=prog,format=p010le")
        #expect(value(args, "-aspect") == "16:9")
        #expect(value(args, "-c:a:0") == "copy")
        #expect(!args.contains("-metadata"))
        #expect(!args.contains("-s") && !args.contains("scale"))
    }

    @Test func telecineChain() throws {
        let args = FFmpegArguments.encode(plan: try plan("ffprobe-dvd.json", kind: .dvd, scan: .telecined), input: "i", output: "o", title: nil)
        #expect(value(args, "-vf") == "fieldmatch=order=auto:combmatch=full,bwdif=mode=send_frame:deint=interlaced,decimate,setfield=prog,format=p010le")
    }

    @Test func hdrEncodeTagsColour() throws {
        let args = FFmpegArguments.encode(plan: try plan("ffprobe-uhd-dv-handmade.json", kind: .uhd), input: "i", output: "o", title: nil)
        #expect(value(args, "-color_trc") == "smpte2084")
        #expect(value(args, "-color_primaries") == "bt2020")
        #expect(!args.contains("-bsf:v"))   // VideoToolbox writes no RPU
    }

    @Test func remuxStripsDolbyVision() throws {
        var p = PlanningPreferences()
        p.videoMode = .remux
        let args = FFmpegArguments.encode(plan: try plan("ffprobe-uhd-dv-handmade.json", kind: .uhd, prefs: p), input: "i", output: "o", title: nil)
        #expect(value(args, "-c:v") == "copy")
        #expect(value(args, "-bsf:v") == "dovi_rpu=strip=1")
        #expect(!args.contains("-vf"))
    }

    @Test func audioMetadata() throws {
        let args = FFmpegArguments.encode(plan: try plan("ffprobe-bluray.json"), input: "i", output: "o", title: nil)
        let meta = args.indices.filter { args[$0].hasPrefix("-metadata:s:a:") }.map { args[$0 + 1] }
        #expect(meta == ["title=Dolby Digital Plus 5.1", "language=eng", "title=Dolby TrueHD 5.1", "language=eng"])
    }

    @Test func subtitleExtraction() {
        #expect(FFmpegArguments.extractTextSubtitle(input: "i", streamIndex: 6, output: "o.srt").suffix(5) == ["-map", "0:6", "-c:s", "srt", "o.srt"])
        #expect(FFmpegArguments.extractImageSubtitle(input: "i", streamIndex: 3, output: "o.mks").suffix(5) == ["-c:s", "copy", "-f", "matroska", "o.mks"])
    }
}

@Suite("ScanDetector")
struct ScanDetectorTests {
    // Captured from ffmpeg 9.1 on the synthetic DVD sample.
    let log = """
    [Parsed_idet_0 @ 0x784cc0cd80] Repeated Fields: Neither:     0 Top:     0 Bottom:     0
    [Parsed_idet_0 @ 0x784cc0cd80] Single frame detection: TFF:     0 BFF:     0 Progressive:     0 Undetermined:     0
    [Parsed_idet_0 @ 0x784cc0cd80] Multi frame detection: TFF:     0 BFF:     0 Progressive:     0 Undetermined:     0
    [Parsed_idet_0 @ 0x784cc0d500] Repeated Fields: Neither:   125 Top:     0 Bottom:     0
    [Parsed_idet_0 @ 0x784cc0d500] Single frame detection: TFF:    53 BFF:    29 Progressive:    43 Undetermined:     0
    [Parsed_idet_0 @ 0x784cc0d500] Multi frame detection: TFF:    50 BFF:    29 Progressive:    46 Undetermined:     0
    """

    @Test func parsesLastNonEmptySummary() {
        #expect(ScanDetector.parse(log) == IdetCounts(topFieldFirst: 50, bottomFieldFirst: 29, progressive: 46, undetermined: 0))
    }

    @Test func noSummary() {
        #expect(ScanDetector.parse("nothing here") == nil)
    }

    @Test(arguments: [
        (0, 0, 2900, "30000/1001", ScanType.progressive),
        (1200, 0, 1800, "30000/1001", .telecined),
        (2800, 0, 200, "30000/1001", .interlaced),
        (1200, 0, 1800, "25/1", .interlaced),
        (100, 0, 2900, "25/1", .progressive),
    ] as [(Int, Int, Int, String, ScanType)])
    func classify(tff: Int, bff: Int, prog: Int, rate: String, expected: ScanType) {
        let counts = IdetCounts(topFieldFirst: tff, bottomFieldFirst: bff, progressive: prog, undetermined: 0)
        #expect(ScanDetector.classify(counts, frameRate: Ratio(rate)) == expected)
    }

    @Test func tooFewFrames() {
        #expect(ScanDetector.classify(IdetCounts(topFieldFirst: 5, bottomFieldFirst: 0, progressive: 5, undetermined: 0), frameRate: nil) == nil)
    }
}

@Suite("FFmpegProgress")
struct FFmpegProgressTests {
    @Test func fractions() {
        #expect(FFmpegProgress.fraction(line: "out_time_us=50000000", durationSeconds: 100) == 0.5)
        #expect(FFmpegProgress.fraction(line: "out_time_ms=150000000", durationSeconds: 100) == 1)
        #expect(FFmpegProgress.fraction(line: "progress=end", durationSeconds: nil) == 1)
        #expect(FFmpegProgress.fraction(line: "out_time_us=N/A", durationSeconds: 100) == nil)
        #expect(FFmpegProgress.fraction(line: "speed=13x", durationSeconds: 100) == nil)
    }
}
