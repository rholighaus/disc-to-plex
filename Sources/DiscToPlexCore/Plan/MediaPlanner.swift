import Foundation

/// How the source was measured to be scanned (from ffmpeg's `idet` in the runner).
public enum ScanType: String, Sendable, Equatable {
    case progressive, interlaced, telecined
}

public struct PlanningContext: Sendable, Equatable {
    public var discKind: DiscKind
    /// TMDB's original language for the confirmed film.
    public var originalLanguage: Language
    /// Measured scan type; nil falls back to the container's field order.
    public var scanType: ScanType?

    public init(discKind: DiscKind, originalLanguage: Language, scanType: ScanType? = nil) {
        self.discKind = discKind
        self.originalLanguage = originalLanguage
        self.scanType = scanType
    }
}

public struct PlanningPreferences: Sendable, Equatable {
    public enum VideoMode: String, Sendable, Equatable, Codable { case hevc, remux }

    public var videoMode: VideoMode = .hevc
    /// `-q:v` for HD and 4K.
    public var hevcQuality: Int = 65
    /// `-q:v` for SD (up to 576 lines): the same number gives far more bits per pixel there.
    public var hevcQualitySD: Int = 53

    public func hevcQuality(height: Int) -> Int { height <= 576 ? hevcQualitySD : hevcQuality }
    /// Copy video that is already HEVC (UHD) instead of re-encoding it.
    public var copyHEVCSources = false
    public var keepOriginalAudio = true
    public var eac3BitrateKbps = 640
    public var englishSubtitlesForForeignFilms = true
    public var sdhSubtitlesForEnglishFilms = true
    public var forcedSubtitles = true
    public var useOCR = true
    public var useOpenSubtitles = true

    public init() {}
}

public enum PlanError: Error, Equatable {
    case noVideoStream
}

public enum MediaPlanner {
    public static func plan(_ media: MediaInfo, context: PlanningContext, preferences: PlanningPreferences) throws -> MediaPlan {
        var notes: [String] = []
        let video = try planVideo(media, context: context, preferences: preferences, notes: &notes)
        let (audio, primaryLanguage) = planAudio(media, context: context, preferences: preferences, notes: &notes)
        let subtitles = planSubtitles(media, filmLanguage: primaryLanguage, preferences: preferences, notes: &notes)
        return MediaPlan(video: video, audio: audio, subtitles: subtitles, notes: notes)
    }

    // MARK: - Video

    static func planVideo(_ media: MediaInfo, context: PlanningContext, preferences: PlanningPreferences, notes: inout [String]) throws -> VideoPlan {
        guard let v = media.video.first else { throw PlanError.noVideoStream }

        let action: VideoPlan.Action
        switch preferences.videoMode {
        case .remux:
            action = .copy
            notes.append("Video: remux, \(v.codec) \(v.width)×\(v.height) untouched.")
        case .hevc where preferences.copyHEVCSources && v.codec == "hevc":
            action = .copy
            notes.append("Video: source is already HEVC; copied.")
        case .hevc:
            let quality = preferences.hevcQuality(height: v.height)
            action = .encodeHEVC(quality: quality)
            notes.append("Video: HEVC Main 10 (VideoToolbox, q \(quality)) at native \(v.width)×\(v.height).")
        }

        var deinterlace = VideoPlan.Deinterlace.none
        if case .encodeHEVC = action {
            switch context.scanType ?? (v.fieldOrder == .interlaced ? .interlaced : .progressive) {
            case .progressive: break
            case .interlaced: deinterlace = .deinterlace
            case .telecined: deinterlace = .inverseTelecine
            }
            if deinterlace != .none { notes.append("Video: \(deinterlace.rawValue) (source measured \(context.scanType?.rawValue ?? "interlaced by field order")).") }
        }

        var range = v.dynamicRange
        var strip = false
        if case .dolbyVision(let profile, let compatible) = v.dynamicRange {
            if compatible {
                strip = true
                range = .hdr10
                notes.append("Video: Dolby Vision profile \(profile) removed; HDR10 base layer kept.")
            } else {
                notes.append("Video: Dolby Vision profile \(profile) has no HDR10 base layer; left as is. Check playback.")
            }
        }

        let aspect = v.isAnamorphic ? v.displayAspectRatio : nil
        if let aspect { notes.append("Video: anamorphic, display aspect \(aspect) kept; no scaling.") }

        return VideoPlan(sourceIndex: v.index, action: action, deinterlace: deinterlace,
                         dynamicRange: range, stripDolbyVision: strip, displayAspectRatio: aspect)
    }

