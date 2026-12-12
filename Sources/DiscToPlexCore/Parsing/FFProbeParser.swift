import Foundation

/// Parses `ffprobe -v error -print_format json -show_format -show_streams <file>`.
public enum FFProbeParser {
    public enum ParseError: Error, Equatable {
        case invalidJSON(String)
    }

    public static func parse(_ data: Data) throws -> MediaInfo {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let output: Output
        do {
            output = try decoder.decode(Output.self, from: data)
        } catch {
            throw ParseError.invalidJSON(String(describing: error))
        }

        var video: [VideoStream] = []
        var audio: [AudioStream] = []
        var subtitles: [SubtitleStream] = []

        for s in output.streams {
            let tags = Tags(s.tags ?? [:])
            let disposition = s.disposition ?? [:]
            func flag(_ key: String) -> Bool { (disposition[key] ?? 0) != 0 }

            switch s.codecType {
            case "video":
                // Cover art and similar attachments show up as video streams.
                if flag("attached_pic") { continue }
                video.append(VideoStream(
                    index: s.index,
                    codec: s.codecName ?? "unknown",
                    width: s.width ?? 0,
                    height: s.height ?? 0,
                    sampleAspectRatio: Ratio(s.sampleAspectRatio),
                    displayAspectRatio: Ratio(s.displayAspectRatio),
                    fieldOrder: fieldOrder(s.fieldOrder),
                    frameRate: Ratio(s.rFrameRate),
                    bitDepth: bitDepth(pixFmt: s.pixFmt, raw: s.bitsPerRawSample),
                    dynamicRange: dynamicRange(transfer: s.colorTransfer, sideData: s.sideDataList ?? [])
                ))
            case "audio":
                let title = tags["title"]
                audio.append(AudioStream(
                    index: s.index,
                    codec: audioCodec(name: s.codecName, profile: s.profile),
                    channels: s.channels ?? 0,
                    language: Language(tags["language"]),
                    title: title,
                    isDefault: flag("default"),
                    isCommentary: flag("comment") || (title?.localizedCaseInsensitiveContains("commentary") ?? false)
                ))
            case "subtitle":
                subtitles.append(SubtitleStream(
                    index: s.index,
                    codec: subtitleCodec(s.codecName),
                    language: Language(tags["language"]),
                    title: tags["title"],
                    isForced: flag("forced"),
                    isHearingImpaired: flag("hearing_impaired"),
                    isDefault: flag("default"),
                    eventCount: tags.prefixed("number_of_frames").flatMap { Int($0) }
                ))
            default:
                continue
            }
        }

        return MediaInfo(
            durationSeconds: output.format?.duration.flatMap(Double.init),
            video: video, audio: audio, subtitles: subtitles
        )
    }

    // MARK: - Mapping

    static func audioCodec(name: String?, profile: String?) -> AudioCodec {
        let name = (name ?? "").lowercased()
        let profile = (profile ?? "").lowercased()
        switch name {
        case "ac3": return .ac3
        case "eac3": return .eac3
        case "truehd", "mlp": return .truehd
        case "dts", "dca":
            if profile.contains("ma") || profile.contains("dts:x") { return .dtsHDMasterAudio }
            if profile.contains("hra") || profile.contains("hd hr") { return .dtsHDHighResolution }
            return .dts
        case "flac": return .flac
        case "aac": return .aac
        case "mp2": return .mp2
        default:
            if name.hasPrefix("pcm_") { return .pcm }
            return .other(name.isEmpty ? "unknown" : name)
        }
    }

    static func subtitleCodec(_ name: String?) -> SubtitleCodec {
        switch (name ?? "").lowercased() {
        case "hdmv_pgs_subtitle": return .pgs
        case "dvd_subtitle": return .vobsub
        case "subrip", "srt", "ass", "ssa", "mov_text", "webvtt", "text": return .text(name!.lowercased())
        case let other: return .other(other.isEmpty ? "unknown" : other)
        }
    }

    static func fieldOrder(_ value: String?) -> FieldOrder {
        switch value {
        case "progressive": return .progressive
        case "tt", "bb", "tb", "bt": return .interlaced
        default: return .unknown
        }
    }

    static func bitDepth(pixFmt: String?, raw: String?) -> Int {
        if let raw, let n = Int(raw), n > 0 { return n }
        guard let pixFmt else { return 8 }
        if pixFmt.contains("p10") { return 10 }
        if pixFmt.contains("p12") { return 12 }
        return 8
    }

    static func dynamicRange(transfer: String?, sideData: [SideData]) -> DynamicRange {
        if let dovi = sideData.first(where: { $0.sideDataType?.localizedCaseInsensitiveContains("DOVI configuration") == true }) {
            let profile = dovi.dvProfile ?? 0
            // bl_signal_compatibility_id 1 = HDR10 base layer; profile 7 is always HDR10-based on UHD discs.
            let compatible = profile == 7 || dovi.dvBlSignalCompatibilityId == 1
            return .dolbyVision(profile: profile, hdr10Compatible: compatible)
        }
        switch transfer {
        case "smpte2084": return .hdr10
        case "arib-std-b67": return .hlg
        default: return .sdr
        }
    }

    // MARK: - JSON shape

    struct Output: Decodable {
        var streams: [Stream]
        var format: Format?
    }

    struct Format: Decodable {
        var duration: String?
    }

    struct Stream: Decodable {
        var index: Int
        var codecType: String?
        var codecName: String?
        var profile: String?
        var width: Int?
        var height: Int?
        var sampleAspectRatio: String?
        var displayAspectRatio: String?
        var fieldOrder: String?
        var rFrameRate: String?
        var pixFmt: String?
        var bitsPerRawSample: String?
        var colorTransfer: String?
        var channels: Int?
        var tags: [String: String]?
        var disposition: [String: Int]?
        var sideDataList: [SideData]?
    }

    struct SideData: Decodable {
        var sideDataType: String?
        var dvProfile: Int?
        var dvBlSignalCompatibilityId: Int?
    }

    /// Case-insensitive tag lookup (MKV tags may be "language", "LANGUAGE", "NUMBER_OF_FRAMES-eng").
    struct Tags {
        let storage: [String: String]
        init(_ raw: [String: String]) {
            storage = Dictionary(raw.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        }
        subscript(_ key: String) -> String? { storage[key] }
        func prefixed(_ prefix: String) -> String? {
            storage[prefix] ?? storage.first(where: { $0.key.hasPrefix(prefix + "-") })?.value
        }
    }
}
