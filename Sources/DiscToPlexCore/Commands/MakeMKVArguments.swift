import Foundation

/// `makemkvcon` command lines (robot mode). Verified against MakeMKV 2.1.0, see docs/DECISIONS.md.
public enum MakeMKVArguments {
    public enum Source: Sendable, Equatable {
        /// OS device, e.g. `/dev/rdisk4`.
        case device(String)
        /// A folder holding VIDEO_TS or BDMV (disc backups, test images).
        case folder(String)
        case iso(String)

        public var argument: String {
            switch self {
            case .device(let d): return "dev:\(d)"
            case .folder(let f): return "file:\(f)"
            case .iso(let i): return "iso:\(i)"
            }
        }
    }

    /// Read-only scan. `--minlength` hides titles shorter than this (seconds), as the GUI does.
    public static func info(_ source: Source, minimumTitleSeconds: Int = 120) -> [String] {
        ["-r", "--progress=-same", "--noscan", "--minlength=\(minimumTitleSeconds)", "info", source.argument]
    }

    /// Rips one title into `outputFolder` (MakeMKV picks the file name).
    public static func rip(_ source: Source, titleIndex: Int, outputFolder: String, minimumTitleSeconds: Int = 120) -> [String] {
        ["-r", "--progress=-same", "--noscan", "--minlength=\(minimumTitleSeconds)", "mkv", source.argument, String(titleIndex), outputFolder]
    }
}

/// Robot-mode lines other than the disc info itself (that is `MakeMKVInfoParser`).
public enum MakeMKVRobotLine: Sendable, Equatable {
    /// `PRGT` — name of the whole operation.
    case totalTitle(String)
    /// `PRGC` — name of the current step.
    case currentTitle(String)
    /// `PRGV:current,total,max`.
    case progress(current: Double, total: Double)
    /// `MSG:code,flags,count,"message",…`.
    case message(code: Int, text: String)
    case other

    public static func parse(_ line: String) -> MakeMKVRobotLine {
        guard let colon = line.firstIndex(of: ":") else { return .other }
        let tag = line[..<colon]
        let fields = MakeMKVInfoParser.splitFields(String(line[line.index(after: colon)...]))
        switch tag {
        case "PRGT" where fields.count >= 3: return .totalTitle(fields[2])
        case "PRGC" where fields.count >= 3: return .currentTitle(fields[2])
        case "PRGV" where fields.count >= 3:
            guard let c = Double(fields[0]), let t = Double(fields[1]), let m = Double(fields[2]), m > 0 else { return .other }
            return .progress(current: c / m, total: t / m)
        case "MSG" where fields.count >= 4:
            return .message(code: Int(fields[0]) ?? 0, text: fields[3])
        default: return .other
        }
    }

}
