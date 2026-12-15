import Foundation
import Testing
@testable import DiscToPlexCore

@Suite("MediaPlanner")
struct MediaPlannerTests {
    let prefs = PlanningPreferences()
    let hd = VideoStream(index: 0, codec: "h264", width: 1920, height: 1080)

    func media(video: VideoStream? = nil, audio: [AudioStream] = [], subs: [SubtitleStream] = []) -> MediaInfo {
        MediaInfo(durationSeconds: 7200, video: [video ?? hd], audio: audio, subtitles: subs)
    }

    func ctx(_ lang: String = "en", kind: DiscKind = .bluray, scan: ScanType? = nil) -> PlanningContext {
        PlanningContext(discKind: kind, originalLanguage: Language(lang), scanType: scan)
    }

    // MARK: Audio

    @Test func blurayFixture_truehdBecomesEAC3PlusOriginal() throws {
        let info = try FFProbeParser.parse(fixture("ffprobe-bluray.json"))
        let plan = try MediaPlanner.plan(info, context: ctx(), preferences: prefs)
        #expect(plan.audio.count == 2)
        #expect(plan.audio[0] == AudioPlan(sourceIndex: 1, action: .encodeEAC3(bitrateKbps: 640, channels: 6),
                                           language: .english, isDefault: true, title: "Dolby Digital Plus 5.1"))
        #expect(plan.audio[1].sourceIndex == 1)
        #expect(plan.audio[1].action == .copy)
        #expect(!plan.audio[1].isDefault)
    }

    @Test func dvdFixture_ac3KeptAlone() throws {
        let info = try FFProbeParser.parse(fixture("ffprobe-dvd.json"))
        let plan = try MediaPlanner.plan(info, context: ctx("de", kind: .dvd), preferences: prefs)
        #expect(plan.audio == [AudioPlan(sourceIndex: 1, action: .copy, language: Language("deu"), isDefault: true, title: "Dolby Digital 5.1")])
    }

    @Test func lossyDTSBecomesEAC3PlusOriginal() throws {
        let plan = try MediaPlanner.plan(media(audio: [AudioStream(index: 1, codec: .dts, channels: 6, language: .english, isDefault: true)]),
                                         context: ctx(), preferences: prefs)
        #expect(plan.audio.map(\.action) == [.encodeEAC3(bitrateKbps: 640, channels: 6), .copy])
    }

    @Test func keepOriginalOff() throws {
        var p = prefs
        p.keepOriginalAudio = false
        let plan = try MediaPlanner.plan(media(audio: [AudioStream(index: 1, codec: .truehd, channels: 8, language: .english)]),
                                         context: ctx(), preferences: p)
        #expect(plan.audio.count == 1)
    }

    @Test func eac3SourceKeptAlone() throws {
        let plan = try MediaPlanner.plan(media(audio: [AudioStream(index: 1, codec: .eac3, channels: 6, language: .english)]),
                                         context: ctx(), preferences: prefs)
        #expect(plan.audio.map(\.action) == [.copy])
    }

    @Test func originalLanguageBeatsDefaultDub() throws {
        // German disc of a French film: German dub is default, French original present.
        let audio = [
            AudioStream(index: 1, codec: .dtsHDMasterAudio, channels: 6, language: Language("ger"), isDefault: true),
            AudioStream(index: 2, codec: .dts, channels: 6, language: Language("fre")),
        ]
        let plan = try MediaPlanner.plan(media(audio: audio), context: ctx("fr"), preferences: prefs)
        #expect(plan.audio.allSatisfy { $0.sourceIndex == 2 })
        #expect(plan.audio[0].language.code == "fra")
    }

    @Test func losslessPreferredOverCompatibilityTrack() throws {
        let audio = [
            AudioStream(index: 1, codec: .ac3, channels: 6, language: .english, isDefault: true),
            AudioStream(index: 2, codec: .truehd, channels: 8, language: .english),
        ]
        let plan = try MediaPlanner.plan(media(audio: audio), context: ctx(), preferences: prefs)
        #expect(plan.audio.map(\.sourceIndex) == [2, 2])
    }

    @Test func commentaryNeverChosen() throws {
        let audio = [
            AudioStream(index: 1, codec: .truehd, channels: 8, language: .english, title: "Commentary", isCommentary: true),
            AudioStream(index: 2, codec: .ac3, channels: 6, language: .english),
        ]
        let plan = try MediaPlanner.plan(media(audio: audio), context: ctx(), preferences: prefs)
        #expect(plan.audio.map(\.sourceIndex) == [2])
    }

    @Test func stereoSourceStaysStereo() throws {
        let plan = try MediaPlanner.plan(media(audio: [AudioStream(index: 1, codec: .pcm, channels: 2, language: .english)]),
                                         context: ctx(), preferences: prefs)
        #expect(plan.audio[0].action == .encodeEAC3(bitrateKbps: 256, channels: 2))
        #expect(plan.audio[0].title == "Dolby Digital Plus Stereo")
    }

    // MARK: Video

    @Test func defaultEncodesHEVCAtNativeSize() throws {
        let plan = try MediaPlanner.plan(media(), context: ctx(), preferences: prefs)
        #expect(plan.video.action == .encodeHEVC(quality: 65))
        #expect(plan.video.deinterlace == .none)
        #expect(plan.video.displayAspectRatio == nil)
    }

    @Test(arguments: [(720, 576, 53), (720, 480, 53), (1280, 720, 65), (1920, 1080, 65), (3840, 2160, 65)])
    func dvdsGetTheirOwnQuality(width: Int, height: Int, quality: Int) throws {
        let video = VideoStream(index: 0, codec: "mpeg2video", width: width, height: height)
        let plan = try MediaPlanner.plan(media(video: video), context: ctx(), preferences: prefs)
        #expect(plan.video.action == .encodeHEVC(quality: quality))
    }

    @Test func remuxCopiesAndNeverDeinterlaces() throws {
        var p = prefs
        p.videoMode = .remux
        let plan = try MediaPlanner.plan(try FFProbeParser.parse(fixture("ffprobe-dvd.json")), context: ctx(kind: .dvd), preferences: p)
        #expect(plan.video.action == .copy)
        #expect(plan.video.deinterlace == .none)
    }

    @Test func dvdAnamorphicInterlaced() throws {
        let plan = try MediaPlanner.plan(try FFProbeParser.parse(fixture("ffprobe-dvd.json")), context: ctx("de", kind: .dvd), preferences: prefs)
        #expect(plan.video.deinterlace == .deinterlace)       // field order says interlaced
        #expect(plan.video.displayAspectRatio == Ratio("16:9"))
    }

    @Test(arguments: [(ScanType.progressive, VideoPlan.Deinterlace.none), (.interlaced, .deinterlace), (.telecined, .inverseTelecine)])
    func measuredScanTypeWins(scan: ScanType, expected: VideoPlan.Deinterlace) throws {
        let interlaced = VideoStream(index: 0, codec: "mpeg2video", width: 720, height: 480, fieldOrder: .interlaced)
        let plan = try MediaPlanner.plan(media(video: interlaced), context: ctx(kind: .dvd, scan: scan), preferences: prefs)
        #expect(plan.video.deinterlace == expected)
    }

    @Test func dolbyVisionStrippedToHDR10() throws {
        let plan = try MediaPlanner.plan(try FFProbeParser.parse(fixture("ffprobe-uhd-dv-handmade.json")), context: ctx(kind: .uhd), preferences: prefs)
        #expect(plan.video.stripDolbyVision)
        #expect(plan.video.dynamicRange == .hdr10)
    }

    @Test func copyHEVCSourcesOption() throws {
        var p = prefs
        p.copyHEVCSources = true
        let plan = try MediaPlanner.plan(try FFProbeParser.parse(fixture("ffprobe-uhd-dv-handmade.json")), context: ctx(kind: .uhd), preferences: p)
        #expect(plan.video.action == .copy)
        #expect(plan.video.stripDolbyVision)
    }

    @Test func noVideoThrows() {
        #expect(throws: PlanError.noVideoStream) {
            try MediaPlanner.plan(MediaInfo(durationSeconds: 1, video: [], audio: [], subtitles: []), context: ctx(), preferences: prefs)
        }
    }

    // MARK: Subtitles

    let engAudio = [AudioStream(index: 1, codec: .ac3, channels: 6, language: .english)]
    let freAudio = [AudioStream(index: 1, codec: .ac3, channels: 6, language: Language("fra"))]

    @Test func englishFilmGetsSDHAndForced() throws {
        let info = try FFProbeParser.parse(fixture("ffprobe-bluray.json"))
        let plan = try MediaPlanner.plan(info, context: ctx(), preferences: prefs)
        #expect(plan.subtitles.map(\.wanted) == [.sdh, .forced])
        #expect(plan.subtitles[0].sources.first == SubtitleSource(origin: .discText(streamIndex: 6), produces: .sdh, language: .english))
        #expect(plan.subtitles[0].sources.last == SubtitleSource(origin: .discText(streamIndex: 5), produces: .regular, language: .english))
        #expect(plan.subtitles[1].sources == [SubtitleSource(origin: .discText(streamIndex: 7), produces: .forced, language: .english)])
    }

    @Test func foreignFilmGetsRegularEnglish() throws {
        let subs = [
            SubtitleStream(index: 2, codec: .pgs, language: .english),
            SubtitleStream(index: 3, codec: .pgs, language: .english, title: "English SDH"),
        ]
        let plan = try MediaPlanner.plan(media(audio: freAudio, subs: subs), context: ctx("fr"), preferences: prefs)
        #expect(plan.subtitles.map(\.wanted) == [.regular, .forced])   // forced from flagged captions in stream 2
        #expect(plan.subtitles[0].sources.map(\.origin) == [
            .discOCR(streamIndex: 2, forcedOnly: false),
            .openSubtitles(hearingImpaired: false, foreignPartsOnly: false),
            .discOCR(streamIndex: 3, forcedOnly: false),
        ])
    }

    @Test func unlabeledPairUsesEventCount() throws {
        let info = try FFProbeParser.parse(fixture("ffprobe-uhd-dv-handmade.json"))
        let plan = try MediaPlanner.plan(info, context: ctx(kind: .uhd), preferences: prefs)
        // Streams 3 (1650 events) and 4 (2240 events): 4 is SDH.
        #expect(plan.subtitles[0].sources.first?.origin == .discOCR(streamIndex: 4, forcedOnly: false))
        #expect(plan.subtitles.last?.wanted == .forced)
        #expect(plan.subtitles.last?.sources.first?.origin == .discOCR(streamIndex: 5, forcedOnly: false))
    }

    @Test func unlabeledPairWithoutCountsTakesSecondAsSDH() throws {
        let subs = [SubtitleStream(index: 2, codec: .pgs, language: .english), SubtitleStream(index: 3, codec: .pgs, language: .english)]
        let plan = try MediaPlanner.plan(media(audio: engAudio, subs: subs), context: ctx(), preferences: prefs)
        #expect(plan.subtitles[0].sources.first?.origin == .discOCR(streamIndex: 3, forcedOnly: false))
    }

    @Test func forcedFromFlaggedCaptionsWhenNoForcedTrack() throws {
        let subs = [SubtitleStream(index: 2, codec: .pgs, language: .english), SubtitleStream(index: 3, codec: .pgs, language: .english, title: "SDH")]
        let plan = try MediaPlanner.plan(media(audio: engAudio, subs: subs), context: ctx(), preferences: prefs)
        #expect(plan.subtitles.last == SubtitleTarget(wanted: .forced, sources: [
            SubtitleSource(origin: .discOCR(streamIndex: 2, forcedOnly: true), produces: .forced, language: .english),
        ]))
    }

    @Test func textTracksGiveNoForcedOnlySource() throws {
        let subs = [SubtitleStream(index: 2, codec: .text("subrip"), language: .english)]
        var p = prefs
        p.useOpenSubtitles = false
        let plan = try MediaPlanner.plan(media(audio: engAudio, subs: subs), context: ctx(), preferences: p)
        #expect(plan.subtitles.map(\.wanted) == [.sdh])
    }

    @Test func noDiscSubsFallsBackToOpenSubtitles() throws {
        let plan = try MediaPlanner.plan(media(audio: engAudio), context: ctx(), preferences: prefs)
        #expect(plan.subtitles == [SubtitleTarget(wanted: .sdh, sources: [
            SubtitleSource(origin: .openSubtitles(hearingImpaired: true, foreignPartsOnly: false), produces: .sdh, language: .english),
        ])])
    }

    @Test func nothingWhenAllSourcesDisabled() throws {
        var p = prefs
        p.useOCR = false
        p.useOpenSubtitles = false
        let subs = [SubtitleStream(index: 2, codec: .pgs, language: .english)]
        let plan = try MediaPlanner.plan(media(audio: engAudio, subs: subs), context: ctx(), preferences: p)
        #expect(plan.subtitles.isEmpty)
    }

    @Test func nonEnglishSubtitlesIgnored() throws {
        let subs = [SubtitleStream(index: 2, codec: .pgs, language: Language("ger"), isForced: true)]
        var p = prefs
        p.useOpenSubtitles = false
        let plan = try MediaPlanner.plan(media(audio: engAudio, subs: subs), context: ctx(), preferences: p)
        #expect(plan.subtitles.isEmpty)
    }

    @Test func filmLanguageComesFromChosenAudio() throws {
        // TMDB says English, but the disc only has French audio: treat as foreign.
        let subs = [SubtitleStream(index: 2, codec: .pgs, language: .english)]
        let plan = try MediaPlanner.plan(media(audio: freAudio, subs: subs), context: ctx("en"), preferences: prefs)
        #expect(plan.subtitles.first?.wanted == .regular)
    }

    @Test func notesExplainEveryDecision() throws {
        let plan = try MediaPlanner.plan(try FFProbeParser.parse(fixture("ffprobe-bluray.json")), context: ctx(), preferences: prefs)
        #expect(plan.notes.contains { $0.hasPrefix("Video:") })
        #expect(plan.notes.contains { $0.hasPrefix("Audio:") })
        #expect(plan.notes.contains { $0.hasPrefix("Subtitles:") })
    }
}
