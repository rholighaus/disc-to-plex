/// What to do with each stream of a ripped title. Produced by `MediaPlanner`,
/// executed later by the ffmpeg runner and subtitle pipeline; printed as-is in dry-run.
public struct MediaPlan: Sendable, Equatable {
    public var video: VideoPlan
    /// Output order: the first entry is the default track.
    public var audio: [AudioPlan]
    public var subtitles: [SubtitleTarget]
    /// Human-readable reasons, for the dry-run log.
    public var notes: [String]
}

public struct VideoPlan: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        case copy
        /// VideoToolbox HEVC Main 10 at this `-q:v` quality (1–100).
        case encodeHEVC(quality: Int)
    }

    public enum Deinterlace: String, Sendable, Equatable {
        case none
        case deinterlace        // true interlaced video (bwdif)
        case inverseTelecine    // film telecined to 29.97 (fieldmatch + decimate)
    }

    public var sourceIndex: Int
    public var action: Action
    public var deinterlace: Deinterlace
    /// Carried through from the source; Dolby Vision is reduced to its HDR10 base.
    public var dynamicRange: DynamicRange
    /// Remove Dolby Vision RPU/configuration so clients see plain HDR10.
    public var stripDolbyVision: Bool
    /// Set for anamorphic sources so players stretch correctly. Never rescaled.
    public var displayAspectRatio: Ratio?
}

public struct AudioPlan: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        case copy
        case encodeEAC3(bitrateKbps: Int, channels: Int)
    }

    public var sourceIndex: Int
    public var action: Action
    public var language: Language
    public var isDefault: Bool
    public var title: String
}

public enum SubtitleKind: String, Sendable, Equatable, Codable, CaseIterable {
    case regular, sdh, forced
}

/// One wanted sidecar SRT, with sources to try in order.
public struct SubtitleTarget: Sendable, Equatable {
    public var wanted: SubtitleKind
    public var sources: [SubtitleSource]
}

public struct SubtitleSource: Sendable, Equatable {
    public enum Origin: Sendable, Equatable {
        /// OCR an image track (PGS/VobSub) from the rip. `forcedOnly` keeps only the
        /// captions flagged forced inside a full track (for discs without a forced track).
        case discOCR(streamIndex: Int, forcedOnly: Bool)
        /// The rip already has a text track; extract it.
        case discText(streamIndex: Int)
        /// Download from OpenSubtitles.
        case openSubtitles(hearingImpaired: Bool, foreignPartsOnly: Bool)
    }

    public var origin: Origin
    /// The sidecar this source produces (a fallback may produce a different kind
    /// than wanted, e.g. regular English when no SDH exists).
    public var produces: SubtitleKind
    public var language: Language
}
