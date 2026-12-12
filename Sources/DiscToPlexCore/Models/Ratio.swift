/// A ratio such as an aspect ratio ("16:9") or sample aspect ratio ("32:27").
public struct Ratio: Hashable, Sendable, Codable, CustomStringConvertible {
    public let numerator: Int
    public let denominator: Int

    public init?(numerator: Int, denominator: Int) {
        guard numerator > 0, denominator > 0 else { return nil }
        self.numerator = numerator
        self.denominator = denominator
    }

    /// Parses "a:b" or "a/b". Returns nil for "0:1", "N/A" and other non-ratios.
    public init?(_ string: String?) {
        guard let string else { return nil }
        let parts = string.split(whereSeparator: { $0 == ":" || $0 == "/" })
        guard parts.count == 2, let n = Int(parts[0]), let d = Int(parts[1]) else { return nil }
        self.init(numerator: n, denominator: d)
    }

    public var value: Double { Double(numerator) / Double(denominator) }
    public var isSquare: Bool { numerator == denominator }
    public var description: String { "\(numerator):\(denominator)" }
}