    // MARK: - Audio

    static func planAudio(_ media: MediaInfo, context: PlanningContext, preferences: PlanningPreferences,
                          notes: inout [String]) -> ([AudioPlan], Language) {
        let main = media.audio.filter { !$0.isCommentary }
        let pool = main.isEmpty ? media.audio : main
        guard !pool.isEmpty else {
            notes.append("Audio: none in source.")
            return ([], context.originalLanguage)
        }

        let language: Language
        if context.originalLanguage.isKnown, pool.contains(where: { $0.language == context.originalLanguage }) {
            language = context.originalLanguage
        } else {
            language = (pool.first(where: \.isDefault) ?? pool[0]).language
        }
        let sameLanguage = pool.filter { $0.language == language }
        let best = (sameLanguage.isEmpty ? pool : sameLanguage).max(by: { rank($0) < rank($1) })!

        let originalTitle = "\(best.codec.displayName) \(channelLabel(best.channels))"
        if best.codec.isDolbyDigital {
            notes.append("Audio: \(originalTitle) (\(language)) copied as the only track.")
            return ([AudioPlan(sourceIndex: best.index, action: .copy, language: language, isDefault: true, title: originalTitle)], language)
        }

        let channels = max(1, min(best.channels, 6))
        let bitrate = eac3Bitrate(channels: channels, fullBitrate: preferences.eac3BitrateKbps)
        var plans = [AudioPlan(
            sourceIndex: best.index,
            action: .encodeEAC3(bitrateKbps: bitrate, channels: channels),
            language: language, isDefault: true,
            title: "Dolby Digital Plus \(channelLabel(channels))"
        )]
        notes.append("Audio: EAC3 \(channelLabel(channels)) \(bitrate) kb/s from \(originalTitle) (\(language)), default.")
        if preferences.keepOriginalAudio {
            plans.append(AudioPlan(sourceIndex: best.index, action: .copy, language: language, isDefault: false, title: originalTitle))
            notes.append("Audio: original \(originalTitle) kept as second track.")
        }
        let dropped = media.audio.count - 1
        if dropped > 0 { notes.append("Audio: \(dropped) other track(s) dropped (dubs, commentary, compatibility).") }
        return (plans, language)
    }

    /// Higher is better: lossless, then more channels, then codec quality, then default flag, then earlier.
    static func rank(_ a: AudioStream) -> (Int, Int, Int, Int, Int) {
        let quality: Int
        switch a.codec {
        case .truehd, .dtsHDMasterAudio: quality = 9
        case .pcm: quality = 8
        case .flac: quality = 7
        case .eac3: quality = 6
        case .dtsHDHighResolution: quality = 5
        case .dts: quality = 4
        case .ac3: quality = 3
        case .aac: quality = 2
        default: quality = 1
        }
        return (a.codec.isLossless ? 1 : 0, a.channels, quality, a.isDefault ? 1 : 0, -a.index)
    }

    static func eac3Bitrate(channels: Int, fullBitrate: Int) -> Int {
        switch channels {
        case 1: return min(128, fullBitrate)
        case 2: return min(256, fullBitrate)
        case 3...5: return min(448, fullBitrate)
        default: return fullBitrate
        }
    }

    static func channelLabel(_ n: Int) -> String {
        switch n {
        case 1: return "Mono"
        case 2: return "Stereo"
        case 6: return "5.1"
        case 7: return "6.1"
        case 8: return "7.1"
        default: return "\(n)ch"
        }
    }

    // MARK: - Subtitles

