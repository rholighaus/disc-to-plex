import Foundation
import Testing
@testable import DiscToPlexCore

@Suite("MatroskaReader")
struct MatroskaReaderTests {
    /// Written by `ffmpeg -map 0:4 -c:s copy -f matroska` from the SDH text track of the sample.
    @Test func readsTextTrackBlocks() throws {
        let track = try MatroskaReader.read(fixture("sdh-text-track.mks"))
        #expect(track.codecID == "S_TEXT/UTF8")
        #expect(track.blocks.map(\.time) == [0.5, 2.5, 4.1])
        #expect(track.blocks.map(\.duration) == [1.5, 1.5, 0.7])
        #expect(String(decoding: track.blocks[0].data, as: UTF8.self) == "[DOOR CREAKS]\nHello there.")
    }

    @Test func rejectsNonMatroska() {
        #expect(throws: MatroskaReader.ReadError.notMatroska) { try MatroskaReader.read(Data("hello".utf8)) }
    }

    @Test func rejectsTruncated() throws {
        let data = try fixture("sdh-text-track.mks")
        #expect(throws: MatroskaReader.ReadError.self) { try MatroskaReader.read(data.prefix(60)) }
    }

    @Test func vintSizes() {
        #expect(MatroskaReader.readSize([0x81], 0)?.value == 1)
        #expect(MatroskaReader.readSize([0x40, 0x02], 0)?.value == 2)
        #expect(MatroskaReader.readSize([0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], 0)?.value == nil)   // unknown size
        #expect(MatroskaReader.readID([0x1A, 0x45, 0xDF, 0xA3], 0)?.id == 0x1A45DFA3)
    }
}

@Suite("PGSDecoder")
struct PGSDecoderTests {
    func segment(_ type: UInt8, _ body: [UInt8]) -> [UInt8] { [type, UInt8(body.count >> 8), UInt8(body.count & 0xFF)] + body }

    /// One 4×2 object: row 0 = four palette-1 pixels, row 1 = one palette-1 pixel then two transparent.
    func showSet(forced: Bool) -> Data {
        let pcs: [UInt8] = [0x07, 0x80, 0x04, 0x38, 0x10, 0x00, 0x01, 0x80, 0x00, 0x00, 0x01,
                            0x00, 0x00, 0x00, forced ? 0x40 : 0x00, 0x00, 0x64, 0x03, 0xE8]
        let pds: [UInt8] = [0x00, 0x00, 0x01, 235, 128, 128, 255]
        let rle: [UInt8] = [0x00, 0x84, 0x01, 0x00, 0x00, 0x01, 0x00, 0x02, 0x00, 0x00]
        let length = rle.count + 4
        let ods: [UInt8] = [0x00, 0x00, 0x00, 0xC0, UInt8(length >> 16), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF),
                            0x00, 0x04, 0x00, 0x02] + rle
        return Data(segment(0x16, pcs) + segment(0x14, pds) + segment(0x15, ods) + segment(0x80, []))
    }

    func clearSet() -> Data {
        let pcs: [UInt8] = [0x07, 0x80, 0x04, 0x38, 0x10, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00]
        return Data(segment(0x16, pcs) + segment(0x80, []))
    }

    @Test func decodesCaptionWithTiming() throws {
        let captions = try PGSDecoder.decode([.init(time: 1.0, data: showSet(forced: false)), .init(time: 2.5, data: clearSet())])
        #expect(captions.count == 1)
        let c = try #require(captions.first)
        #expect(c.start == 1.0 && c.end == 2.5)
        #expect(!c.isForced)
        #expect(c.bitmap.width == 4 && c.bitmap.height == 2)
        #expect((0..<4).allSatisfy { c.bitmap[$0, 0] == (235, 255) })
        #expect(c.bitmap[0, 1] == (235, 255))
        #expect(c.bitmap[1, 1].alpha == 0)
    }

    @Test func forcedFlag() throws {
        let captions = try PGSDecoder.decode([.init(time: 0, data: showSet(forced: true)), .init(time: 1, data: clearSet())])
        #expect(captions.first?.isForced == true)
    }

    @Test func unclearedLastCaptionGetsDefaultLength() throws {
        let captions = try PGSDecoder.decode([.init(time: 10, data: showSet(forced: false))])
        #expect(captions.first?.end == 10 + PGSDecoder.lastCaptionSeconds)
    }

    @Test func malformedSegmentThrows() {
        #expect(throws: SubtitleDecodeError.self) {
            try PGSDecoder.decode([.init(time: 0, data: Data([0x16, 0x00, 0xFF, 0x01]))])
        }
    }

    @Test func supSplitting() throws {
        // Wrap each segment of the show set in a "PG" header with PTS 90000 (1 s).
        var sup = Data()
        var rest = [UInt8](showSet(forced: false))[...]
        while rest.count >= 3 {
            let size = Int(rest[rest.startIndex + 1]) << 8 | Int(rest[rest.startIndex + 2])
            let seg = rest.prefix(3 + size)
            sup += [0x50, 0x47, 0x00, 0x01, 0x5F, 0x90, 0, 0, 0, 0] + seg
            rest = rest.dropFirst(3 + size)
        }
        let packets = try PGSDecoder.packets(fromSup: sup)
        #expect(packets.count == 1)
        #expect(packets[0].time == 1.0)
        #expect(packets[0].data == showSet(forced: false))
    }
}

