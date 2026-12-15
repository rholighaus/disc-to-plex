import Foundation

/// A search query derived from the disc's volume label or metadata name.
public struct TitleQuery: Sendable, Equatable {
    public var title: String
    /// A release year found at the end of the label, e.g. "AVATAR_2009".
    public var yearHint: Int?

    public init(title: String, yearHint: Int? = nil) {
        self.title = title
        self.yearHint = yearHint
    }
}

/// Turns labels such as "THE_DARK_KNIGHT_DISC_1" into "The Dark Knight".
public enum LabelCleaner {
    /// Picks the better source: a Blu-ray metadata name like "The Dark Knight" (mixed case,
    /// spaces) beats the volume label; otherwise the label is cleaned.
    public static func query(volumeLabel: String?, discName: String?, currentYear: Int) -> TitleQuery? {
        if let name = discName?.trimmingCharacters(in: .whitespaces), looksLikeProperTitle(name) {
            return clean(name, currentYear: currentYear, keepCase: true)
        }
        for candidate in [volumeLabel, discName].compactMap({ $0 }) where !isMeaningless(candidate) {
            if let q = clean(candidate, currentYear: currentYear), !q.title.isEmpty { return q }
        }
        return nil
    }

    public static func clean(_ label: String, currentYear: Int, keepCase: Bool = false) -> TitleQuery? {
        var text = label.replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: ".", with: " ")
        // "SHREK2" → "SHREK 2" (only a short trailing number glued to a word).
        text = text.replacingOccurrences(of: #"(?<=[A-Za-z]{3})(\d{1,2})$"#, with: " $1", options: .regularExpression)

        var tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return nil }

        // Strip noise from the end, repeatedly ("…_BD_DISC_1" → "…").
        var yearHint: Int?
        var changed = true
        while changed, tokens.count > 1 {
            changed = false
            let last = tokens[tokens.count - 1].uppercased()
            let previous = tokens.count > 1 ? tokens[tokens.count - 2].uppercased() : ""
            if noiseWords.contains(last) || noisePatterns.contains(where: { last.range(of: "^(?:\($0))$", options: .regularExpression) != nil }) {
                tokens.removeLast()
                changed = true
            } else if Int(last) != nil, last.count <= 2, discWords.contains(previous) {
                tokens.removeLast(2)   // "DISC 1", "SIDE 2"
                changed = true
            } else if yearHint == nil, let year = Int(last), last.count == 4, (1900...currentYear + 1).contains(year) {
                yearHint = year
                tokens.removeLast()
                changed = true
            }
        }
        guard !tokens.isEmpty else { return nil }

        let title = keepCase ? tokens.joined(separator: " ") : titleCase(tokens)
        return TitleQuery(title: title, yearHint: yearHint)
    }

    /// Labels that name no film: authoring defaults ("DVD_VIDEO") and codes such as
    /// "57032D1D2D3D4" (letters only as single characters among digits), or long digit
    /// strings. Searching TMDB for them only finds nonsense, so the search box stays empty.
    /// Short numbers stay ("1917", "300").
    public static func isMeaningless(_ label: String) -> Bool {
        let upper = label.uppercased()
        let compact = upper.filter { $0.isLetter || $0.isNumber }
        if compact.isEmpty || genericLabels.contains(compact) { return true }
        let hasDigit = compact.contains(where: \.isNumber)
        let hasWord = upper.range(of: "[A-Z]{2,}", options: .regularExpression) != nil
        if hasDigit && !hasWord && compact.contains(where: \.isLetter) { return true }
        if compact.allSatisfy(\.isNumber) && compact.count > 4 { return true }
        return false
    }

    /// Authoring-tool defaults, compared without separators.
    static let genericLabels: Set<String> = [
        "DVD", "DVDVIDEO", "DVDVOLUME", "DVDROM", "VIDEOTS", "VIDEO", "DISC", "DISK", "MOVIE",
        "BDROM", "BLURAY", "BDMV", "NONAME", "UNTITLED", "NEWVOLUME", "VOLUME", "CDROM",
    ]

    static func looksLikeProperTitle(_ s: String) -> Bool {
        guard !s.isEmpty, !s.contains("_") else { return false }
        return s.contains(where: \.isLowercase) && s.contains(" ")
    }

    static func titleCase(_ tokens: [String]) -> String {
        tokens.enumerated().map { i, raw in
            let upper = raw.uppercased()
            if romanNumerals.contains(upper) { return upper }
            let lower = raw.lowercased()
            if i > 0, i < tokens.count - 1, smallWords.contains(lower) { return lower }
            // Capitalise the first letter of each hyphen part: "X-MEN" → "X-Men".
            return lower.split(separator: "-", omittingEmptySubsequences: false)
                .map { $0.prefix(1).uppercased() + $0.dropFirst() }
                .joined(separator: "-")
        }.joined(separator: " ")
    }

    static let noiseWords: Set<String> = [
        "BD", "BLURAY", "BLU-RAY", "BLU", "RAY", "BR", "DVD", "UHD", "4K", "HD", "HDR",
        "2160P", "1080P", "1080I", "720P", "576I", "480I",
        "WS", "FS", "WIDESCREEN", "FULLSCREEN", "PAL", "NTSC",
        "SE", "CE", "EE", "UE", "SPECIAL", "EDITION", "COLLECTORS", "EXTENDED", "UNRATED",
        "THEATRICAL", "REMASTERED", "ANNIVERSARY", "DELUXE", "LIMITED",
        "US", "UK", "EU", "GB", "DE", "FR",
        "DISC", "DISK",
    ]

    static let discWords: Set<String> = ["DISC", "DISK", "D", "CD", "DVD", "BD", "SIDE"]  // not VOL or PART: "Kill Bill Vol 2"

    /// Whole-token patterns.
    static let noisePatterns: [String] = [
        #"D\d{1,2}"#,                        // D1
        #"(DISC|DISK|CD|DVD|BD)\d{1,2}"#,
        #"R[0-9]"#,                           // region code
        #"\d{1,2}X\d{1,2}"#,                  // 16X9, 4X3
        #"S[12]"#,                            // side 1/2
    ]

    static let smallWords: Set<String> = ["a", "an", "the", "and", "of", "in", "on", "at", "to", "for", "or", "but", "vs", "nor", "from", "with"]
    static let romanNumerals: Set<String> = ["II", "III", "IV", "VI", "VII", "VIII", "IX", "XI", "XII"]
}
