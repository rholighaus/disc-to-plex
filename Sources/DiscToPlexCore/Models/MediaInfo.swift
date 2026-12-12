/// What a ripped MKV contains, as reported by ffprobe.
public struct MediaInfo: Sendable, Equatable {
    public var durationSeconds: Double?
    public var video: [VideoStream]
    public var audio: [AudioStream]
    public var subtitles: [SubtitleStream]

    public init(durationSeconds: Double?, video: [VideoStream], audio: [AudioStream], subtitles: [SubtitleStream]) {
        self.durationSeconds = durationSeconds
        self.video = video
        self.audio = audio
        self.subtitles = subtitles
    }
}

public enum DynamicRange: Sendable, Equatable, Codable {
    case sdr
    case hdr10
    case hlg
    /// Dolby Vision with the given profile. Profiles 7 and 8.1 carry an HDR10 base layer.
    case dolbyVision(profile: Int, hdr10Compatible: Bool)

    public var isHDR: Bool { self != .sdr }
}

public enum FieldOrder: String, Sendable, Equatable, Codable {
    case progressive
    case interlaced
    case unknown
}

public struct VideoStream: Sendable, Equatable {
    public var index: Int
    public var codec: String
    public var width: Int
    public var height: Int
    public var sampleAspectRatio: Ratio?
    public var displayAspectRatio: Ratio?
    public var fieldOrder: FieldOrder
    /// r_frame_rate, e.g. 30000/1001.
    public var frameRate: Ratio?
    public var bitDepth: Int
    public var dynamicRange: DynamicRange

    public init(index: Int, codec: String, width: Int, height: Int,
                sampleAspectRatio: Ratio? = nil, displayAspectRatio: Ratio? = nil,
                fieldOrder: FieldOrder = .progressive, frameRate: Ratio? = nil, bitDepth: Int = 8,
                dynamicRange: DynamicRange = .sdr) {
        self.index = index
        self.codec = codec
        self.width = width
        self.height = height
        self.sampleAspectRatio = sampleAspectRatio
        self.displayAspectRatio = displayAspectRatio
        self.fieldOrder = fieldOrder
        self.frameRate = frameRate
        self.bitDepth = bitDepth
        self.dynamicRange = dynamicRange
    }

    /// Non-square pixels (anamorphic DVD).
    public var isAnamorphic: Bool { sampleAspectRatio.map { !$0.isSquare } ?? false }
}

public enum AudioCodec: Sendable, Equatable, Codable {
    case ac3, eac3, truehd
    case dts                 // core / lossy DTS
    case dtsHDHighResolution // lossy
    case dtsHDMasterAudio    // lossless (includes DTS:X)
    case pcm, flac, aac, mp2
    case other(String)

    public var isLossless: Bool {
        switch self {
        case .truehd, .dtsHDMasterAudio, .pcm, .flac: return true
        default: return false
        }
    }

    /// Dolby Digital family: played directly by both clients, kept as-is.
    public var isDolbyDigital: Bool { self == .ac3 || self == .eac3 }

    public var displayName: String {
        switch self {
        case .ac3: return "Dolby Digital"
        case .eac3: return "Dolby Digital Plus"
        case .truehd: return "Dolby TrueHD"
        case .dts: return "DTS"
        case .dtsHDHighResolution: return "DTS-HD HR"
        case .dtsHDMasterAudio: return "DTS-HD MA"
        case .pcm: return "PCM"
        case .flac: return "FLAC"
        case .aac: return "AAC"
        case .mp2: return "MPEG Audio"
        case .other(let name): return name.uppercased()
        }
    }
}

public struct AudioStream: Sendable, Equatable {
    public var index: Int
    public var codec: AudioCodec
    public var channels: Int
    public var language: Language
    public var title: String?
    public var isDefault: Bool
    public var isCommentary: Bool

    public init(index: Int, codec: AudioCodec, channels: Int, language: Language,
                title: String? = nil, isDefault: Bool = false, isCommentary: Bool = false) {
        self.index = index
        self.codec = codec
        self.channels = channels
        self.language = language
        self.title = title
        self.isDefault = isDefault
        self.isCommentary = isCommentary
    }
}

public enum SubtitleCodec: Sendable, Equatable, Codable {
    case pgs, vobsub
    case text(String)   // subrip, ass, mov_text…
    case other(String)

    public var isImageBased: Bool { self == .pgs || self == .vobsub }
}

public struct SubtitleStream: Sendable, Equatable {
    public var index: Int
    public var codec: SubtitleCodec
    public var language: Language
    public var title: String?
    public var isForced: Bool
    public var isHearingImpaired: Bool
    public var isDefault: Bool
    /// Number of captions, if the muxer recorded it (MKV statistics tags).
    public var eventCount: Int?

    public init(index: Int, codec: SubtitleCodec, language: Language, title: String? = nil,
                isForced: Bool = false, isHearingImpaired: Bool = false,
                isDefault: Bool = false, eventCount: Int? = nil) {
        self.index = index
        self.codec = codec
        self.language = language
        self.title = title
        self.isForced = isForced
        self.isHearingImpaired = isHearingImpaired
        self.isDefault = isDefault
        self.eventCount = eventCount
    }
}
