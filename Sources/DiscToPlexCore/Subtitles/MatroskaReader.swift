import Foundation

/// The packets of one track from a Matroska file.
public struct MatroskaTrack: Sendable, Equatable {
    public struct Block: Sendable, Equatable {
        /// Presentation time in seconds.
        public var time: Double
        /// From BlockGroup/BlockDuration, if present.
        public var duration: Double?
        public var data: Data
    }

    public var number: Int
    public var codecID: String
    public var codecPrivate: Data?
    public var blocks: [Block]
}

/// A minimal EBML/Matroska reader: enough to pull subtitle packets out of a file
/// written by `ffmpeg -map 0:N -c:s copy -f matroska`. Not a general demuxer:
/// laced blocks are rejected (ffmpeg does not lace subtitle tracks).
public enum MatroskaReader {
    public enum ReadError: Error, Equatable {
        case notMatroska
        case truncated
        case lacedBlock
        case trackNotFound
    }

    enum ID {
        static let ebml: UInt32 = 0x1A45DFA3, segment: UInt32 = 0x18538067
        static let info: UInt32 = 0x1549A966, timestampScale: UInt32 = 0x2AD7B1
        static let tracks: UInt32 = 0x1654AE6B, trackEntry: UInt32 = 0xAE
        static let trackNumber: UInt32 = 0xD7, codecID: UInt32 = 0x86, codecPrivate: UInt32 = 0x63A2
        static let cluster: UInt32 = 0x1F43B675, clusterTimestamp: UInt32 = 0xE7
        static let simpleBlock: UInt32 = 0xA3, blockGroup: UInt32 = 0xA0
        static let block: UInt32 = 0xA1, blockDuration: UInt32 = 0x9B
    }

    static let masters: Set<UInt32> = [ID.segment, ID.info, ID.tracks, ID.trackEntry, ID.cluster, ID.blockGroup]

    /// Reads `trackNumber`, or the first track when nil.
    public static func read(_ data: Data, trackNumber: Int? = nil) throws -> MatroskaTrack {
        let bytes = [UInt8](data)
        guard bytes.count >= 4, readID(bytes, 0)?.id == ID.ebml else { throw ReadError.notMatroska }

        var state = State()
        try walk(bytes, from: 0, to: bytes.count, state: &state)

        let wanted = trackNumber ?? state.tracks.first?.number
        guard let track = state.tracks.first(where: { $0.number == wanted }) else { throw ReadError.trackNotFound }
        // Multiply in integers first (ns), then divide once: 700 × 1 ms → exactly 0.7 s.
        let scale = Int64(clamping: state.timestampScale)
        func seconds(_ ticks: Int64) -> Double { Double(ticks * scale) / 1_000_000_000 }
        let blocks = state.blocks.filter { $0.track == track.number }.map {
            MatroskaTrack.Block(time: seconds($0.timestamp), duration: $0.duration.map(seconds), data: $0.payload)
        }
        return MatroskaTrack(number: track.number, codecID: track.codecID, codecPrivate: track.codecPrivate, blocks: blocks)
    }

    // MARK: - Walking

    struct TrackInfo { var number = 0; var codecID = ""; var codecPrivate: Data? }
    struct RawBlock { var track: Int; var timestamp: Int64; var duration: Int64?; var payload: Data }

    struct State {
        var timestampScale: UInt64 = 1_000_000
        var tracks: [TrackInfo] = []
        var currentTrack: TrackInfo?
        var clusterTimestamp: Int64 = 0
        var blocks: [RawBlock] = []
        var pendingGroup: (block: RawBlock?, duration: Int64?)?
    }

