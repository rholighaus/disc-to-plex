import Foundation

/// Decodes DVD (VobSub / SPU) subtitle packets into captions.
///
/// Input: one SPU per packet, as Matroska stores them (`S_VOBSUB`), plus the track's
/// CodecPrivate, which holds the .idx-style header with the 16-colour palette.
public enum VobSubDecoder {
    public struct Packet: Sendable {
        public var time: Double
        public var duration: Double?
        public var data: Data
        public init(time: Double, duration: Double? = nil, data: Data) { self.time = time; self.duration = duration; self.data = data }
    }

    public static let lastCaptionSeconds = 5.0

    /// Luma for the 16 palette entries from "palette: rrggbb, …" (RGB hex).
    public static func palette(fromCodecPrivate data: Data?) -> [UInt8] {
        let fallback: [UInt8] = [0, 255, 0, 128] + [UInt8](repeating: 128, count: 12)
        guard let data, let text = String(data: data, encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).first(where: { $0.lowercased().hasPrefix("palette:") }) else {
            return fallback
        }
        let entries = line.dropFirst("palette:".count).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let lumas = entries.compactMap { hex -> UInt8? in
            guard hex.count == 6, let v = UInt32(hex, radix: 16) else { return nil }
            let r = Double(v >> 16 & 0xFF), g = Double(v >> 8 & 0xFF), b = Double(v & 0xFF)
            return UInt8(min(255, (0.299 * r + 0.587 * g + 0.114 * b).rounded()))
        }
        return lumas.count == 16 ? lumas : fallback
    }

    public static func decode(_ packets: [Packet], palette: [UInt8]) throws -> [SubtitleCaption] {
        let sorted = packets.sorted { $0.time < $1.time }
        var captions: [SubtitleCaption] = []
        for (n, packet) in sorted.enumerated() {
            guard let spu = try parse([UInt8](packet.data), palette: palette), !spu.bitmap.isBlank else { continue }
            let start = packet.time + spu.startDelay
            let end: Double
            if let stop = spu.stopDelay { end = packet.time + stop }
            else if let d = packet.duration { end = packet.time + d }
            else if n + 1 < sorted.count { end = sorted[n + 1].time }
            else { end = start + lastCaptionSeconds }
            captions.append(SubtitleCaption(start: start, end: max(end, start + 0.1), isForced: spu.forced, bitmap: spu.bitmap))
        }
        return captions
    }

    struct SPU { var startDelay: Double; var stopDelay: Double?; var forced: Bool; var bitmap: SubtitleBitmap }

    static func parse(_ b: [UInt8], palette: [UInt8]) throws -> SPU? {
        func u16(_ i: Int) -> Int { Int(b[i]) << 8 | Int(b[i + 1]) }
        guard b.count >= 4 else { throw SubtitleDecodeError.malformed("short SPU") }
        let controlStart = u16(2)
        guard controlStart + 4 <= b.count else { throw SubtitleDecodeError.malformed("SPU control offset out of range") }

        var startDelay: Double?, stopDelay: Double?, forced = false
        var colors = [0, 1, 2, 3], alphas = [0, 15, 15, 15]
        var area: (x1: Int, x2: Int, y1: Int, y2: Int)?
        var fieldOffsets: (Int, Int)?

        var seq = controlStart
        var visited = Set<Int>()
        while seq + 4 <= b.count, visited.insert(seq).inserted {
            let delay = Double(u16(seq)) * 1024 / 90_000
            let next = u16(seq + 2)
            var p = seq + 4
            commands: while p < b.count {
                let cmd = b[p]; p += 1
                switch cmd {
                case 0x00: forced = true; startDelay = startDelay ?? delay
                case 0x01: startDelay = startDelay ?? delay
                case 0x02: stopDelay = delay
                case 0x03:
                    guard p + 2 <= b.count else { break commands }
                    // Nibbles: emphasis2, emphasis1, pattern, background → pixel values 3, 2, 1, 0.
                    colors = [Int(b[p + 1] & 0xF), Int(b[p + 1] >> 4), Int(b[p] & 0xF), Int(b[p] >> 4)]
                    p += 2
                case 0x04:
                    guard p + 2 <= b.count else { break commands }
                    alphas = [Int(b[p + 1] & 0xF), Int(b[p + 1] >> 4), Int(b[p] & 0xF), Int(b[p] >> 4)]
                    p += 2
                case 0x05:
                    guard p + 6 <= b.count else { break commands }
                    area = (Int(b[p]) << 4 | Int(b[p + 1]) >> 4, (Int(b[p + 1]) & 0xF) << 8 | Int(b[p + 2]),
                            Int(b[p + 3]) << 4 | Int(b[p + 4]) >> 4, (Int(b[p + 4]) & 0xF) << 8 | Int(b[p + 5]))
                    p += 6
                case 0x06:
                    guard p + 4 <= b.count else { break commands }
                    fieldOffsets = (u16(p), u16(p + 2))
                    p += 4
                case 0x07:
                    guard p + 2 <= b.count else { break commands }
                    p += max(2, u16(p))
                case 0xFF:
                    break commands
                default:
                    throw SubtitleDecodeError.malformed("unknown SPU command \(cmd)")
                }
            }
            if next == seq { break }
            seq = next
        }

        guard let area, let fieldOffsets, area.x2 >= area.x1, area.y2 >= area.y1 else { return nil }
        let width = area.x2 - area.x1 + 1, height = area.y2 - area.y1 + 1
        guard width <= 1920, height <= 1080 else { throw SubtitleDecodeError.malformed("SPU area too large") }

        var bitmap = SubtitleBitmap(width: width, height: height)
        let entries = (0..<4).map { v -> (luma: UInt8, alpha: UInt8) in
            (palette[colors[v] & 0xF], UInt8(alphas[v] * 17))
        }
        for (field, offset) in [fieldOffsets.0, fieldOffsets.1].enumerated() {
            var reader = NibbleReader(bytes: b, position: offset, end: controlStart)
            var y = field
            while y < height, !reader.atEnd {
                var x = 0
                while x < width, !reader.atEnd {
                    var v = reader.next()
                    if v < 0x4 { v = v << 4 | reader.next()
                        if v < 0x10 { v = v << 4 | reader.next()
                            if v < 0x40 { v = v << 4 | reader.next() } } }
                    let count = v >> 2 == 0 ? width - x : v >> 2
                    let entry = entries[v & 3]
                    for _ in 0..<min(count, width - x) { bitmap[x, y] = entry; x += 1 }
                }
                reader.alignToByte()
                y += 2
            }
        }
        return SPU(startDelay: startDelay ?? 0, stopDelay: stopDelay, forced: forced, bitmap: bitmap)
    }

    struct NibbleReader {
        let bytes: [UInt8]
        var position: Int
        let end: Int
        var high = true
        var atEnd: Bool { position >= min(end, bytes.count) }
        mutating func next() -> Int {
            guard !atEnd else { return 0 }
            let byte = bytes[position]
            if high { high = false; return Int(byte >> 4) }
            high = true; position += 1
            return Int(byte & 0xF)
        }
        mutating func alignToByte() { if !high { high = true; position += 1 } }
    }
}
