/// A greyscale-plus-alpha bitmap. Colour is irrelevant for OCR; keeping luminance
/// avoids choosing a YCbCr matrix per disc type.
public struct SubtitleBitmap: Sendable, Equatable {
    public var width: Int
    public var height: Int
    /// Row-major, `width * height` pairs of (luma, alpha).
    public var pixels: [UInt8]

    public init(width: Int, height: Int, pixels: [UInt8]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    public init(width: Int, height: Int) {
        self.init(width: width, height: height, pixels: [UInt8](repeating: 0, count: width * height * 2))
    }

    public subscript(x: Int, y: Int) -> (luma: UInt8, alpha: UInt8) {
        get { let i = (y * width + x) * 2; return (pixels[i], pixels[i + 1]) }
        set { let i = (y * width + x) * 2; pixels[i] = newValue.luma; pixels[i + 1] = newValue.alpha }
    }

    /// True when nothing is visible.
    public var isBlank: Bool {
        stride(from: 1, to: pixels.count, by: 2).allSatisfy { pixels[$0] == 0 }
    }
}

/// One on-screen subtitle from an image track.
public struct SubtitleCaption: Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var isForced: Bool
    public var bitmap: SubtitleBitmap

    public init(start: Double, end: Double, isForced: Bool, bitmap: SubtitleBitmap) {
        self.start = start
        self.end = end
        self.isForced = isForced
        self.bitmap = bitmap
    }
}

public enum SubtitleDecodeError: Error, Equatable {
    case malformed(String)
    case unsupportedCodec(String)
}