@Suite("VobSubDecoder")
struct VobSubDecoderTests {
    let palette = VobSubDecoder.palette(fromCodecPrivate: Data("""
    size: 720x480
    palette: 000000, ffffff, 808080, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000
    """.utf8))

    /// 4×2 area; field 1 (row 0) = 4 pixels of value 1, field 2 (row 1) = 4 pixels of value 2.
    /// Shown immediately, hidden after 90 ticks of 1024/90000 s.
    func spu(forced: Bool) -> Data {
        let seq1: [UInt8] = [0x00, 0x00, 0x00, 30, forced ? 0x00 : 0x01,
                             0x03, 0x32, 0x10, 0x04, 0xFF, 0xF0,
                             0x05, 0x00, 0x00, 0x03, 0x00, 0x00, 0x01,
                             0x06, 0x00, 0x04, 0x00, 0x05, 0xFF]
        let seq2: [UInt8] = [0x00, 0x5A, 0x00, 30, 0x02, 0xFF]
        let body: [UInt8] = [0x11, 0x12] + seq1 + seq2
        let total = body.count + 4
        return Data([UInt8(total >> 8), UInt8(total & 0xFF), 0x00, 0x06] + body)
    }

    @Test func paletteFromCodecPrivate() {
        #expect(palette[0] == 0 && palette[1] == 255 && palette[2] == 128)
    }

    @Test func decodesInterlacedFieldsAndTiming() throws {
        let captions = try VobSubDecoder.decode([.init(time: 3, data: spu(forced: false))], palette: palette)
        let c = try #require(captions.first)
        #expect(c.start == 3)
        #expect(abs(c.end - (3 + 90 * 1024 / 90_000.0)) < 0.0001)
        #expect(c.bitmap.width == 4 && c.bitmap.height == 2)
        #expect((0..<4).allSatisfy { c.bitmap[$0, 0] == (255, 255) })
        #expect((0..<4).allSatisfy { c.bitmap[$0, 1] == (128, 255) })
        #expect(!c.isForced)
    }

    @Test func forcedStart() throws {
        #expect(try VobSubDecoder.decode([.init(time: 0, data: spu(forced: true))], palette: palette).first?.isForced == true)
    }

    @Test func missingPaletteFallsBack() {
        #expect(VobSubDecoder.palette(fromCodecPrivate: nil).count == 16)
    }
}

@Suite("SRT")
struct SRTTests {
    @Test func writesStandardSubRip() {
        let srt = SRTWriter.write([SubtitleCue(start: 3661.5, end: 3663, text: "Hello\nthere")])
        #expect(srt == "1\n01:01:01,500 --> 01:01:03,000\nHello\nthere\n")
    }

    @Test func sortsMergesTrimsAndDropsEmpty() {
        let srt = SRTWriter.write([
            SubtitleCue(start: 5, end: 6, text: "Second"),
            SubtitleCue(start: 1, end: 2, text: "First"),
            SubtitleCue(start: 2.1, end: 3, text: "First"),      // same text, adjacent → merged
            SubtitleCue(start: 4, end: 5.5, text: "Overlap"),    // trimmed to 5.0
            SubtitleCue(start: 7, end: 8, text: "   "),          // empty → dropped
        ])
        let cues = SRTParser.parse(srt)
        #expect(cues.map(\.text) == ["First", "Overlap", "Second"])
        #expect(cues[0].end == 3)
        #expect(cues[1].end == 5)
    }

    @Test func shortCuesStretched() {
        let cues = SRTParser.parse(SRTWriter.write([SubtitleCue(start: 1, end: 1.1, text: "Hi")]))
        #expect(cues[0].end == 1.7)
    }

    @Test func parsesCRLFAndBOM() {
        let cues = SRTParser.parse("\u{FEFF}1\r\n00:00:01,000 --> 00:00:02,500\r\nHi\r\n\r\n2\r\n00:00:03,000 --> 00:00:04,000\r\nBye\r\n")
        #expect(cues == [SubtitleCue(start: 1, end: 2.5, text: "Hi"), SubtitleCue(start: 3, end: 4, text: "Bye")])
    }
}

@Suite("OCRCleanup")
struct OCRCleanupTests {
    @Test(arguments: [
        // Misreads seen in the Phase 0 spike.
        ("¿ Somewhere over the rainbow s", "♪ Somewhere over the rainbow ♪"),
        ("/ Somewhere over the rainbow s", "♪ Somewhere over the rainbow ♪"),
        ("| think so.", "I think so."),
        ("|'m here.", "I'm here."),
        ("l'm here and l'll stay.", "I'm here and I'll stay."),
        ("It's fine.", "It's fine."),
        ("Jobs and s", "Jobs and s"),                       // one-ended: untouched
        ("He said \u{201C}hi\u{201D}", "He said \"hi\""),
        ("  too   many   spaces ", "too many spaces"),
        ("plain text", "plain text"),
    ])
    func fixes(input: String, expected: String) {
        #expect(OCRCleanup.clean(input) == expected)
    }

    @Test func multiLine() {
        #expect(OCRCleanup.clean("- Hi.\n\n- | know.") == "- Hi.\n- I know.")
    }
}
