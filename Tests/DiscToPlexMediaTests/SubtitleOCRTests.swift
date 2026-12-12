import DiscToPlexCore
import Foundation
import Testing
@testable import DiscToPlexMedia

@Suite("SubtitleOCR", .serialized)
struct SubtitleOCRTests {
    let captions: [TestPGSWriter.Caption] = [
        .init(start: 0.5, end: 1.5, text: "Where are we going?"),
        .init(start: 1.6, end: 2.4, text: "I'm not sure.\nBut I know the way."),
        .init(start: 2.5, end: 2.9, text: "Où est la gare?", forced: true),
    ]

    @Test func pgsRoundTripThroughVision() throws {
        let sup = TestPGSWriter.sup(captions)
        let decoded = try PGSDecoder.decode(try PGSDecoder.packets(fromSup: sup))
        #expect(decoded.count == 3)
        #expect(decoded.map(\.start) == [0.5, 1.6, 2.5])
        #expect(decoded.map(\.isForced) == [false, false, true])

        let cues = try SubtitleOCR().cues(from: decoded)
        #expect(cues.map(\.text) == ["Where are we going?", "I'm not sure.\nBut I know the way.", "Où est la gare?"])
    }

    @Test func forcedOnly() throws {
        let decoded = try PGSDecoder.decode(try PGSDecoder.packets(fromSup: TestPGSWriter.sup(captions)))
        let cues = try SubtitleOCR().cues(from: decoded, forcedOnly: true)
        #expect(cues.map(\.text) == ["Où est la gare?"])
    }

    @Test func musicNotesAreRestored() throws {
        let decoded = try PGSDecoder.decode(try PGSDecoder.packets(fromSup: TestPGSWriter.sup([
            .init(start: 0, end: 1, text: "♪ Somewhere over the rainbow ♪"),
        ])))
        let text = try SubtitleOCR().cues(from: decoded).first?.text ?? ""
        #expect(text.contains("Somewhere over the rainbow"))
        // Record how Vision did; the cleanup should turn look-alikes into notes.
        #expect(text == "♪ Somewhere over the rainbow ♪", "Vision returned: \(text)")
    }

    /// The .sup goes through ffmpeg's real muxers: into an MKV as PGS, and re-encoded
    /// by ffmpeg's dvdsub encoder as DVD subtitles. Both are extracted with the same
    /// command the pipeline uses, then OCR'd.
    @Test(.enabled(if: toolsAvailable), arguments: ["copy", "dvdsub"])
    func throughFFmpeg(codec: String) async throws {
        let dir = try makeTempDir("ocr-\(codec)")
        let sup = dir.appending(path: "subs.sup")
        try TestPGSWriter.sup(captions).write(to: sup)
        let ffmpeg = try ToolLocator().locate(.ffmpeg)
        let runner = SystemProcessRunner()

        let muxed = dir.appending(path: "film.mkv")
        _ = try await runner.runChecked(ffmpeg, arguments: [
            // -copyts: otherwise ffmpeg shifts the separate .sup input to start at 0.
            "-hide_banner", "-loglevel", "error", "-copyts", "-i", try sample("sample-bluray.mkv"), "-i", sup.path,
            "-map", "0:0", "-map", "1:0", "-c:v", "copy", "-c:s", codec,
            "-metadata:s:s:0", "language=eng", muxed.path,
        ].map { ($0 as? URL)?.path ?? "\($0)" })

        let mks = dir.appending(path: "track.mks")
        _ = try await runner.runChecked(ffmpeg, arguments: FFmpegArguments.extractImageSubtitle(input: muxed.path, streamIndex: 1, output: mks.path))

        let srt = try SubtitleOCR().srt(fromMatroska: try Data(contentsOf: mks))
        let cues = SRTParser.parse(srt)
        #expect(cues.map(\.text) == ["Where are we going?", "I'm not sure.\nBut I know the way.", "Où est la gare?"])
        #expect(abs((cues.first?.start ?? 0) - 0.5) < 0.05, "first cue at \(cues.first?.start ?? -1)")
    }
}
