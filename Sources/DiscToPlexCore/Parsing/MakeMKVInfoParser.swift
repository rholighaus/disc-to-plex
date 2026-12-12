import Foundation

/// Parses the robot-mode output of `makemkvcon -r info disc:N`.
///
/// Line shapes: `CINFO:attr,code,"value"`, `TINFO:title,attr,code,"value"`,
/// `SINFO:title,stream,attr,code,"value"`. Attribute ids follow MakeMKV's
/// `apdefs.h` (`ap_ItemAttributeId`). The mapping below has to be checked against
/// real discs before it is relied on (see docs/DECISIONS.md).
public enum MakeMKVInfoParser {
    enum Attr {
        static let type = 1, name = 2, langCode = 3, codecShort = 6
        static let chapterCount = 8, duration = 9, diskSizeBytes = 11
        static let channelCount = 14, angleInfo = 15, sourceFileName = 16
        static let videoSize = 19, segmentsMap = 26, volumeName = 32
    }

    public static func parse(_ output: String) -> DiscInfo {
        var disc: [Int: String] = [:]
        var titles: [Int: [Int: String]] = [:]
        var streams: [Int: [Int: [Int: String]]] = [:]

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let tag = line[..<colon]
            let fields = splitFields(String(line[line.index(after: colon)...]))
            switch tag {
            case "CINFO" where fields.count >= 3:
                if let attr = Int(fields[0]) { disc[attr] = fields[2] }
            case "TINFO" where fields.count >= 4:
                if let t = Int(fields[0]), let attr = Int(fields[1]) { titles[t, default: [:]][attr] = fields[3] }
            case "SINFO" where fields.count >= 5:
                if let t = Int(fields[0]), let s = Int(fields[1]), let attr = Int(fields[2]) {
                    streams[t, default: [:]][s, default: [:]][attr] = fields[4]
                }
            default:
                continue
            }
        }

        let discTitles: [DiscTitle] = titles.keys.sorted().map { t in
            let a = titles[t]!
            let titleStreams = (streams[t] ?? [:]).sorted { $0.key < $1.key }.map(\.value)
            let videoSize = titleStreams.first { $0[Attr.type] == "Video" }
                .flatMap { $0[Attr.videoSize] }.flatMap(parseSize)
            let audioLanguages = titleStreams.filter { $0[Attr.type] == "Audio" }
                .map { Language($0[Attr.langCode]) }
            return DiscTitle(
                index: t,
                durationSeconds: a[Attr.duration].flatMap(parseDuration) ?? 0,
                sizeBytes: a[Attr.diskSizeBytes].flatMap { Int64($0) } ?? 0,
                chapterCount: a[Attr.chapterCount].flatMap { Int($0) } ?? 0,
                sourceFile: a[Attr.sourceFileName].flatMap { $0.isEmpty ? nil : $0 },
                segmentMap: a[Attr.segmentsMap].map(parseSegments) ?? [],
                angle: a[Attr.angleInfo].flatMap { Int($0) },
                videoSize: videoSize,
                audioLanguages: audioLanguages
            )
        }

        let typeText = disc[Attr.type]?.lowercased() ?? ""
        var kind: DiscKind = typeText.contains("blu-ray") ? .bluray : typeText.contains("dvd") ? .dvd : .unknown
        if kind == .bluray, discTitles.contains(where: { ($0.videoSize?.width ?? 0) >= 3840 }) {
            kind = .uhd
        }

        return DiscInfo(
            kind: kind,
            name: disc[Attr.name].flatMap { $0.isEmpty ? nil : $0 },
            volumeLabel: disc[Attr.volumeName].flatMap { $0.isEmpty ? nil : $0 },
            titles: discTitles
        )
    }

    /// Splits a comma-separated field list where values may be double-quoted and contain commas.
    static func splitFields(_ s: String) -> [String] {
        var fields: [String] = []
        var current = ""
        var inQuotes = false
        var chars = s.makeIterator()
        while let c = chars.next() {
            switch c {
            case "\"" where inQuotes:
                inQuotes = false
            case "\"" where current.isEmpty:
                inQuotes = true
            case "," where !inQuotes:
                fields.append(current)
                current = ""
            default:
                current.append(c)
            }
        }
        fields.append(current)
        return fields
    }

    /// "1:39:03" → 5943. Also accepts "39:03".
    static func parseDuration(_ s: String) -> Int? {
        let parts = s.split(separator: ":").map { Int($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
    }

    static func parseSize(_ s: String) -> (width: Int, height: Int)? {
        let parts = s.split(separator: "x").compactMap { Int($0) }
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }

    /// "1,2,3" or ranges such as "100-103,110" → [100, 101, 102, 103, 110].
    static func parseSegments(_ s: String) -> [Int] {
        s.split(separator: ",").flatMap { part -> [Int] in
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            let bounds = trimmed.split(separator: "-").compactMap { Int($0) }
            if bounds.count == 2, bounds[0] <= bounds[1], bounds[1] - bounds[0] < 10_000 {
                return Array(bounds[0]...bounds[1])
            }
            return Int(trimmed).map { [$0] } ?? []
        }
    }
}
