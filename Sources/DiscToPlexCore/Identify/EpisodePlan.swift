import Foundation

/// Which disc titles become which episodes, as shown in the confirm window. Starts from
/// `EpisodeFinder`'s guess; the user can tick titles, renumber all or change one.
public struct EpisodePlan: Sendable, Equatable {
    public struct Row: Sendable, Equatable, Identifiable {
        public var title: DiscTitle
        public var role: EpisodeFinder.Role
        public var included: Bool
        /// Meaningful while included.
        public var number: Int
        public var id: Int { title.index }
    }

    public private(set) var rows: [Row]
    public private(set) var first: Int
    /// What the library already has, by episode number.
    public private(set) var inLibrary: [Int: [LibraryCopy]] = [:]
    private var choices: [Int: ExistingChoice] = [:]

    public init(titles: [DiscTitle], first: Int = 1) {
        rows = EpisodeFinder.sort(titles).map { Row(title: $0.title, role: $0.role, included: $0.role == .episode, number: 0) }
        self.first = first
        renumber()
    }

    public mutating func setFirst(_ number: Int) {
        first = max(number, 0)
        renumber()
    }

    public mutating func setIncluded(_ id: Int, _ included: Bool) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[i].included = included
        renumber()
    }

    /// Forgets earlier choices: they were for another season or library.
    public mutating func setInLibrary(_ copies: [Int: [LibraryCopy]]) {
        inLibrary = copies
        choices = [:]
    }

    /// For an episode the library already has; skipped unless the user wants otherwise.
    public func choice(for number: Int) -> ExistingChoice { choices[number] ?? .skip }

    public mutating func choose(_ choice: ExistingChoice, for number: Int) { choices[number] = choice }

    private func isRipped(_ row: Row) -> Bool {
        row.included && (inLibrary[row.number]?.isEmpty ?? true || choice(for: row.number) != .skip)
    }

    /// Changes one episode only.
    public mutating func setNumber(_ id: Int, _ number: Int) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[i].number = number
    }

    private mutating func renumber() {
        var next = first
        for i in rows.indices where rows[i].included {
            rows[i].number = next
            next += 1
        }
    }

    /// Why this can't be ripped yet; nil when it can.
    public func problem(in season: [TMDBEpisode]) -> String? {
        let numbers = rows.filter(\.included).map(\.number)
        if numbers.isEmpty { return "Tick at least one episode." }
        if let twice = numbers.first(where: { n in numbers.filter { $0 == n }.count > 1 }) { return "Episode \(twice) is used twice." }
        if let missing = numbers.first(where: { n in !season.contains { $0.episodeNumber == n } }) {
            return "TMDB has no episode \(missing) in this season."
        }
        if !rows.contains(where: isRipped) { return "You already have these episodes." }
        return nil
    }

    /// In disc order; empty while there is a problem.
    public func picks(in season: [TMDBEpisode]) -> [EpisodePick] {
        guard problem(in: season) == nil else { return [] }
        return rows.filter(isRipped).compactMap { row in
            season.first { $0.episodeNumber == row.number }.map { EpisodePick(title: row.title, episode: $0, existing: choice(for: row.number)) }
        }
    }

    /// Disc 2 usually goes on where disc 1 ended: a guess from this disc's number of episodes.
    public static func firstGuess(disc: Int?, onDisc: Int, inSeason: Int) -> Int {
        guard let disc, disc > 1, onDisc > 0 else { return 1 }
        let guess = (disc - 1) * onDisc + 1
        return guess <= inSeason ? guess : 1
    }
}

public struct EpisodePick: Sendable, Equatable {
    public var title: DiscTitle
    public var episode: TMDBEpisode
    public var existing: ExistingChoice
    public init(title: DiscTitle, episode: TMDBEpisode, existing: ExistingChoice = .skip) {
        self.title = title
        self.episode = episode
        self.existing = existing
    }
}

extension EpisodeFinder {
    /// Whether to offer the series window first: the label says so, or the disc looks like it.
    /// Film discs may hide the film among many long lookalikes, or carry a few short extras.
    public static func looksLikeSeries(_ titles: [DiscTitle], label: SeriesQuery?) -> Bool {
        if label?.isClearlySeries == true { return true }
        let entries = sort(titles)
        let episodes = entries.filter { $0.role == .episode }.map(\.title.durationSeconds)
        guard let longest = episodes.max() else { return false }
        if entries.contains(where: { $0.role == .playAll }) { return episodes.count >= 2 && episodes.sorted()[episodes.count / 2] <= 70 * 60 }
        let longestOther = entries.filter { $0.role == .possibleEpisode }.map(\.title.durationSeconds).max() ?? 0
        return episodes.count >= 3 && longest <= 70 * 60 && Double(episodes.reduce(0, +)) >= 1.5 * Double(longestOther)
    }
}
