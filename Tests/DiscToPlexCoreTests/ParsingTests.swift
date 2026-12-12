import Foundation
import Testing
@testable import DiscToPlexCore

func fixture(_ name: String) throws -> Data {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

@Suite("Language")
struct LanguageTests {
    @Test(arguments: [
        ("eng", "eng"), ("en", "eng"), ("EN", "eng"), ("en-GB", "eng"),
        ("ger", "deu"), ("deu", "deu"), ("de", "deu"),
        ("fre", "fra"), ("chi", "zho"), ("cn", "zho"), ("dut", "nld"),
        ("", "und"), ("xx", "und"), ("und", "und"),
    ])
    func normalises(raw: String, expected: String) {
        #expect(Language(raw).code == expected)
    }

    @Test func nilIsUndetermined() {
        #expect(Language(nil) == .undetermined)
        #expect(!Language(nil).isKnown)
    }

    @Test func alpha2ForFileNames() {
        #expect(Language("ger").alpha2 == "de")
        #expect(Language.english.alpha2 == "en")
    }
}

@Suite("FFProbeParser")
struct FFProbeParserTests {
    @Test func blurayLikeSample() throws {
        let info = try FFProbeParser.parse(fixture("ffprobe-bluray.json"))
        #expect(info.video.count == 1)
        #expect(info.video[0].width == 1920)
        #expect(info.video[0].fieldOrder == .progressive)
        #expect(info.video[0].dynamicRange == .sdr)

        #expect(info.audio.map(\.codec) == [.truehd, .ac3, .ac3, .dts])
        #expect(info.audio[0].isDefault)
        #expect(info.audio[2].isCommentary)
        #expect(info.audio[3].language.code == "fra")   // tagged "fre" in the file

        #expect(info.subtitles.count == 3)
        #expect(info.subtitles[1].isHearingImpaired)
        #expect(info.subtitles[1].title == "English SDH")
        #expect(info.subtitles[2].isForced)
        #expect(info.subtitles.allSatisfy { $0.codec == .text("subrip") })
    }

    @Test func dvdLikeSampleIsAnamorphicAndInterlaced() throws {
        let info = try FFProbeParser.parse(fixture("ffprobe-dvd.json"))
        let v = try #require(info.video.first)
        #expect(v.width == 720 && v.height == 576)
        #expect(v.isAnamorphic)
        #expect(v.sampleAspectRatio == Ratio("64:45"))
        #expect(v.displayAspectRatio == Ratio("16:9"))
        #expect(v.fieldOrder == .interlaced)
        #expect(info.audio.first?.codec == .ac3)
        #expect(info.audio.first?.language.code == "deu")
    }

    @Test func hdr10FromVideoToolboxEncode() throws {
        let info = try FFProbeParser.parse(fixture("ffprobe-hdr_vt.json"))
        let v = try #require(info.video.first)
        #expect(v.dynamicRange == .hdr10)
        #expect(v.bitDepth == 10)
    }

    @Test func dolbyVisionProfile7() throws {
        let info = try FFProbeParser.parse(fixture("ffprobe-uhd-dv-handmade.json"))
        #expect(info.video.first?.dynamicRange == .dolbyVision(profile: 7, hdr10Compatible: true))
        #expect(info.audio[1].codec == .dtsHDMasterAudio)
        #expect(info.subtitles.map(\.eventCount) == [1650, 2240, 24])
        #expect(info.subtitles.allSatisfy { $0.codec == .pgs })
        #expect(info.durationSeconds == 8792.54)
    }

    @Test func rejectsGarbage() {
        #expect(throws: FFProbeParser.ParseError.self) {
            try FFProbeParser.parse(Data("not json".utf8))
        }
    }

    @Test(arguments: [
        ("dts", "DTS", AudioCodec.dts),
        ("dts", "DTS-HD MA", .dtsHDMasterAudio),
        ("dts", "DTS-HD HRA", .dtsHDHighResolution),
        ("pcm_bluray", nil, .pcm),
        ("opus", nil, .other("opus")),
    ] as [(String, String?, AudioCodec)])
    func audioCodecMapping(name: String, profile: String?, expected: AudioCodec) {
        #expect(FFProbeParser.audioCodec(name: name, profile: profile) == expected)
    }

    @Test func vobsubMapping() {
        #expect(FFProbeParser.subtitleCodec("dvd_subtitle") == .vobsub)
        #expect(FFProbeParser.subtitleCodec("dvd_subtitle").isImageBased)
    }
}

@Suite("MakeMKVInfoParser")
struct MakeMKVInfoParserTests {
    @Test func parsesDiscAndTitles() throws {
        let text = try #require(String(data: fixture("makemkv-bluray-obfuscated.txt"), encoding: .utf8))
        let disc = MakeMKVInfoParser.parse(text)
        #expect(disc.kind == .bluray)
        #expect(disc.name == "Sample Movie")
        #expect(disc.volumeLabel == "SAMPLE_MOVIE")
        #expect(disc.titles.count == 5)

        let main = disc.titles[0]
        #expect(main.durationSeconds == 2 * 3600 + 74)
        #expect(main.sizeBytes == 32_012_345_678)
        #expect(main.chapterCount == 24)
        #expect(main.sourceFile == "00800.mpls")
        #expect(main.segmentMap == Array(101...130))
        #expect(main.videoSize?.width == 1920)
        #expect(main.audioLanguages.map(\.code) == ["eng", "fra"])
        #expect(!main.hasInterleavedSegments)

        #expect(disc.titles[1].hasInterleavedSegments)
        #expect(disc.titles[4].angle == 2)
    }

    @Test func quotedFieldsMayContainCommas() {
        #expect(MakeMKVInfoParser.splitFields(#"0,2,0,"Hello, World""#) == ["0", "2", "0", "Hello, World"])
    }

    @Test func uhdDetectedFromVideoSize() {
        let text = """
        CINFO:1,6209,"Blu-ray disc"
        TINFO:0,9,0,"1:50:00"
        SINFO:0,0,1,6201,"Video"
        SINFO:0,0,19,0,"3840x2160"
        """
        #expect(MakeMKVInfoParser.parse(text).kind == .uhd)
    }

    @Test func dvdKind() {
        #expect(MakeMKVInfoParser.parse(#"CINFO:1,6206,"DVD disc""#).kind == .dvd)
    }

    @Test(arguments: [("1:39:03", 5943), ("39:03", 2343), ("bad", nil)] as [(String, Int?)])
    func durations(text: String, seconds: Int?) {
        #expect(MakeMKVInfoParser.parseDuration(text) == seconds)
    }
}
