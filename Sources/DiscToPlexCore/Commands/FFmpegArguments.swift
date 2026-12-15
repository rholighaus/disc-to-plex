import Foundation

/// Builds ffmpeg/ffprobe argument lists. Pure, so every flag is unit-tested.
///
/// Facts these rely on (checked with ffmpeg 9.1, see docs/DECISIONS.md):
/// - `hevc_videotoolbox -profile:v main10` refuses 8-bit input, so frames are always
///   converted with `format=p010le` first.
/// - ffmpeg does not mark the video stream default by itself; we set it.
/// - Anamorphic sample aspect survives encoding; `-aspect` pins the display aspect.
public enum FFmpegArguments {
    public static func probe(input: String) -> [String] {
        ["-v", "error", "-print_format", "json", "-show_format", "-show_streams", input]
    }

    /// Interlace detection over the first `frames` frames (read-only; output goes to null).
    public static func idet(input: String, videoStreamIndex: Int, frames: Int = 3000) -> [String] {
        ["-hide_banner", "-nostdin", "-nostats", "-i", input,
         "-map", "0:\(videoStreamIndex)", "-vf", "idet", "-frames:v", String(frames),
         "-an", "-sn", "-f", "null", "-"]
    }

    /// The main encode/remux. Never overwrites (`-n`); progress goes to stdout.
    public static func encode(plan: MediaPlan, input: String, output: String, title: String?) -> [String] {
        var a = ["-hide_banner", "-nostdin", "-nostats", "-loglevel", "error", "-progress", "pipe:1", "-n",
                 "-i", input,
                 "-map", "0:\(plan.video.sourceIndex)"]
        for audio in plan.audio { a += ["-map", "0:\(audio.sourceIndex)"] }
        a += ["-map_chapters", "0", "-map_metadata", "-1"]

        a += videoArguments(plan.video)

        for (n, audio) in plan.audio.enumerated() {
            switch audio.action {
            case .copy:
                a += ["-c:a:\(n)", "copy"]
            case .encodeEAC3(let kbps, let channels):
                a += ["-c:a:\(n)", "eac3", "-b:a:\(n)", "\(kbps)k", "-ac:a:\(n)", String(channels)]
            }
            a += ["-metadata:s:a:\(n)", "title=\(audio.title)",
                  "-metadata:s:a:\(n)", "language=\(audio.language.code)",
                  "-disposition:a:\(n)", audio.isDefault ? "default" : "0"]
        }

        if let title { a += ["-metadata", "title=\(title)"] }
        a.append(output)
        return a
    }

    static func videoArguments(_ v: VideoPlan) -> [String] {
        var a: [String] = []
        switch v.action {
        case .copy:
            a += ["-c:v", "copy"]
            if v.stripDolbyVision { a += ["-bsf:v", "dovi_rpu=strip=1"] }
        case .encodeHEVC(let quality):
            var filters: [String] = []
            switch v.deinterlace {
            case .none: break
            case .deinterlace: filters.append("bwdif=mode=send_frame:parity=auto:deint=all")
            case .inverseTelecine: filters += ["fieldmatch=order=auto:combmatch=full", "bwdif=mode=send_frame:deint=interlaced", "decimate"]
            }
            // The output is always progressive (deinterlaced, or progressive to begin with).
            // Without setfield the DVD's interlaced flag is carried over; `-field_order` alone
            // doesn't change it (checked with ffmpeg 9.1, docs/DECISIONS.md).
            filters += ["setfield=prog", "format=p010le"]
            a += ["-vf", filters.joined(separator: ","),
                  "-c:v", "hevc_videotoolbox", "-profile:v", "main10", "-q:v", String(quality)]
            switch v.dynamicRange {
            case .hdr10, .dolbyVision:
                a += ["-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc"]
            case .hlg:
                a += ["-color_primaries", "bt2020", "-color_trc", "arib-std-b67", "-colorspace", "bt2020nc"]
            case .sdr:
                break
            }
        }
        if let dar = v.displayAspectRatio { a += ["-aspect", dar.description] }
        a += ["-disposition:v:0", "default"]
        return a
    }

