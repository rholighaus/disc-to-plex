import Foundation

/// Decodes Blu-ray PGS (HDMV Presentation Graphic Stream) subtitles into captions.
///
/// Input is one display set per packet, as Matroska stores them (segments without
/// the 13-byte "PG" headers of a .sup file). Segment layout follows the
/// HDMV/Blu-ray format: PCS 0x16, WDS 0x17, PDS 0x14, ODS 0x15, END 0x80.
public enum PGSDecoder {
    public struct Packet: Sendable {
        public var time: Double
        public var data: Data
        public init(time: Double, data: Data) { self.time = time; self.data = data }
    }

    struct ObjectRef { var id: Int; var x: Int; var y: Int; var forced: Bool; var crop: (x: Int, y: Int, w: Int, h: Int)? }
    struct Object { var width: Int; var height: Int; var rle: [UInt8]; var expectedLength: Int }

    /// Fallback length for a final caption that is never cleared.
    public static let lastCaptionSeconds = 5.0

    public static func decode(_ packets: [Packet]) throws -> [SubtitleCaption] {
        var palettes: [Int: [Int: (luma: UInt8, alpha: UInt8)]] = [:]
        var objects: [Int: Object] = [:]
        var captions: [SubtitleCaption] = []
        var open: (start: Double, forced: Bool, bitmap: SubtitleBitmap)?

        for packet in packets.sorted(by: { $0.time < $1.time }) {
            var refs: [ObjectRef] = []
            var paletteID = 0
            var sawPCS = false
            var segments = [UInt8](packet.data)[...]

            while segments.count >= 3 {
                let type = segments[segments.startIndex]
                let size = Int(segments[segments.startIndex + 1]) << 8 | Int(segments[segments.startIndex + 2])
                let bodyStart = segments.startIndex + 3
                guard bodyStart + size <= segments.endIndex else { throw SubtitleDecodeError.malformed("PGS segment overruns packet") }
                let body = Array(segments[bodyStart..<(bodyStart + size)])
                segments = segments[(bodyStart + size)...]

                switch type {
                case 0x16: // PCS
                    guard body.count >= 11 else { throw SubtitleDecodeError.malformed("short PCS") }
                    sawPCS = true
                    let state = body[7]
                    if state & 0x80 != 0 { palettes.removeAll(); objects.removeAll() }   // epoch start
                    paletteID = Int(body[9])
                    var p = 11
                    for _ in 0..<Int(body[10]) {
                        guard p + 8 <= body.count else { throw SubtitleDecodeError.malformed("short PCS object") }
                        let flags = body[p + 3]
                        var ref = ObjectRef(id: Int(body[p]) << 8 | Int(body[p + 1]),
                                            x: Int(body[p + 4]) << 8 | Int(body[p + 5]),
                                            y: Int(body[p + 6]) << 8 | Int(body[p + 7]),
                                            forced: flags & 0x40 != 0, crop: nil)
                        p += 8
                        if flags & 0x80 != 0, p + 8 <= body.count {
                            ref.crop = (Int(body[p]) << 8 | Int(body[p + 1]), Int(body[p + 2]) << 8 | Int(body[p + 3]),
                                        Int(body[p + 4]) << 8 | Int(body[p + 5]), Int(body[p + 6]) << 8 | Int(body[p + 7]))
                            p += 8
                        }
                        refs.append(ref)
                    }
                case 0x14: // PDS
                    guard body.count >= 2 else { break }
                    var palette = palettes[Int(body[0])] ?? [:]
                    var p = 2
                    while p + 5 <= body.count {
                        palette[Int(body[p])] = (luma: body[p + 1], alpha: body[p + 4])
                        p += 5
                    }
                    palettes[Int(body[0])] = palette
                case 0x15: // ODS
                    guard body.count >= 4 else { break }
                    let id = Int(body[0]) << 8 | Int(body[1])
                    let sequence = body[3]
                    if sequence & 0x80 != 0 {
                        guard body.count >= 11 else { throw SubtitleDecodeError.malformed("short ODS") }
                        let length = Int(body[4]) << 16 | Int(body[5]) << 8 | Int(body[6])
                        objects[id] = Object(width: Int(body[7]) << 8 | Int(body[8]), height: Int(body[9]) << 8 | Int(body[10]),
                                             rle: Array(body[11...]), expectedLength: length - 4)
                    } else if var object = objects[id] {
                        object.rle += body[4...]
                        objects[id] = object
                    }
                default: // WDS, END
                    break
                }
            }

            guard sawPCS else { continue }
            // Any new display set ends the caption on screen.
            if let current = open {
                captions.append(SubtitleCaption(start: current.start, end: packet.time, isForced: current.forced, bitmap: current.bitmap))
                open = nil
            }
            if !refs.isEmpty {
                let bitmap = try compose(refs, objects: objects, palette: palettes[paletteID] ?? [:])
                if !bitmap.isBlank { open = (packet.time, refs.contains(where: \.forced), bitmap) }
            }
        }
        if let current = open {
            captions.append(SubtitleCaption(start: current.start, end: current.start + lastCaptionSeconds, isForced: current.forced, bitmap: current.bitmap))
        }
        return captions
    }

