/// Sorts a TV disc's titles into episodes and the rest. Rules come from real discs
/// (docs/DECISIONS.md); the user checks the result before anything is ripped.
public enum EpisodeFinder {
    public enum Role: Sendable, Equatable {
        case episode
        /// Longer than the other episodes: a pilot, a double episode or a documentary.
        case possibleEpisode
        case playAll
        case duplicate(of: Int)
        case extra
    }

    public struct Entry: Sendable, Equatable {
        public var title: DiscTitle
        public var role: Role
    }

    static let shortestEpisode = 180
    /// Episodes of one series differ by adverts and credits, not by more than this.
    static let spread = 0.2

    /// Every title once, in the order the disc plays them.
    public static func sort(_ titles: [DiscTitle]) -> [Entry] {
        let ordered = titles.sorted(by: discOrder)
        var roles: [Int: Role] = [:]                      // by title index
        let hasPlaylists = titles.contains(where: isPlaylist)

        var candidates: [DiscTitle] = []
        for t in ordered {
            if let same = candidates.first(where: { isDuplicate(t, of: $0) }) {
                roles[t.index] = .duplicate(of: same.index)
            } else if t.durationSeconds < shortestEpisode || (hasPlaylists && !isPlaylist(t)) {
                roles[t.index] = .extra                   // loose clips next to playlists are never episodes
            } else {
                candidates.append(t)
            }
        }

        if let (all, parts) = playAll(in: candidates) {
            roles[all.index] = .playAll
            for t in candidates where t.index != all.index { roles[t.index] = .extra }
            for t in parts { roles[t.index] = .episode }
            // "Play all" knows the order best.
            let rank = Dictionary(uniqueKeysWithValues: parts.enumerated().map { ($1.index, $0) })
            var next = parts.makeIterator()
            let rest = ordered.map { rank[$0.index] == nil ? $0 : next.next()! }
            return rest.map { Entry(title: $0, role: roles[$0.index]!) }
        }

        let group = mainGroup(candidates)
        let longest = group.map(\.durationSeconds).max() ?? 0
        for t in candidates {
            roles[t.index] = group.contains { $0.index == t.index } ? .episode
                : t.durationSeconds > longest ? .possibleEpisode : .extra
        }
        return ordered.map { Entry(title: $0, role: roles[$0.index]!) }
    }

    // MARK: Rules

    /// MakeMKV may list playlists backwards, so Blu-rays go by playlist number.
    static func discOrder(_ a: DiscTitle, _ b: DiscTitle) -> Bool {
        if isPlaylist(a), isPlaylist(b), a.sourceFile != b.sourceFile { return a.sourceFile! < b.sourceFile! }
        if isPlaylist(a) != isPlaylist(b) { return isPlaylist(a) }
        return a.index < b.index
    }

    static func isPlaylist(_ t: DiscTitle) -> Bool { t.sourceFile?.lowercased().hasSuffix(".mpls") ?? false }

    /// The same clips again (Blu-ray), or the same length and size (DVD, whose segment
    /// numbers start again in every title).
    static func isDuplicate(_ a: DiscTitle, of b: DiscTitle) -> Bool {
        guard abs(a.durationSeconds - b.durationSeconds) <= 1 else { return false }
        if isPlaylist(a), isPlaylist(b) { return !a.segmentMap.isEmpty && a.segmentMap == b.segmentMap }
        return a.sizeBytes > 0 && a.sizeBytes == b.sizeBytes
    }

    /// The title that plays the others one after another, and those others in its order.
    static func playAll(in titles: [DiscTitle]) -> (DiscTitle, [DiscTitle])? {
        for all in titles.sorted(by: { $0.durationSeconds > $1.durationSeconds }) {
            let others = titles.filter { $0.index != all.index && $0.durationSeconds < all.durationSeconds }
            if let parts = partsByClips(all, others) ?? partsByLength(all, others) { return (all, parts) }
        }
        return nil
    }

    /// Blu-ray: its clips are the others' clips.
    private static func partsByClips(_ all: DiscTitle, _ others: [DiscTitle]) -> [DiscTitle]? {
        guard isPlaylist(all) else { return nil }
        let found = others.compactMap { t in position(of: t.segmentMap, in: all.segmentMap).map { (t, $0) } }.sorted { $0.1 < $1.1 }
        // No clip twice, and nearly everything covered.
        guard found.count >= 2, zip(found, found.dropFirst()).allSatisfy({ $0.1 + $0.0.segmentMap.count <= $1.1 }),
              Double(found.reduce(0) { $0 + $1.0.durationSeconds }) >= Double(all.durationSeconds) * 0.9 else { return nil }
        return found.map(\.0)
    }

    private static func position(of part: [Int], in whole: [Int]) -> Int? {
        guard !part.isEmpty, part.count < whole.count else { return nil }
        return (0...(whole.count - part.count)).first { Array(whole[$0..<($0 + part.count)]) == part }
    }

    /// Its length is the sum of titles that follow each other, with no other title as long as
    /// those left out (or a double episode would pass for "play all" of two others).
    private static func partsByLength(_ all: DiscTitle, _ others: [DiscTitle]) -> [DiscTitle]? {
        for start in others.indices {
            var sum = 0
            for end in start..<others.count {
                sum += others[end].durationSeconds
                let count = end - start + 1
                if sum > all.durationSeconds + count { break }
                guard count >= 2, abs(sum - all.durationSeconds) <= count else { continue }
                let parts = Array(others[start...end]), shortest = parts.map(\.durationSeconds).min()!
                let left = others[..<start] + others[(end + 1)...]
                if left.allSatisfy({ $0.durationSeconds < shortest }) { return parts }
            }
        }
        return nil
    }

    /// The titles of similar length that fill most of the disc.
    static func mainGroup(_ titles: [DiscTitle]) -> [DiscTitle] {
        titles.map { centre in
            titles.filter { Double(abs($0.durationSeconds - centre.durationSeconds)) <= Double(centre.durationSeconds) * spread }
        }
        // Similar titles count double, so a documentary doesn't beat two episodes; a long
        // episode still beats two short extras.
        .max { weight($0) < weight($1) } ?? []
    }

    private static func weight(_ t: [DiscTitle]) -> Int { t.reduce(0) { $0 + $1.durationSeconds } * (t.count > 1 ? 2 : 1) }
}
