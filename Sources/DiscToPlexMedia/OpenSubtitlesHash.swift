import Foundation

/// The OpenSubtitles "moviehash": file size plus the sum of the 64-bit little-endian
/// words of the first and last 64 KiB, modulo 2^64, as 16 hex digits.
public enum OpenSubtitlesHash {
    static let chunk = 65_536

    public static func hash(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        let head = try handle.read(upToCount: chunk) ?? Data()
        try handle.seek(toOffset: size > UInt64(chunk) ? size - UInt64(chunk) : 0)
        let tail = try handle.read(upToCount: chunk) ?? Data()
        return hash(size: size, head: head, tail: tail)
    }

    public static func hash(size: UInt64, head: Data, tail: Data) -> String {
        var sum = size
        for data in [head, tail] {
            let bytes = [UInt8](data)
            var i = 0
            while i + 8 <= bytes.count {
                var word: UInt64 = 0
                for k in 0..<8 { word |= UInt64(bytes[i + k]) << (8 * UInt64(k)) }
                sum = sum &+ word
                i += 8
            }
        }
        return String(format: "%016llx", sum)
    }
}
