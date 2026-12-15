/// What `makemkvcon -r info` reports about a disc, before ripping.
public struct DiscInfo: Sendable, Equatable {
    public var kind: DiscKind
    /// CINFO 2: often a proper title from the disc's metadata (Blu-ray) or the label.
    public var name: String?
    /// CINFO 32: the volume label, e.g. "THE_MATRIX".
    public var volumeLabel: String?
    public var titles: [DiscTitle]

    public init(kind: DiscKind, name: String?, volumeLabel: String?, titles: [DiscTitle]) {
        self.kind = kind
        self.name = name
        self.volumeLabel = volumeLabel
        self.titles = titles
    }
}

public enum DiscKind: String, Sendable, Equatable, Codable {
    case dvd, bluray, uhd, unknown
}

public struct DiscTitle: Sendable, Equatable, Identifiable {
    /// MakeMKV title index, passed back to `makemkvcon mkv disc:N <index>`.
    public var index: Int
    public var durationSeconds: Int
    public var sizeBytes: Int64
    public var chapterCount: Int
    /// Blu-ray playlist ("00800.mpls") or DVD title set, if reported.
    public var sourceFile: String?
    /// Segment (clip) numbers in play order.
    public var segmentMap: [Int]
    public var angle: Int?
    public var videoSize: (width: Int, height: Int)?
    public var audioLanguages: [Language]

    public var id: Int { index }

    public init(index: Int, durationSeconds: Int, sizeBytes: Int64 = 0, chapterCount: Int = 0,
                sourceFile: String? = nil, segmentMap: [Int] = [], angle: Int? = nil,
                videoSize: (width: Int, height: Int)? = nil, audioLanguages: [Language] = []) {
        self.index = index
        self.durationSeconds = durationSeconds
        self.sizeBytes = sizeBytes
        self.chapterCount = chapterCount
        self.sourceFile = sourceFile
        self.segmentMap = segmentMap
        self.angle = angle
        self.videoSize = videoSize
        self.audioLanguages = audioLanguages
    }

    public static func == (a: DiscTitle, b: DiscTitle) -> Bool {
        a.index == b.index && a.durationSeconds == b.durationSeconds && a.sizeBytes == b.sizeBytes
            && a.chapterCount == b.chapterCount && a.sourceFile == b.sourceFile
            && a.segmentMap == b.segmentMap && a.angle == b.angle
            && a.videoSize?.width == b.videoSize?.width && a.videoSize?.height == b.videoSize?.height
            && a.audioLanguages == b.audioLanguages
    }

    /// True when the segment numbers repeatedly step backwards, as in commentary or
    /// branching playlists that interleave two clip ranges (idea credited to Frostscribe).
    public var hasInterleavedSegments: Bool {
        guard segmentMap.count > 2 else { return false }
        let decreases = zip(segmentMap, segmentMap.dropFirst()).filter { $1 < $0 }.count
        return Double(decreases) / Double(segmentMap.count - 1) > 0.3
    }

    public var formattedDuration: String {
        let h = durationSeconds / 3600, m = (durationSeconds % 3600) / 60, s = durationSeconds % 60
        return h > 0 ? "\(h):" + pad(m) + ":" + pad(s) : "\(m):" + pad(s)
    }

    private func pad(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }
}

extension DiscInfo {
    /// The same disc read again (after the drive dropped off USB, say): same label and the
    /// same titles with the same lengths and sizes. BSD names change on reconnect, so they
    /// can't tell.
    public func isSameDisc(as other: DiscInfo) -> Bool {
        guard kind == other.kind, volumeLabel == other.volumeLabel, !titles.isEmpty else { return false }
        func shape(_ t: [DiscTitle]) -> [[Int64]] { t.map { [Int64($0.index), Int64($0.durationSeconds), $0.sizeBytes] } }
        return shape(titles) == shape(other.titles)
    }
}
