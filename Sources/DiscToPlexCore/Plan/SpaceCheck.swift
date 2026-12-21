/// Whether the working folder's disk can hold another disc.
public enum SpaceCheck {
    /// Kept free on top of the estimate: subtitles, temporary files, macOS itself.
    public static let margin: Int64 = 2_000_000_000

    /// Bytes that must be free before ripping a title of `titleBytes`: the rip, its encode,
    /// and the encodes of films already ripped (`unencodedRips`, their rip sizes). An encode
    /// is counted as large as its rip: true for a remux, an upper bound for HEVC.
    /// nil when the title's size is unknown.
    public static func bytesNeeded(titleBytes: Int64, unencodedRips: [Int64] = []) -> Int64? {
        guard titleBytes > 0 else { return nil }
        return 2 * titleBytes + unencodedRips.reduce(0, +) + margin
    }
}