    static func planSubtitles(_ media: MediaInfo, filmLanguage: Language, preferences: PlanningPreferences,
                              notes: inout [String]) -> [SubtitleTarget] {
        let english = media.subtitles.filter { $0.language.isEnglish }
        let forced = english.filter { $0.isForced || matches($0.title, #"\bforced\b"#) }
        let full = english.filter { s in !forced.contains(where: { $0.index == s.index }) }

        var sdh = full.filter { $0.isHearingImpaired || matches($0.title, #"\b(SDH|CC|HOH)\b|hearing"#) }
        var regular = full.filter { s in !sdh.contains(where: { $0.index == s.index }) }
        if sdh.isEmpty, regular.count >= 2 {
            // Two unlabeled English tracks: SDH has more captions; without counts assume
            // the common authoring order (regular first, SDH second).
            let pair = Array(regular.prefix(2))
            let guess: SubtitleStream
            if let a = pair[0].eventCount, let b = pair[1].eventCount, a != b {
                guess = a > b ? pair[0] : pair[1]
            } else {
                guess = pair[1]
            }
            sdh = [guess]
            regular.removeAll { $0.index == guess.index }
            notes.append("Subtitles: English stream \(guess.index) assumed to be SDH (unlabeled).")
        }

        func disc(_ s: SubtitleStream?, _ kind: SubtitleKind, forcedOnly: Bool = false) -> SubtitleSource? {
            guard let s else { return nil }
            if s.codec.isImageBased {
                return preferences.useOCR ? SubtitleSource(origin: .discOCR(streamIndex: s.index, forcedOnly: forcedOnly), produces: kind, language: .english) : nil
            }
            if forcedOnly { return nil }   // text tracks carry no per-caption forced flag
            if case .text = s.codec { return SubtitleSource(origin: .discText(streamIndex: s.index), produces: kind, language: .english) }
            return nil
        }
        func online(hearingImpaired: Bool, _ kind: SubtitleKind) -> SubtitleSource? {
            preferences.useOpenSubtitles
                ? SubtitleSource(origin: .openSubtitles(hearingImpaired: hearingImpaired, foreignPartsOnly: false), produces: kind, language: .english)
                : nil
        }

        var targets: [SubtitleTarget] = []
        let isEnglishFilm = filmLanguage.isEnglish || !filmLanguage.isKnown
        if isEnglishFilm, preferences.sdhSubtitlesForEnglishFilms {
            let sources = [disc(sdh.first, .sdh), online(hearingImpaired: true, .sdh), disc(regular.first, .regular)].compactMap { $0 }
            if !sources.isEmpty { targets.append(SubtitleTarget(wanted: .sdh, sources: sources)) }
        }
        if !isEnglishFilm, preferences.englishSubtitlesForForeignFilms {
            let sources = [disc(regular.first, .regular), online(hearingImpaired: false, .regular), disc(sdh.first, .sdh)].compactMap { $0 }
            if !sources.isEmpty { targets.append(SubtitleTarget(wanted: .regular, sources: sources)) }
        }
        if preferences.forcedSubtitles {
            // A dedicated forced track; else the forced-flagged captions inside a full
            // English image track (Blu-ray often marks them per caption instead).
            let fullImage = (regular + sdh).first { $0.codec.isImageBased }
            let sources = [disc(forced.first, .forced), forced.isEmpty ? disc(fullImage, .forced, forcedOnly: true) : nil].compactMap { $0 }
            if !sources.isEmpty { targets.append(SubtitleTarget(wanted: .forced, sources: sources)) }
        }

        for t in targets {
            notes.append("Subtitles: \(t.wanted.rawValue) ← " + t.sources.map(describe).joined(separator: " → "))
        }
        if targets.isEmpty { notes.append("Subtitles: none wanted or available.") }
        return targets
    }

    static func describe(_ s: SubtitleSource) -> String {
        switch s.origin {
        case .discOCR(let i, let forcedOnly): return "OCR stream \(i)\(forcedOnly ? " forced captions" : "") (\(s.produces.rawValue))"
        case .discText(let i): return "text stream \(i) (\(s.produces.rawValue))"
        case .openSubtitles(let hi, _): return "OpenSubtitles\(hi ? " SDH" : "") (\(s.produces.rawValue))"
        }
    }

    static func matches(_ text: String?, _ pattern: String) -> Bool {
        guard let text else { return false }
        return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