    /// Draws all objects of a composition onto one canvas covering their bounding box.
    static func compose(_ refs: [ObjectRef], objects: [Int: Object], palette: [Int: (luma: UInt8, alpha: UInt8)]) throws -> SubtitleBitmap {
        var placed: [(ref: ObjectRef, bitmap: SubtitleBitmap)] = []
        for ref in refs {
            guard let object = objects[ref.id] else { continue }
            var bitmap = try decodeRLE(object.rle, width: object.width, height: object.height, palette: palette)
            if let c = ref.crop { bitmap = crop(bitmap, x: c.x, y: c.y, w: c.w, h: c.h) }
            placed.append((ref, bitmap))
        }
        guard !placed.isEmpty else { return SubtitleBitmap(width: 1, height: 1) }
        let minX = placed.map(\.ref.x).min()!, minY = placed.map(\.ref.y).min()!
        let maxX = placed.map { $0.ref.x + $0.bitmap.width }.max()!, maxY = placed.map { $0.ref.y + $0.bitmap.height }.max()!
        var canvas = SubtitleBitmap(width: maxX - minX, height: maxY - minY)
        for (ref, bitmap) in placed {
            for y in 0..<bitmap.height {
                for x in 0..<bitmap.width where bitmap[x, y].alpha > 0 {
                    canvas[x + ref.x - minX, y + ref.y - minY] = bitmap[x, y]
                }
            }
        }
        return canvas
    }

    /// PGS run-length decoding.
    static func decodeRLE(_ data: [UInt8], width: Int, height: Int, palette: [Int: (luma: UInt8, alpha: UInt8)]) throws -> SubtitleBitmap {
        guard width > 0, height > 0, width * height <= 4096 * 2160 else { throw SubtitleDecodeError.malformed("bad object size \(width)×\(height)") }
        var bitmap = SubtitleBitmap(width: width, height: height)
        var x = 0, y = 0, i = 0
        func next() -> UInt8? { guard i < data.count else { return nil }; defer { i += 1 }; return data[i] }
        func put(_ color: UInt8, _ count: Int) {
            let entry = palette[Int(color)] ?? (0, 0)
            for _ in 0..<count where x < width && y < height {
                bitmap[x, y] = entry
                x += 1
            }
        }
        while y < height, let b = next() {
            if b != 0 { put(b, 1); continue }
            guard let flag = next() else { break }
            if flag == 0 { x = 0; y += 1; continue }   // end of line
            var count = Int(flag & 0x3F)
            if flag & 0x40 != 0 { count = count << 8 | Int(next() ?? 0) }
            let color = flag & 0x80 != 0 ? (next() ?? 0) : 0
            put(color, count)
        }
        return bitmap
    }

    static func crop(_ b: SubtitleBitmap, x: Int, y: Int, w: Int, h: Int) -> SubtitleBitmap {
        let w = max(0, min(w, b.width - x)), h = max(0, min(h, b.height - y))
        guard w > 0, h > 0 else { return b }
        var out = SubtitleBitmap(width: w, height: h)
        for row in 0..<h { for col in 0..<w { out[col, row] = b[col + x, row + y] } }
        return out
    }
}

extension PGSDecoder {
    /// Splits a raw .sup file ("PG" + PTS + DTS headers per segment) into display-set packets.
    public static func packets(fromSup data: Data) throws -> [Packet] {
        let b = [UInt8](data)
        var packets: [Packet] = []
        var current = Data()
        var currentTime: Double?
        var pos = 0
        while pos + 13 <= b.count {
            guard b[pos] == 0x50, b[pos + 1] == 0x47 else { throw SubtitleDecodeError.malformed("missing PG magic at \(pos)") }
            let pts = UInt32(b[pos + 2]) << 24 | UInt32(b[pos + 3]) << 16 | UInt32(b[pos + 4]) << 8 | UInt32(b[pos + 5])
            let type = b[pos + 10]
            let size = Int(b[pos + 11]) << 8 | Int(b[pos + 12])
            guard pos + 13 + size <= b.count else { throw SubtitleDecodeError.malformed("truncated .sup") }
            if currentTime == nil { currentTime = Double(pts) / 90_000 }
            current.append(contentsOf: b[(pos + 10)..<(pos + 13 + size)])
            pos += 13 + size
            if type == 0x80 {
                packets.append(Packet(time: currentTime!, data: current))
                current = Data()
                currentTime = nil
            }
        }
        return packets
    }
}
