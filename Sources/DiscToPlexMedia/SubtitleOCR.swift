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

public enum SubtitleOCRError: Error, Equatable, CustomStringConvertible {
    case unsupportedTrack(String)
    /// Vision took a caption and never came back.
    case stalled
    /// Vision refused a caption; seen as the first sign of a hang.
    case recognitionFailed(String)

    public var description: String {
        switch self {
        case .unsupportedTrack(let codec): return "Unsupported subtitle track \(codec)"
        case .stalled: return "macOS text recognition stopped responding. Restart your Mac before the next disc."
        case .recognitionFailed(let reason): return "macOS text recognition failed. If it happens again, restart your Mac. (\(reason))"
        }
    }
}

/// Remembers that text recognition hung, so the next films don't wait for it as well.
/// Lasts until the app is opened again: the hang is in macOS and needs a restart.
public final class OCRHealth: @unchecked Sendable {
    public static let shared = OCRHealth()
    private let lock = NSLock()
    private var stalled = false

    public init() {}
    public var hasStalled: Bool { lock.withLock { stalled } }
    func markStalled() { lock.withLock { stalled = true } }
}

/// One track being read on its own thread. The first result counts, so whoever waits can
/// go on (time limit, cancel) while a hung Vision call keeps that thread. The captions are
/// kept here and dropped with the result, so the thread left behind holds only one of them.
final class OCRReading: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<String, Error>?
    private var waiting: CheckedContinuation<String, Error>?
    private var captions: [SubtitleCaption]?
    private var taken = 0

    /// Captions handed out so far; nil until the track is loaded.
    var progress: Int? { lock.withLock { captions == nil ? nil : taken } }

    func start(_ all: [SubtitleCaption]) { lock.withLock { if result == nil { captions = all } } }

    /// The next caption; nil at the end, or when nobody waits for the result any more.
    func next() -> SubtitleCaption? {
        lock.withLock {
            guard let captions, taken < captions.count else { return nil }
            taken += 1
            return captions[taken - 1]
        }
    }

    /// True if this was the first result.
    @discardableResult func finish(_ new: Result<String, Error>) -> Bool {
        let (first, continuation) = lock.withLock { () -> (Bool, CheckedContinuation<String, Error>?) in
            guard result == nil else { return (false, nil) }
            result = new
            captions = nil
            defer { waiting = nil }
            return (true, waiting)
        }
        continuation?.resume(with: new)
        return first
    }

    func value() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let done = lock.withLock { () -> Result<String, Error>? in
                if result == nil { waiting = continuation }
                return result
            }
            if let done { continuation.resume(with: done) }
        }
    }
}

/// Extracted subtitle track (single-track Matroska) → SRT text.
public struct SubtitleOCR: Sendable {
    let recognizer: SubtitleRecognizing
    /// How long one caption may take before recognition counts as hung. Normal is a fraction of a second.
    let stallLimit: Duration
    let health: OCRHealth

    public init(recognizer: SubtitleRecognizing = VisionSubtitleRecognizer(), stallLimit: Duration = .seconds(120),
                health: OCRHealth = .shared) {
        self.recognizer = recognizer
        self.stallLimit = stallLimit
        self.health = health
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
            if let cue = try cue(for: caption) { cues.append(cue) }
            progress?(Double(n + 1) / Double(max(selected.count, 1)))
        }
        return cues
    }

    /// nil when there is no text in it.
    private func cue(for caption: SubtitleCaption) throws -> SubtitleCue? {
        let raw: String
        do { raw = try autoreleasepool { try recognizer.recognize(caption.bitmap) } }
        catch { throw SubtitleOCRError.recognitionFailed(error.localizedDescription) }
        let text = OCRCleanup.clean(raw)
        return text.isEmpty ? nil : SubtitleCue(start: caption.start, end: caption.end, text: text)
    }

    public func srt(fromMatroska data: Data, forcedOnly: Bool = false,
                    progress: (@Sendable (Double) -> Void)? = nil) throws -> String {
        SRTWriter.write(try cues(from: captions(fromMatroska: data), forcedOnly: forcedOnly, progress: progress))
    }

    /// `srt` for the pipeline: gives up with `.stalled` when no caption finishes within
    /// `stallLimit`, and returns at once when cancelled, even while Vision hangs.
    public func read(_ file: URL, forcedOnly: Bool = false) async throws -> String {
        try await read(forcedOnly: forcedOnly) { try captions(fromMatroska: try Data(contentsOf: file)) }
    }

    func read(forcedOnly: Bool, load: @escaping @Sendable () throws -> [SubtitleCaption]) async throws -> String {
        let reading = OCRReading()
        // Its own queue, not a Task: a hung call would take a thread from Swift's small pool for good.
        DispatchQueue(label: "DiscToPlex.SubtitleOCR", qos: .utility).async {
            reading.finish(Result {
                let captions = try load().filter { !forcedOnly || $0.isForced }
                // Nothing to recognise is a valid answer even after a hang (most films have no forced lines).
                if health.hasStalled, !captions.isEmpty { throw SubtitleOCRError.stalled }
                reading.start(captions)
                return captions.count
            }.flatMap { count in Result {
                var cues: [SubtitleCue] = []
                cues.reserveCapacity(count)
                while let caption = reading.next() {
                    if let cue = try cue(for: caption) { cues.append(cue) }
                }
                return SRTWriter.write(cues)
            } })
        }
        let watchdog = Task { [stallLimit, health] in
            let clock = SuspendingClock()            // stands still while the Mac sleeps
            var seen: Int?, since = clock.now
            while true {
                try await clock.sleep(for: stallLimit / 20)
                let progress = reading.progress
                // Counts only while Vision has a caption: a slow disk is not a hang.
                if progress == nil || progress != seen { (seen, since) = (progress, clock.now) }
                if clock.now - since >= stallLimit {
                    if reading.finish(.failure(SubtitleOCRError.stalled)) { health.markStalled() }
                    return
                }
            }
        }
        defer { watchdog.cancel() }
        return try await withTaskCancellationHandler { try await reading.value() } onCancel: { reading.finish(.failure(CancellationError())) }
    }
}
