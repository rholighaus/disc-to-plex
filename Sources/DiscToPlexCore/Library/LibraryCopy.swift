import Foundation

/// A video already in the library for the film or episode at hand.
public struct LibraryCopy: Sendable, Equatable {
    /// Relative to the library's root, which may be mounted elsewhere later on.
    public var path: String
    public var sizeBytes: Int64
    /// nil when ffprobe couldn't read it.
    public var media: MediaInfo?

    public init(path: String, sizeBytes: Int64, media: MediaInfo? = nil) {
        self.path = path
        self.sizeBytes = sizeBytes
        self.media = media
    }

    public var fileName: String { (path as NSString).lastPathComponent }

    /// "1080p H.264 · 8.1 Mbit/s · Dolby Digital 5.1 · 7.9 GB"
    public var summary: String {
        var parts: [String] = []
        if let v = media?.video.first {
            parts.append([Resolution(width: v.width, height: v.height).name, Self.codecName(v.codec), Self.rangeName(v.dynamicRange)]
                .compactMap { $0 }.joined(separator: " "))
        }
        if let rate = BitRate.text(bytes: sizeBytes, seconds: media?.durationSeconds) { parts.append(rate) }
        if let a = media?.audio.max(by: { $0.channels < $1.channels }) {
            parts.append("\(a.codec.displayName) \(MediaPlanner.channelLabel(a.channels))")
        }
        parts.append(sizeBytes.formatted(.byteCount(style: .file)))
        return parts.joined(separator: " · ")
    }

    private static func codecName(_ codec: String) -> String {
        ["hevc": "HEVC", "h264": "H.264", "mpeg2video": "MPEG-2", "mpeg4": "MPEG-4", "vc1": "VC-1", "av1": "AV1"][codec] ?? codec.uppercased()
    }

    private static func rangeName(_ range: DynamicRange) -> String? {
        switch range {
        case .sdr: return nil
        case .hdr10: return "HDR10"
        case .hlg: return "HLG"
        case .dolbyVision: return "Dolby Vision"
        }
    }
}

/// Classes of picture size that are worth telling apart. By width too: a wide film on a
/// Blu-ray is 1920 × 800.
public enum Resolution: Int, Sendable, Comparable {
    case sd, hd720, hd1080, uhd

    public init(width: Int, height: Int) {
        switch (width, height) {
        case (2600..., _), (_, 1500...): self = .uhd
        case (1500..., _), (_, 900...): self = .hd1080
        case (1100..., _), (_, 650...): self = .hd720
        default: self = .sd
        }
    }

    public var name: String {
        switch self {
        case .sd: return "DVD quality"
        case .hd720: return "720p"
        case .hd1080: return "1080p"
        case .uhd: return "4K"
        }
    }

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

enum BitRate {
    static func text(bytes: Int64, seconds: Double?) -> String? {
        guard let seconds, seconds > 0, bytes > 0 else { return nil }
        return (Double(bytes) * 8 / seconds / 1e6).formatted(.number.precision(.fractionLength(1))) + " Mbit/s"
    }
}

/// What the disc has to offer, for comparing with a `LibraryCopy`.
public struct DiscOffer: Sendable, Equatable {
    public var kind: DiscKind
    public var resolution: Resolution?
    var bytes: Int64
    var seconds: Int

    public init(kind: DiscKind, title: DiscTitle) {
        self.kind = kind
        if let size = title.videoSize { resolution = Resolution(width: size.width, height: size.height) }
        else { resolution = switch kind { case .dvd: .sd; case .bluray: .hd1080; case .uhd: .uhd; case .unknown: nil } }
        bytes = title.sizeBytes
        seconds = title.durationSeconds
    }

