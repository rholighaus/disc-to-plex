import AppKit
import CoreText
import Foundation

/// Test-only PGS (.sup) writer. Renders caption text the way Blu-ray subtitles look
/// (white glyphs, black outline, anti-aliased, transparent background) and encodes it
/// as HDMV PGS, so the decoder and OCR can be exercised end to end through ffmpeg,
/// which has no PGS encoder of its own.
enum TestPGSWriter {
    struct Caption {
        var start: Double
        var end: Double
        var text: String
        var forced = false
    }

    static func sup(_ captions: [Caption], videoWidth: Int = 1920, videoHeight: Int = 1080, fontSize: CGFloat = 52) -> Data {
        var out = Data()
        for (n, caption) in captions.enumerated() {
            let (bitmap, w, h) = render(caption.text, fontSize: fontSize, maxWidth: videoWidth - 200)
            let (palette, indices) = quantize(bitmap, count: w * h)
            let rle = encodeRLE(indices, width: w, height: h)
            let x = (videoWidth - w) / 2, y = videoHeight - h - 60
            let pts = UInt32(caption.start * 90_000), endPts = UInt32(caption.end * 90_000)

            // Show.
            out += segment(0x16, pts, pcs(width: videoWidth, height: videoHeight, number: n * 2, state: 0x80,
                                          objects: [(0, x, y, caption.forced)]))
            out += segment(0x17, pts, wds(x: x, y: y, w: w, h: h))
            out += segment(0x14, pts, [0x00, 0x00] + palette.flatMap { [$0.index, $0.luma, 128, 128, $0.alpha] })
            out += ods(rle: rle, width: w, height: h).map { segment(0x15, pts, $0) }.reduce(Data(), +)
            out += segment(0x80, pts, [])
            // Clear.
            out += segment(0x16, endPts, pcs(width: videoWidth, height: videoHeight, number: n * 2 + 1, state: 0x00, objects: []))
            out += segment(0x17, endPts, wds(x: x, y: y, w: w, h: h))
            out += segment(0x80, endPts, [])
        }
        return out
    }

    // MARK: - Rendering

