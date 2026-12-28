import DiscToPlexCore
import Foundation

/// Finds what the library already has. Only reads.
public enum LibraryFinder {
    /// Copies of each item, by `LibraryItem.id`; items without any are left out. Blocks on a
    /// slow share, so call it through `find`. Throws when a folder that is there can't be read:
    /// "nothing found" must never mean "couldn't look".
    static func files(for items: [LibraryItem], root: URL, settings: Settings) throws -> [String: [LibraryCopy]] {
        let fm = FileManager.default
        func list(_ path: String) throws -> [String] {
            do { return try fm.contentsOfDirectory(atPath: root.appending(path: path).path) }
            catch CocoaError.fileReadNoSuchFile where !path.isEmpty { return [] }     // no film or series yet
        }
        func isFolder(_ path: String) -> Bool {
            var folder: ObjCBool = false
            return fm.fileExists(atPath: root.appending(path: path).path, isDirectory: &folder) && folder.boolValue
        }
        var found: [String: [LibraryCopy]] = [:]
        var listings: [String: [String]] = [:]       // one look at each folder, however many items
        func names(_ path: String) throws -> [String] {
            if let known = listings[path] { return known }
            let new = try list(path)
            listings[path] = new
            return new
        }
        for item in items {
            // "Movies/", "TV Shows/" or the root itself.
            let depth = item.isEpisode ? 3 : 2
            let top = item.videoPath(settings).split(separator: "/").dropLast(depth).map { "\($0)/" }.joined()
            var paths: [String] = []
            for folder in try names(top) where LibraryMatch.isFolder(folder, of: item) {
                let inside = try names(top + folder)
                switch item {
                case .film:
                    paths += inside.filter(LibraryMatch.mayBeFilm).map { "\(top)\(folder)/\($0)" }
                case .episode(_, let e):
                    let isWanted = { (name: String) in LibraryMatch.mayBeFilm(name) && LibraryMatch.isEpisode(name, season: e.seasonNumber, number: e.episodeNumber) }
                    paths += inside.filter(isWanted).map { "\(top)\(folder)/\($0)" }
                    for season in inside where !LibraryMatch.mayBeFilm(season) && !season.hasPrefix(".") && isFolder("\(top)\(folder)/\(season)") {
                        paths += try names("\(top)\(folder)/\(season)").filter(isWanted).map { "\(top)\(folder)/\(season)/\($0)" }
                    }
                }
            }
            // The app's own path, even if a folder couldn't be listed.
            let own = item.videoPath(settings)
            if !paths.contains(own), fm.fileExists(atPath: root.appending(path: own).path) { paths.append(own) }
            let copies = Set(paths).sorted().compactMap { path -> LibraryCopy? in
                guard let a = try? fm.attributesOfItem(atPath: root.appending(path: path).path), a[.type] as? FileAttributeType == .typeRegular else { return nil }
                return LibraryCopy(path: path, sizeBytes: (a[.size] as? Int64) ?? 0)
            }
            if !copies.isEmpty { found[item.id] = copies }
        }
        return found
    }

    public static func find(_ items: [LibraryItem], root: URL, settings: Settings) async throws -> [String: [LibraryCopy]] {
        try await BackgroundWork.run(on: BackgroundWork.files) { try files(for: items, root: root, settings: settings) }
    }

    /// Resolution, format and sound of a file; nil when it can't be read.
    public static func inspect(_ file: URL, runner: ProcessRunning = SystemProcessRunner(), tools: ToolLocator = ToolLocator()) async -> MediaInfo? {
        guard let probe = try? await runner.runChecked(tools.locate(.ffprobe), arguments: FFmpegArguments.probe(input: file.path)) else { return nil }
        return try? FFProbeParser.parse(Data(probe.stdout.utf8))
    }
}

extension JobServices {
    /// What the library has of these films (or episodes), with their quality. nil when the
    /// library can't be reached or read; connecting is silent.
    public func libraryCopies(of items: [LibraryItem]) async -> [String: [LibraryCopy]]? {
        guard let first = items.first else { return [:] }
        guard let place = first.isEpisode ? tvDestination : destination, let root = try? await place.root(),
              let found = try? await LibraryFinder.find(items, root: root, settings: config.settings) else { return nil }
        // A few at a time: each opens a file on the share.
        let wanted = found.flatMap { id, copies in copies.indices.map { (id, $0, root.appending(path: copies[$0].path)) } }
        return await withTaskGroup(of: (String, Int, MediaInfo?).self) { group in
            var result = found, rest = wanted[...]
            for _ in 0..<4 { if let (id, i, url) = rest.popFirst() { group.addTask { (id, i, await LibraryFinder.inspect(url)) } } }
            for await (id, i, media) in group {
                result[id]?[i].media = media
                if !Task.isCancelled, let (id, i, url) = rest.popFirst() { group.addTask { (id, i, await LibraryFinder.inspect(url)) } }
            }
            return result
        }
    }
}
