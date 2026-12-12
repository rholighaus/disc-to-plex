/// Picks the main feature from a disc's titles.
///
/// Default: the longest title. Obfuscated discs (Disney, Lionsgate) ship many
/// playlists of near-identical length; those are compared with TMDB's runtime,
/// and if that still leaves more than one, the user picks.
public enum MainTitleSelector {
    public enum Reason: String, Sendable, Equatable {
        case onlyCandidate      // a single long title
        case runtimeMatch       // the only candidate matching TMDB's runtime
        case closestRuntime     // clearly closest to TMDB's runtime
        case longest            // no TMDB runtime; longest by a clear margin
    }

    public enum Outcome: Sendable, Equatable {
        case selected(DiscTitle, Reason)
        /// Show a picker with these titles (best guess first).
        case ambiguous([DiscTitle])
        case noTitles
    }

    public struct Options: Sendable {
        /// Titles shorter than this are extras (unless nothing is longer).
        public var minimumFeatureSeconds = 20 * 60
        /// Titles within this of the longest count as candidates.
        public var candidateWindowSeconds = 5 * 60
        /// A candidate "matches" TMDB when within this many seconds (TMDB rounds to minutes
        /// and often disagrees with the disc by a minute or two).
        public var runtimeToleranceSeconds = 180
        /// The closest candidate wins outright if the runner-up is this much further away.
        public var decisiveMarginSeconds = 90
        /// Picker length.
        public var maxPickerEntries = 5

        public init() {}
    }

    public static func select(from titles: [DiscTitle], tmdbRuntimeMinutes: Int?, options: Options = Options()) -> Outcome {
        guard !titles.isEmpty else { return .noTitles }

        let distinct = dedupe(titles)
        let features = distinct.filter { $0.durationSeconds >= options.minimumFeatureSeconds && ($0.angle ?? 1) <= 1 }
        let pool = features.isEmpty ? distinct : features
        let longest = pool.map(\.durationSeconds).max()!

        var candidates = pool
            .filter { $0.durationSeconds >= longest - options.candidateWindowSeconds }
            .sorted(by: preferred)
        // Branching/commentary playlists interleave clip ranges; drop them if anything else remains.
        let linear = candidates.filter { !$0.hasInterleavedSegments }
        if !linear.isEmpty { candidates = linear }

        if let minutes = tmdbRuntimeMinutes, minutes > 0 {
            let target = minutes * 60
            func distance(_ t: DiscTitle) -> Int { abs(t.durationSeconds - target) }

            let matching = candidates.filter { distance($0) <= options.runtimeToleranceSeconds }
            if matching.count == 1 { return .selected(matching[0], .runtimeMatch) }
            if matching.count > 1 {
                return decide(matching.sorted { distance($0) < distance($1) }, distance: distance, options: options)
            }
            // Nothing near the longest matches: fake playlists can be longer than the film,
            // so look at every feature-length title.
            let wider = pool.filter { !$0.hasInterleavedSegments && distance($0) <= options.runtimeToleranceSeconds }
            if wider.count == 1 { return .selected(wider[0], .runtimeMatch) }
            if wider.count > 1 {
                return decide(wider.sorted { distance($0) < distance($1) }, distance: distance, options: options)
            }
            // Still nothing: TMDB may list another cut. Fall back to length.
        }

        if candidates.count == 1 { return .selected(candidates[0], .onlyCandidate) }

        // No runtime to compare with: longest wins only by a clear margin.
        let byLength = candidates   // already longest-first via `preferred`
        if byLength[0].durationSeconds - byLength[1].durationSeconds >= options.decisiveMarginSeconds {
            return .selected(byLength[0], .longest)
        }
        return .ambiguous(Array(byLength.prefix(options.maxPickerEntries)))
    }

    private static func decide(_ sorted: [DiscTitle], distance: (DiscTitle) -> Int, options: Options) -> Outcome {
        if sorted.count == 1 { return .selected(sorted[0], .closestRuntime) }
        if distance(sorted[1]) - distance(sorted[0]) >= options.decisiveMarginSeconds {
            return .selected(sorted[0], .closestRuntime)
        }
        return .ambiguous(Array(sorted.prefix(options.maxPickerEntries)))
    }

    /// Titles that play the same clips for the same time are the same film; keep the first.
    static func dedupe(_ titles: [DiscTitle]) -> [DiscTitle] {
        var seen = Set<String>()
        return titles.filter { title in
            guard !title.segmentMap.isEmpty else { return true }
            let key = "\(title.durationSeconds)|" + title.segmentMap.map(String.init).joined(separator: ",")
            return seen.insert(key).inserted
        }
    }

    /// Order among equals: more chapters, bigger, then lower index (MakeMKV lists the
    /// primary playlist first more often than not).
    static func preferred(_ a: DiscTitle, _ b: DiscTitle) -> Bool {
        if a.durationSeconds != b.durationSeconds { return a.durationSeconds > b.durationSeconds }
        if a.chapterCount != b.chapterCount { return a.chapterCount > b.chapterCount }
        if a.sizeBytes != b.sizeBytes { return a.sizeBytes > b.sizeBytes }
        return a.index < b.index
    }
}
