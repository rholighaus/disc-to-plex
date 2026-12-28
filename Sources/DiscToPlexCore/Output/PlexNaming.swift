import Foundation

/// Plex movie naming: `Movies/Title (Year) {tmdb-ID}/Title (Year) {tmdb-ID}.mkv`
/// with sidecars `… {tmdb-ID}.en.srt`, `.en.sdh.srt`, `.en.forced.srt`.
/// An empty Movies folder means the film folders sit at the top of the destination.
public struct PlexNaming: Sendable, Equatable {
    public var moviesFolder: String

    public init(moviesFolder: String = "Movies") {
        self.moviesFolder = moviesFolder
    }

    /// "Title (Year) {tmdb-603}"; the year is left out when TMDB has none.
    public static func baseName(title: String, year: Int?, tmdbID: Int) -> String {
        let clean = sanitize(title)
        let yearPart = year.map { " (\($0))" } ?? ""
        return "\(clean)\(yearPart) {tmdb-\(tmdbID)}"
    }

    /// Path relative to the destination root.
    public func moviePath(title: String, year: Int?, tmdbID: Int) -> String {
        let base = Self.baseName(title: title, year: year, tmdbID: tmdbID)
        return "\(prefix)\(base)/\(base).mkv"
    }

    public func subtitlePath(title: String, year: Int?, tmdbID: Int, language: Language, kind: SubtitleKind) -> String {
        let base = Self.baseName(title: title, year: year, tmdbID: tmdbID)
        return "\(prefix)\(base)/\(base)\(Self.subtitleSuffix(language: language, kind: kind))"
    }

    static func subtitleSuffix(language: Language, kind: SubtitleKind) -> String {
        let lang = language.alpha2 ?? language.code
        switch kind {
        case .regular: return ".\(lang).srt"
        case .sdh: return ".\(lang).sdh.srt"
        case .forced: return ".\(lang).forced.srt"
        }
    }

    /// "Movies/" or "" when the films go straight into the destination.
    var prefix: String {
        let trimmed = moviesFolder.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "" : Self.sanitize(trimmed) + "/"
    }

    /// Makes a title safe for SMB/APFS paths and Plex's scanner.
    /// - ":" → " - " ("Mission: Impossible" → "Mission - Impossible")
    /// - "/" and "\" → "-"; `? * " < > |` and control characters removed
    /// - whitespace collapsed; leading/trailing spaces and trailing dots trimmed (SMB rejects them)
    /// - Unicode NFC, so names written from macOS match on Linux servers
    /// - at most 180 UTF-8 bytes, leaving room for the year, ID and suffixes within 255
    public static func sanitize(_ title: String) -> String {
        var s = title.precomposedStringWithCanonicalMapping
        s = s.replacingOccurrences(of: #"\s*:\s*"#, with: " - ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"[/\\]"#, with: "-", options: .regularExpression)
        s = s.replacingOccurrences(of: #"[?*"<>|]"#, with: "", options: .regularExpression)
        s = String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(Character.init))
        // Braces would confuse Plex's {tmdb-…} hint.
        s = s.replacingOccurrences(of: "{", with: "(").replacingOccurrences(of: "}", with: ")")
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        s = s.trimmingCharacters(in: .whitespaces)
        while s.hasSuffix(".") || s.hasSuffix(" ") { s.removeLast() }
        while s.hasPrefix(".") { s.removeFirst() }   // no hidden files
        while s.utf8.count > 180 { s.removeLast() }
        s = s.trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? "Untitled" : s
    }
}
