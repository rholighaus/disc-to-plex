import Foundation

/// An ISO 639 language normalised to its alpha-3 *terminology* code ("deu", not "ger").
///
/// Disc and MKV metadata often use the bibliographic codes ("ger", "fre"), which
/// Foundation's `Locale.LanguageCode` does not recognise (verified on macOS 27),
/// so those are mapped first. TMDB uses alpha-2 codes, plus the non-standard "cn"
/// for Cantonese.
public struct Language: Hashable, Sendable, Codable, CustomStringConvertible {
    /// Lowercase alpha-3 terminology code, or "und" when unknown.
    public let code: String

    public static let undetermined = Language(normalized: "und")
    public static let english = Language(normalized: "eng")

    private init(normalized: String) { code = normalized }

    public init(_ raw: String?) {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        // MKV may carry IETF tags such as "en-GB"; keep the primary subtag.
        let primary = trimmed.split(separator: "-").first.map(String.init) ?? ""
        guard !primary.isEmpty else { self = .undetermined; return }
        let key = Self.aliases[primary] ?? primary
        let lc = Locale.LanguageCode(key)
        if lc.isISOLanguage, let alpha3 = lc.identifier(.alpha3) {
            code = alpha3
        } else {
            code = "und"
        }
    }

    public var isEnglish: Bool { code == "eng" }
    public var isKnown: Bool { code != "und" && code != "zxx" && code != "mul" }
    /// The alpha-2 code for file names such as `.en.srt`.
    public var alpha2: String? { Locale.LanguageCode(code).identifier(.alpha2) }
    public var description: String { code }

    /// Bibliographic → terminology codes (ISO 639-2/B → 639-2/T), plus TMDB quirks.
    static let aliases: [String: String] = [
        "alb": "sqi", "arm": "hye", "baq": "eus", "bur": "mya", "chi": "zho",
        "cze": "ces", "dut": "nld", "fre": "fra", "geo": "kat", "ger": "deu",
        "gre": "ell", "ice": "isl", "mac": "mkd", "mao": "mri", "may": "msa",
        "per": "fas", "rum": "ron", "slo": "slk", "tib": "bod", "wel": "cym",
        "cn": "zho",
    ]
}
