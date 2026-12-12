import Foundation

public struct SubtitleCue: Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var text: String

    public init(start: Double, end: Double, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}

public enum SRTWriter {
    /// Writes SubRip. Empty cues are dropped, identical neighbours merged, cues sorted,
    /// overlaps trimmed so players never show two at once, and very short cues
    /// stretched to a readable minimum where there is room.
    public static func write(_ cues: [SubtitleCue], minimumDuration: Double = 0.7) -> String {
        var cleaned: [SubtitleCue] = []
        for cue in cues.sorted(by: { $0.start < $1.start }) {
            let text = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, cue.end > cue.start else { continue }
            if var last = cleaned.last, last.text == text, cue.start - last.end < 0.25 {
                last.end = max(last.end, cue.end)
                cleaned[cleaned.count - 1] = last
                continue
            }
            cleaned.append(SubtitleCue(start: cue.start, end: cue.end, text: text))
        }
        for i in cleaned.indices {
            let limit = i + 1 < cleaned.count ? cleaned[i + 1].start : .infinity
            if cleaned[i].end - cleaned[i].start < minimumDuration {
                cleaned[i].end = min(cleaned[i].start + minimumDuration, limit)
            }
            if cleaned[i].end > limit { cleaned[i].end = limit }
        }
        return cleaned.enumerated().map { n, cue in
            "\(n + 1)\n\(timestamp(cue.start)) --> \(timestamp(cue.end))\n\(cue.text)\n"
        }.joined(separator: "\n")
    }

    static func timestamp(_ seconds: Double) -> String {
        let ms = max(0, Int((seconds * 1000).rounded()))
        let h = ms / 3_600_000, m = ms / 60_000 % 60, s = ms / 1000 % 60, f = ms % 1000
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, f)
    }
}

public enum SRTParser {
    /// Lenient SubRip parser (for OpenSubtitles downloads and sanity checks).
    public static func parse(_ text: String) -> [SubtitleCue] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\u{FEFF}", with: "")
        return normalized.components(separatedBy: "\n\n").compactMap { block in
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).filter { !$0.isEmpty }
            guard let timeIndex = lines.firstIndex(where: { $0.contains("-->") }) else { return nil }
            let parts = lines[timeIndex].components(separatedBy: "-->")
            guard parts.count == 2, let start = seconds(parts[0]), let end = seconds(parts[1]) else { return nil }
            let body = lines[(timeIndex + 1)...].joined(separator: "\n")
            return SubtitleCue(start: start, end: end, text: body)
        }
    }

    static func seconds(_ s: String) -> Double? {
        let t = s.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? ""
        let parts = t.replacingOccurrences(of: ".", with: ",").split(separator: ",")
        guard parts.count == 2, let ms = Double(parts[1]) else { return nil }
        let hms = parts[0].split(separator: ":").compactMap { Double($0) }
        guard hms.count == 3 else { return nil }
        return hms[0] * 3600 + hms[1] * 60 + hms[2] + ms / 1000
    }
}

/// Fixes the mistakes Vision makes on subtitle bitmaps (see docs/DECISIONS.md, Phase 0).
public enum OCRCleanup {
    public static func clean(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: true)
            .map { cleanLine(String($0)) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    /// Characters Vision returns for a ♪ at the start or end of a line.
    static let noteLookalikes: Set<Character> = ["♪", "♫", "¿", "J", "j", "f", "s", "/", "#", "*", "d", "D", "&", "%", "♩", "Ĵ"]

    static func cleanLine(_ raw: String) -> String {
        var line = raw.trimmingCharacters(in: .whitespaces)
        line = line.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)

        // "¿ Somewhere over the rainbow s" → "♪ Somewhere over the rainbow ♪".
        // Only when both ends look like notes and are separated by a space, so words
        // such as "s" in "It's" are never touched.
        if line.count >= 5, let first = line.first, let last = line.last,
           noteLookalikes.contains(first), noteLookalikes.contains(last),
           line.dropFirst().first == " ", line.dropLast().last == " " {
            line = "♪" + line.dropFirst().dropLast() + "♪"
        } else if let first = line.first, first == "♫" || first == "♩" {
            line = "♪" + line.dropFirst()
        }

        // "|" read for "I": "| think" → "I think", "|'m" → "I'm".
        line = line.replacingOccurrences(of: #"(^|(?<=[\s"(\-]))\|(?=[\s']|$)"#, with: "I", options: .regularExpression)
        // Lowercase l for capital I before a contraction: "l'm", "l'll", "l've", "l'd".
        line = line.replacingOccurrences(of: #"(^|(?<=[\s"(\-]))l(?='(m|ll|ve|d)\b)"#, with: "I", options: .regularExpression)
        // Curly quotes to straight, as most SRTs use.
        line = line.replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{201C}", with: "\"").replacingOccurrences(of: "\u{201D}", with: "\"")
        return line.trimmingCharacters(in: .whitespaces)
    }
}
