import Foundation

/// What a TV disc's label says: "FAWLTY_TOWERS_SERIES_2_DISC_1" → Fawlty Towers, season 2, disc 1.
public struct SeriesQuery: Sendable, Equatable {
    /// Empty when the label names only a season.
    public var title: String
    public var yearHint: Int?
    public var season: Int?
    public var disc: Int?
    /// The label says so in words ("SEASON 1", "S01D02"). A bare "S1" doesn't count: on film
    /// discs it means side 1.
    public var isClearlySeries: Bool

    public init(title: String, yearHint: Int? = nil, season: Int? = nil, disc: Int? = nil, isClearlySeries: Bool = false) {
        self.title = title
        self.yearHint = yearHint
        self.season = season
        self.disc = disc
        self.isClearlySeries = isClearlySeries
    }

    /// "Automan 1" → "Automan": a lone number at the end may be the disc's or the season's,
    /// or belong to the name ("Babylon 5"), so it is only dropped when the full title finds nothing.
    public var titleWithoutTrailingNumber: String? {
        guard let r = title.range(of: #"\s+\d{1,2}$"#, options: .regularExpression), r.lowerBound > title.startIndex else { return nil }
        return String(title[..<r.lowerBound])
    }

    /// The disc's number: as labelled, or a lone number at the end that isn't part of the
    /// chosen series' name.
    public func discNumber(series: String) -> Int? {
        if let disc { return disc }
        guard titleWithoutTrailingNumber != nil, let last = title.split(separator: " ").last,
              series.split(separator: " ").last != last else { return nil }
        return Int(last)
    }
}

public enum SeriesLabel {
    /// Prefers the disc's own name when that names the series; the season and disc number may
    /// come from either.
    public static func query(volumeLabel: String?, discName: String?, currentYear: Int) -> SeriesQuery? {
        let found = [discName, volumeLabel].compactMap { $0 }
            .filter { !LabelCleaner.isMeaningless($0) }
            .compactMap { parse($0, currentYear: currentYear) }
        guard !found.isEmpty else { return nil }
        // Same preference as for films: a proper name beats the volume label.
        let proper = discName.map { LabelCleaner.looksLikeProperTitle($0.trimmingCharacters(in: .whitespaces)) } ?? false
        let byPreference = proper ? found : found.reversed()
        var q = byPreference.first { !$0.title.isEmpty } ?? byPreference[0]
        q.season = q.season ?? found.lazy.compactMap(\.season).first
        q.disc = q.disc ?? found.lazy.compactMap(\.disc).first
        q.yearHint = q.yearHint ?? found.lazy.compactMap(\.yearHint).first
        q.isClearlySeries = found.contains(where: \.isClearlySeries)
        return q
    }

    public static func parse(_ label: String, currentYear: Int) -> SeriesQuery? {
        let text = label.replacingOccurrences(of: #"[_.,:\-\s]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }

        var season: Int?, clear = false
        var cut = text.endIndex
        for (pattern, isClear) in seasonPatterns {
            guard let match = firstMatch(pattern, in: text), let n = number(match.value) else { continue }
            season = n
            clear = isClear
            cut = match.start
            break
        }
        let disc = discPatterns.lazy.compactMap { firstMatch($0, in: text) }.first.flatMap { number($0.value) }

        // The title stands before the season; keep the original punctuation where nothing was cut.
        let before = cut == text.endIndex ? label : String(text[..<cut])
        let cleaned = LabelCleaner.clean(before.replacingOccurrences(of: #"(?i)[\s_]+the([\s_]+complete)?[\s_]*$"#, with: "", options: .regularExpression),
                                         currentYear: currentYear, keepCase: LabelCleaner.looksLikeProperTitle(before.trimmingCharacters(in: .whitespaces)) || (before.contains(where: \.isLowercase)))
        return SeriesQuery(title: cleaned?.title ?? "", yearHint: cleaned?.yearHint, season: season, disc: disc, isClearlySeries: clear)
    }

    private static let words = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]
    private static let ordinals = ["first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth"]

    /// In order of certainty; the group is the number.
    private static let seasonPatterns: [(String, Bool)] = {
        let word = words.joined(separator: "|"), ordinal = ordinals.joined(separator: "|")
        return [
            (#"\b(?:season|series|staffel|saison) ?(\d{1,2})(?=\b|d)"#, true),
            (#"\b(?:season|series) (\#(word))\b"#, true),
            (#"\b(?:the )?(?:complete )?(\#(ordinal)) (?:season|series)\b"#, true),
            (#"\bs(\d{1,2}) ?(?:d|disc|disk) ?\d{1,2}\b"#, true),
            (#"\bs(\d{1,2})\b"#, false),
        ]
    }()

    private static let discPatterns = [
        #"\b(?:disc|disk|dvd|bd|cd) ?(\d{1,2})\b"#,
        #"(?:\b|(?<=\d))d ?(\d{1,2})\b"#,
        "\\b(?:disc|disk) (\(words.joined(separator: "|")))\\b",
    ]

    private static func number(_ s: String) -> Int? {
        let lower = s.lowercased()
        return Int(s) ?? words.firstIndex(of: lower).map { $0 + 1 } ?? ordinals.firstIndex(of: lower).map { $0 + 1 }
    }

    private static func firstMatch(_ pattern: String, in text: String) -> (value: String, start: String.Index)? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let whole = Range(m.range, in: text), let group = Range(m.range(at: 1), in: text) else { return nil }
        return (String(text[group]), whole.lowerBound)
    }
}
