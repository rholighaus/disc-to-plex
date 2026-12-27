import CoreGraphics
import DiscToPlexCore
import Foundation
import Vision

/// Recognises subtitle text with the macOS Vision framework (no extra dependency).
public protocol SubtitleRecognizing: Sendable {
    func recognize(_ bitmap: SubtitleBitmap) throws -> String
}

public struct VisionSubtitleRecognizer: SubtitleRecognizing {
    public var languages: [String]

    public init(languages: [String] = ["en-US"]) {
        self.languages = languages
    }

    public func recognize(_ bitmap: SubtitleBitmap) throws -> String {
        guard let image = Self.prepare(bitmap) else { return "" }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = languages
        try VNImageRequestHandler(cgImage: image).perform([request])
        // Top to bottom (Vision's y axis points up).
        let lines = (request.results ?? [])
            .sorted { $0.boundingBox.midY > $1.boundingBox.midY }
            .compactMap { $0.topCandidates(1).first?.string }
        return lines.joined(separator: "\n")
    }

    /// Dark text on white, with a margin, scaled up for small DVD bitmaps.
    ///
    /// Subtitle bitmaps are light text with a dark outline on transparency. Showing
    /// luma × alpha on black and inverting gives black glyphs on white.
    static func prepare(_ b: SubtitleBitmap) -> CGImage? {
        guard b.width > 0, b.height > 0 else { return nil }
        let scale = b.height < 120 ? 3 : (b.height < 300 ? 2 : 1)
        let margin = 16 * scale
        let w = b.width * scale + margin * 2, h = b.height * scale + margin * 2
        var gray = [UInt8](repeating: 255, count: w * h)
        for y in 0..<b.height {
            for x in 0..<b.width {
                let px = b[x, y]
                let value = 255 - UInt8((Int(px.luma) * Int(px.alpha)) / 255)
                for dy in 0..<scale {
                    let row = (margin + y * scale + dy) * w + margin + x * scale
                    for dx in 0..<scale { gray[row + dx] = value }
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(gray) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

public enum SubtitleOCRError: Error, Equatable {
    case unsupportedTrack(String)
}

/// Extracted subtitle track (single-track Matroska) → SRT text.
public struct SubtitleOCR: Sendable {
    let recognizer: SubtitleRecognizing

    public init(recognizer: SubtitleRecognizing = VisionSubtitleRecognizer()) {
        self.recognizer = recognizer
    }

    public func captions(fromMatroska data: Data) throws -> [SubtitleCaption] {
        let track = try MatroskaReader.read(data)
        switch track.codecID {
        case "S_HDMV/PGS":
            return try PGSDecoder.decode(track.blocks.map { PGSDecoder.Packet(time: $0.time, data: $0.data) })
        case "S_VOBSUB":
            let palette = VobSubDecoder.palette(fromCodecPrivate: track.codecPrivate)
            return try VobSubDecoder.decode(track.blocks.map { VobSubDecoder.Packet(time: $0.time, duration: $0.duration, data: $0.data) }, palette: palette)
        default:
            throw SubtitleOCRError.unsupportedTrack(track.codecID)
        }
    }

    /// OCR every caption. `forcedOnly` keeps only captions flagged forced (PGS object
    /// flag / SPU forced start), for building a forced file from a full track.
    public func cues(from captions: [SubtitleCaption], forcedOnly: Bool = false,
                     progress: (@Sendable (Double) -> Void)? = nil) throws -> [SubtitleCue] {
        let selected = forcedOnly ? captions.filter(\.isForced) : captions
        var cues: [SubtitleCue] = []
        for (n, caption) in selected.enumerated() {
            try Task.checkCancellation()
            let text = OCRCleanup.clean(try recognizer.recognize(caption.bitmap))
            if !text.isEmpty { cues.append(SubtitleCue(start: caption.start, end: caption.end, text: text)) }
            progress?(Double(n + 1) / Double(max(selected.count, 1)))
        }
        return cues
    }

    public func srt(fromMatroska data: Data, forcedOnly: Bool = false,
                    progress: (@Sendable (Double) -> Void)? = nil) throws -> String {
        SRTWriter.write(try cues(from: captions(fromMatroska: data), forcedOnly: forcedOnly, progress: progress))
    }
}
