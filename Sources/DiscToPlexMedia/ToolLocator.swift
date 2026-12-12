import Foundation

public enum Tool: String, Sendable, CaseIterable {
    case ffmpeg, ffprobe, makemkvcon
}

public enum ToolError: Error, Equatable {
    case notFound(Tool, searched: [String])
}

/// Finds the external tools.
///
/// ffmpeg/ffprobe: bundled in the app (`Contents/Resources/bin`), else an environment
/// override, else Homebrew (development and tests only).
/// makemkvcon: inside MakeMKV.app, which the user installs; it is never bundled.
public struct ToolLocator: Sendable {
    let bundledDirectory: URL?
    let environment: [String: String]
    let fileExists: @Sendable (String) -> Bool

    public init(bundledDirectory: URL? = Bundle.main.resourceURL?.appending(path: "bin"),
                environment: [String: String] = ProcessInfo.processInfo.environment,
                fileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) {
        self.bundledDirectory = bundledDirectory
        self.environment = environment
        self.fileExists = fileExists
    }

    public func candidates(for tool: Tool) -> [String] {
        var paths: [String] = []
        if let override = environment["DISC_TO_PLEX_\(tool.rawValue.uppercased())"] { paths.append(override) }
        switch tool {
        case .ffmpeg, .ffprobe:
            if let bundled = bundledDirectory { paths.append(bundled.appending(path: tool.rawValue).path) }
            paths += ["/opt/homebrew/bin/\(tool.rawValue)", "/usr/local/bin/\(tool.rawValue)"]
        case .makemkvcon:
            let home = environment["HOME"] ?? NSHomeDirectory()
            paths += ["/Applications/MakeMKV.app/Contents/MacOS/makemkvcon",
                      "\(home)/Applications/MakeMKV.app/Contents/MacOS/makemkvcon"]
        }
        return paths
    }

    public func locate(_ tool: Tool) throws -> URL {
        let paths = candidates(for: tool)
        guard let found = paths.first(where: fileExists) else { throw ToolError.notFound(tool, searched: paths) }
        return URL(fileURLWithPath: found)
    }
}