    /// Copies a text subtitle stream out as SRT.
    public static func extractTextSubtitle(input: String, streamIndex: Int, output: String) -> [String] {
        ["-hide_banner", "-nostdin", "-nostats", "-loglevel", "error", "-n",
         "-i", input, "-map", "0:\(streamIndex)", "-c:s", "srt", output]
    }

    /// Copies an image subtitle stream into its own Matroska file for the OCR stage.
    /// `-f matroska` is required: ffmpeg 9.1 does not map the `.mks` extension to a muxer.
    public static func extractImageSubtitle(input: String, streamIndex: Int, output: String) -> [String] {
        ["-hide_banner", "-nostdin", "-nostats", "-loglevel", "error", "-n",
         "-i", input, "-map", "0:\(streamIndex)", "-c:s", "copy", "-f", "matroska", output]
    }
}

// MARK: - idet

public struct IdetCounts: Sendable, Equatable {
    public var topFieldFirst: Int
    public var bottomFieldFirst: Int
    public var progressive: Int
    public var undetermined: Int

    public var determined: Int { topFieldFirst + bottomFieldFirst + progressive }
    public var interlacedRatio: Double {
        determined == 0 ? 0 : Double(topFieldFirst + bottomFieldFirst) / Double(determined)
    }
}

public enum ScanDetector {
    /// Parses ffmpeg's idet summary. ffmpeg 9.1 prints one summary per filter instance and
    /// the first can be all zeros, so the last non-empty "Multi frame detection" line wins.
    public static func parse(_ log: String) -> IdetCounts? {
        var result: IdetCounts?
        for line in log.split(whereSeparator: \.isNewline) where line.contains("Multi frame detection:") {
            func value(_ key: String) -> Int? {
                guard let r = line.range(of: key + ":") else { return nil }
                return Int(line[r.upperBound...].drop(while: { $0 == " " }).prefix(while: \.isNumber))
            }
            guard let tff = value("TFF"), let bff = value("BFF"), let prog = value("Progressive") else { continue }
            let counts = IdetCounts(topFieldFirst: tff, bottomFieldFirst: bff, progressive: prog, undetermined: value("Undetermined") ?? 0)
            if counts.determined > 0 { result = counts }
        }
        return result
    }

    /// - progressive: under 10 % combed frames
    /// - telecined: 10–70 % combed at ~29.97 fps (3:2 pulldown combs 2 of every 5 frames)
    /// - interlaced: everything else with combing
    /// Returns nil with too few frames to judge; the planner then falls back to field order.
    public static func classify(_ counts: IdetCounts, frameRate: Ratio?, minimumFrames: Int = 100) -> ScanType? {
        guard counts.determined >= minimumFrames else { return nil }
        let ratio = counts.interlacedRatio
        if ratio < 0.1 { return .progressive }
        let isNTSCVideoRate = frameRate.map { abs($0.value - 30000.0 / 1001.0) < 0.05 } ?? false
        if ratio <= 0.7, isNTSCVideoRate { return .telecined }
        return .interlaced
    }
}

// MARK: - Progress

public enum FFmpegProgress {
    /// Reads `-progress pipe:1` lines. Returns a 0…1 fraction for `out_time_us=` lines,
    /// 1 for `progress=end`, nil otherwise.
    public static func fraction(line: String, durationSeconds: Double?) -> Double? {
        if line == "progress=end" { return 1 }
        guard let duration = durationSeconds, duration > 0 else { return nil }
        for key in ["out_time_us=", "out_time_ms="] where line.hasPrefix(key) {
            // Despite its name, out_time_ms is also in microseconds.
            guard let micros = Double(line.dropFirst(key.count)) else { return nil }
            return min(max(micros / 1_000_000 / duration, 0), 1)
        }
        return nil
    }
}