    /// Returns premultiplied RGBA, cropped to the text, with a few pixels of margin.
    static func render(_ text: String, fontSize: CGFloat, maxWidth: Int) -> ([UInt8], Int, Int) {
        let canvasW = maxWidth, canvasH = Int(fontSize * 4)
        var pixels = [UInt8](repeating: 0, count: canvasW * canvasH * 4)
        let ctx = CGContext(data: &pixels, width: canvasW, height: canvasH, bitsPerComponent: 8, bytesPerRow: canvasW * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: canvasW, height: canvasH - 8), transform: nil)
        for (stroke, color) in [(CGFloat(10), NSColor.black), (0, NSColor.white)] {
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: style]
            if stroke > 0 { attrs[.strokeWidth] = stroke; attrs[.strokeColor] = color }
            let setter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
            CTFrameDraw(CTFramesetterCreateFrame(setter, CFRange(), path, nil), ctx)
        }
        // Crop to visible pixels.
        var minX = canvasW, minY = canvasH, maxX = 0, maxY = 0
        for y in 0..<canvasH { for x in 0..<canvasW where pixels[(y * canvasW + x) * 4 + 3] > 0 {
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        } }
        let pad = 4
        minX = max(0, minX - pad); minY = max(0, minY - pad); maxX = min(canvasW - 1, maxX + pad); maxY = min(canvasH - 1, maxY + pad)
        let w = maxX - minX + 1, h = maxY - minY + 1
        var cropped = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            let src = ((minY + y) * canvasW + minX) * 4
            cropped.replaceSubrange((y * w * 4)..<((y + 1) * w * 4), with: pixels[src..<(src + w * 4)])
        }
        return (cropped, w, h)
    }

    // MARK: - Palette

    struct Entry { var index: UInt8; var luma: UInt8; var alpha: UInt8 }

    /// 8 luma × 3 alpha levels, plus transparent index 0.
    static func quantize(_ rgba: [UInt8], count: Int) -> ([Entry], [UInt8]) {
        var palette: [Entry] = []
        for l in 0..<8 { for a in 1...3 {
            palette.append(Entry(index: UInt8(1 + l * 3 + (a - 1)), luma: UInt8(l * 255 / 7), alpha: UInt8(a * 85)))
        } }
        var indices = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            let alpha = Int(rgba[i * 4 + 3])
            guard alpha >= 32 else { continue }
            let luma = min(255, Int(rgba[i * 4]) * 255 / alpha)   // un-premultiply red (grey text)
            let aq = alpha < 96 ? 1 : (alpha < 192 ? 2 : 3)
            let lq = (luma * 7 + 127) / 255
            indices[i] = UInt8(1 + lq * 3 + (aq - 1))
        }
        return (palette, indices)
    }

    // MARK: - Encoding

    static func encodeRLE(_ px: [UInt8], width: Int, height: Int) -> [UInt8] {
        var out: [UInt8] = []
        for y in 0..<height {
            var x = 0
            while x < width {
                let color = px[y * width + x]
                var run = 1
                while x + run < width, px[y * width + x + run] == color, run < 16383 { run += 1 }
                if color != 0 && run < 3 {
                    out += [UInt8](repeating: color, count: run)
                } else if color == 0 {
                    out += run < 64 ? [0x00, UInt8(run)] : [0x00, UInt8(0x40 | run >> 8), UInt8(run & 0xFF)]
                } else {
                    out += run < 64 ? [0x00, UInt8(0x80 | run), color] : [0x00, UInt8(0xC0 | run >> 8), UInt8(run & 0xFF), color]
                }
                x += run
            }
            out += [0x00, 0x00]
        }
        return out
    }

    static func be16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }

    static func pcs(width: Int, height: Int, number: Int, state: UInt8, objects: [(id: Int, x: Int, y: Int, forced: Bool)]) -> [UInt8] {
        var b = be16(width) + be16(height) + [0x10] + be16(number) + [state, 0x00, 0x00, UInt8(objects.count)]
        for o in objects { b += be16(o.id) + [0x00, o.forced ? 0x40 : 0x00] + be16(o.x) + be16(o.y) }
        return b
    }

    static func wds(x: Int, y: Int, w: Int, h: Int) -> [UInt8] {
        [0x01, 0x00] + be16(x) + be16(y) + be16(w) + be16(h)
    }

    /// Object definition, split into fragments when it exceeds a segment's 64 KiB limit.
    static func ods(rle: [UInt8], width: Int, height: Int) -> [[UInt8]] {
        let length = rle.count + 4
        let firstHeader: [UInt8] = [0x00, 0x00, 0x00] + [0x00, UInt8(length >> 16), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)] + be16(width) + be16(height)
        let maxPayload = 65_535 - firstHeader.count
        var chunks: [[UInt8]] = []
        var rest = rle[...]
        var first = true
        while first || !rest.isEmpty {
            let take = first ? maxPayload : 65_535 - 4
            let part = Array(rest.prefix(take))
            rest = rest.dropFirst(take)
            var header = first ? firstHeader : [0x00, 0x00, 0x00, 0x00]
            header[3] = (first ? 0x80 : 0) | (rest.isEmpty ? 0x40 : 0)
            chunks.append(header + part)
            first = false
        }
        return chunks
    }

    static func segment(_ type: UInt8, _ pts: UInt32, _ body: [UInt8]) -> Data {
        Data([0x50, 0x47, UInt8(pts >> 24), UInt8(pts >> 16 & 0xFF), UInt8(pts >> 8 & 0xFF), UInt8(pts & 0xFF),
              0, 0, 0, 0, type] + be16(body.count) + body)
    }
}