    static func walk(_ b: [UInt8], from start: Int, to end: Int, state: inout State) throws {
        var pos = start
        while pos < end {
            guard let (id, idLen) = readID(b, pos) else { throw ReadError.truncated }
            guard let (size, sizeLen) = readSize(b, pos + idLen) else { throw ReadError.truncated }
            let bodyStart = pos + idLen + sizeLen
            // Unknown size (live streams): extends to the parent's end.
            let bodyEnd = size.map { min(bodyStart + Int($0), end) } ?? end
            guard bodyStart <= end else { throw ReadError.truncated }

            if masters.contains(id) {
                if id == ID.trackEntry { state.currentTrack = TrackInfo() }
                if id == ID.blockGroup { state.pendingGroup = (nil, nil) }
                try walk(b, from: bodyStart, to: bodyEnd, state: &state)
                if id == ID.trackEntry, let t = state.currentTrack { state.tracks.append(t); state.currentTrack = nil }
                if id == ID.blockGroup, let group = state.pendingGroup, var block = group.block {
                    block.duration = group.duration
                    state.blocks.append(block)
                    state.pendingGroup = nil
                }
            } else {
                let body = Array(b[bodyStart..<bodyEnd])
                switch id {
                case ID.timestampScale: state.timestampScale = uint(body)
                case ID.trackNumber: state.currentTrack?.number = Int(uint(body))
                case ID.codecID: state.currentTrack?.codecID = String(decoding: body, as: UTF8.self).trimmingCharacters(in: .controlCharacters)
                case ID.codecPrivate: state.currentTrack?.codecPrivate = Data(body)
                case ID.clusterTimestamp: state.clusterTimestamp = Int64(uint(body))
                case ID.simpleBlock: state.blocks.append(try parseBlock(body, clusterTimestamp: state.clusterTimestamp))
                case ID.block: state.pendingGroup?.block = try parseBlock(body, clusterTimestamp: state.clusterTimestamp)
                case ID.blockDuration: state.pendingGroup?.duration = Int64(uint(body))
                default: break
                }
            }
            pos = bodyEnd
        }
    }

    static func parseBlock(_ body: [UInt8], clusterTimestamp: Int64) throws -> RawBlock {
        guard let (track, len) = readSize(body, 0), let trackNumber = track, body.count >= len + 3 else { throw ReadError.truncated }
        let relative = Int16(bitPattern: UInt16(body[len]) << 8 | UInt16(body[len + 1]))
        let flags = body[len + 2]
        guard flags & 0x06 == 0 else { throw ReadError.lacedBlock }
        return RawBlock(track: Int(trackNumber), timestamp: clusterTimestamp + Int64(relative), duration: nil,
                        payload: Data(body[(len + 3)...]))
    }

    // MARK: - EBML primitives

    /// Element ID: a variable-length integer with its length marker kept.
    static func readID(_ b: [UInt8], _ pos: Int) -> (id: UInt32, length: Int)? {
        guard pos < b.count, b[pos] != 0 else { return nil }
        let length = b[pos].leadingZeroBitCount + 1
        guard length <= 4, pos + length <= b.count else { return nil }
        var id: UInt32 = 0
        for i in 0..<length { id = id << 8 | UInt32(b[pos + i]) }
        return (id, length)
    }

    /// Data size: a variable-length integer with the marker removed. nil value = unknown size.
    static func readSize(_ b: [UInt8], _ pos: Int) -> (value: UInt64?, length: Int)? {
        guard pos < b.count, b[pos] != 0 else { return nil }
        let length = b[pos].leadingZeroBitCount + 1
        guard length <= 8, pos + length <= b.count else { return nil }
        var value = UInt64(b[pos] & (0xFF >> length))
        var allOnes = value == UInt64(0xFF >> length)
        for i in 1..<length {
            value = value << 8 | UInt64(b[pos + i])
            allOnes = allOnes && b[pos + i] == 0xFF
        }
        return (allOnes ? nil : value, length)
    }

    static func uint(_ body: [UInt8]) -> UInt64 {
        body.prefix(8).reduce(0) { $0 << 8 | UInt64($1) }
    }
}