    /// "Blu-ray · 1080p · 37.8 Mbit/s before encoding"
    public var summary: String {
        let name = switch kind { case .dvd: "DVD"; case .bluray: "Blu-ray"; case .uhd: "4K Blu-ray"; case .unknown: "Disc" }
        return [name, kind == .dvd ? nil : resolution?.name, BitRate.text(bytes: bytes, seconds: Double(seconds)).map { $0 + " before encoding" }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// Mostly the resolution: the bitrates are before and after encoding, so only a very low
    /// one says something. A good encode keeps a fifth of the disc's or more (docs/DECISIONS.md).
    public func verdict(against copy: LibraryCopy) -> String? {
        guard let mine = resolution, let v = copy.media?.video.first else { return nil }
        let theirs = Resolution(width: v.width, height: v.height)
        if mine > theirs { return "This disc has a sharper picture." }
        if mine < theirs { return "Your file has a sharper picture than this disc." }
        if let length = copy.media?.durationSeconds, length > 0, seconds > 0, bytes > 0 {
            let newerCodec = ["hevc", "av1"].contains(v.codec)
            let kept = (Double(copy.sizeBytes) / length) / (Double(bytes) / Double(seconds)) * (newerCodec ? 1.6 : 1)
            if kept < 0.1 { return "Same resolution, but your file is strongly compressed: a new rip will probably look better." }
        }
        return "Same resolution."
    }
}

/// What to do with a film or episode that is already in the library.
public enum ExistingChoice: Sendable, Equatable, Hashable {
    case skip
    /// The file at this path (relative to the root) goes once the new one is there in full.
    case replace(String)
    /// Another version next to it, which Plex shows as one film; only when the names differ.
    case keepBoth
}

extension LibraryItem {
    /// The file `replace` would take the place of: the one with the app's own name, or the only one.
    public func replaceable(in copies: [LibraryCopy], settings: Settings) -> LibraryCopy? {
        if let own = copies.first(where: { $0.path == videoPath(settings) }) { return own }
        guard copies.count == 1 else { return nil }
        // A file with two episodes would take the other one with it.
        if case .episode(_, let e) = self, !LibraryMatch.holdsOnly(copies[0].fileName, season: e.seasonNumber, number: e.episodeNumber) { return nil }
        return copies[0]
    }

    /// The choices that make sense, `skip` first.
    public func choices(for copies: [LibraryCopy], settings: Settings) -> [ExistingChoice] {
        guard !copies.isEmpty else { return [] }
        var all: [ExistingChoice] = [.skip]
        if let old = replaceable(in: copies, settings: settings) { all.append(.replace(old.path)) }
        if !copies.contains(where: { $0.path == videoPath(settings) }) { all.append(.keepBoth) }
        return all
    }
}

/// Recognises what belongs to an item among names in the library, whatever the video format.
public enum LibraryMatch {
    static let videoExtensions: Set<String> = ["mkv", "mp4", "m4v", "avi", "mov", "ts", "m2ts", "mpg", "mpeg", "wmv"]
    /// Not what Plex plays best, but it may well be the film.
    static let otherFilmExtensions: Set<String> = ["iso", "img", "vob", "webm", "divx", "flv", "ogm", "asf", "rmvb"]
    /// Plex's endings for extras next to a film.
    static let extras = ["-trailer", "-behindthescenes", "-deleted", "-featurette", "-interview", "-scene", "-short", "-other", "-sample"]

    public static func isVideo(_ name: String) -> Bool {
        isFile(name, videoExtensions)
    }

    /// Anything that could be the film or episode, so that it isn't overlooked next to another file.
    public static func mayBeFilm(_ name: String) -> Bool {
        isFile(name, videoExtensions.union(otherFilmExtensions))
    }

    private static func isFile(_ name: String, _ extensions: Set<String>) -> Bool {
        let ns = name as NSString
        let stem = ns.deletingPathExtension.lowercased()
        return !name.hasPrefix(".") && extensions.contains(ns.pathExtension.lowercased()) && !extras.contains { stem.hasSuffix($0) }
    }

    /// The TMDB ID decides where a folder has one; without, the exact "Title (Year)".
    public static func isFolder(_ name: String, of item: LibraryItem) -> Bool {
        let name = name.precomposedStringWithCanonicalMapping.lowercased()
        if name.contains("{tmdb-") { return name.contains("{tmdb-\(item.tmdbID)}") }
        guard let year = item.year else { return false }
        return name == "\(PlexNaming.sanitize(item.title)) (\(year))".precomposedStringWithCanonicalMapping.lowercased()
    }

    /// Whether the name says it holds this episode and no other. Decides whether a file may be
    /// deleted, so a doubt counts as no: "s01e01 - 24 Hours" could be episodes 1 to 24.
    static func holdsOnly(_ name: String, season: Int, number: Int) -> Bool {
        let stem = (name as NSString).deletingPathExtension.lowercased()
        func numbers(_ pattern: String, in text: String) -> [[Int]] {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
            return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
                (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: text).flatMap { Int(text[$0]) } }
            }
        }
        // "s01e01" and "1x01", wherever they are: all must mean this episode.
        let marks = numbers("s(\\d+)[ ._-]*e(\\d+)", in: stem) + numbers("(?<![a-z0-9])(\\d{1,2})x(\\d+)", in: stem)
        guard !marks.isEmpty, marks.allSatisfy({ $0 == [season, number] }) else { return false }
        // Another number: "e02" or "episode 2" anywhere, or right behind the mark ("-02", " & 2",
        // "x02"), but not "1080p".
        let others = numbers("(?<![a-z])(?:e|eps?|episodes?)[ ._-]*(\\d+)", in: stem)
            + numbers("(?:s\\d+[ ._-]*e|(?<![a-z0-9])\\d{1,2}x)\\d+(?:[^a-z0-9]|x|and|to|bis|und)+(\\d+)(?![a-z0-9])", in: stem)
        return others.allSatisfy { $0 == [number] }
    }

    /// "s01e03", "S1E3" or "1x03", and not the first digits of a longer number. Also inside
    /// a double episode ("s01e03-e04", "s01e02e03").
    public static func isEpisode(_ name: String, season: Int, number: Int) -> Bool {
        let range = NSRange(name.startIndex..., in: name)
        let patterns = ["(?<![a-z0-9])s0*\(season)[ ._-]?(?:e\\d+[ ._-]?)*e0*\(number)(?!\\d)", "(?<![a-z0-9])\(season)x0*\(number)(?!\\d)"]
        return patterns.contains { (try? NSRegularExpression(pattern: $0, options: .caseInsensitive))?.firstMatch(in: name, range: range) != nil }
    }
}
