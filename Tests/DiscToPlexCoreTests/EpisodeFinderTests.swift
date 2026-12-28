import Foundation
import Testing
@testable import DiscToPlexCore

@Suite("EpisodeFinder")
struct EpisodeFinderTests {
    func disc(_ name: String) throws -> DiscInfo {
        MakeMKVInfoParser.parse(try #require(String(data: fixture(name), encoding: .utf8)))
    }
    func t(_ index: Int, _ minutes: Double, _ playlist: String? = nil, segments: [Int] = [], size: Int64 = 0) -> DiscTitle {
        DiscTitle(index: index, durationSeconds: Int(minutes * 60), sizeBytes: size, sourceFile: playlist, segmentMap: segments)
    }
    func episodes(_ titles: [DiscTitle]) -> [Int] { EpisodeFinder.sort(titles).filter { $0.role == .episode }.map(\.title.index) }
    func role(_ index: Int, _ titles: [DiscTitle]) -> EpisodeFinder.Role? { EpisodeFinder.sort(titles).first { $0.title.index == index }?.role }

    /// Real DVD: "play all", a 73-minute first episode, three of 49 minutes, fragments.
    @Test func dvdWithPlayAll() throws {
        let titles = try disc("makemkv-dvd-series-playall.txt").titles
        #expect(titles.count == 8)
        #expect(episodes(titles) == [1, 2, 3, 4])
        #expect(role(0, titles) == .playAll && role(5, titles) == .extra)
    }

    /// Real Blu-ray: six episodes that MakeMKV lists backwards, and extras up to 12 minutes.
    @Test func blurayListedBackwards() throws {
        let info = try disc("makemkv-bluray-series.txt")
        let sorted = EpisodeFinder.sort(info.titles)
        #expect(sorted.count == 12 && Set(sorted.map(\.title.index)).count == 12)
        #expect(sorted.filter { $0.role == .episode }.map(\.title.sourceFile) == (0...5).map { "0000\($0).mpls" })
        #expect(sorted.filter { $0.role != .episode }.allSatisfy { $0.role == .extra })
        #expect(SeriesLabel.query(volumeLabel: info.volumeLabel, discName: info.name, currentYear: 2026)?.title == "Object Z")
    }

    @Test func blurayPlayAllGivesTheOrder() {
        let titles = [t(0, 90, "00001.mpls", segments: [12, 10, 11]), t(1, 30, "00002.mpls", segments: [10]),
                      t(2, 30, "00003.mpls", segments: [11]), t(3, 30, "00004.mpls", segments: [12]), t(4, 30, "00005.mpls", segments: [12])]
        #expect(episodes(titles) == [3, 1, 2])
        #expect(role(0, titles) == .playAll && role(4, titles) == .duplicate(of: 3))
    }

    /// 50 minutes = 25 + 25, but two more episodes are left over.
    @Test func aDoubleEpisodeIsNotPlayAll() {
        let titles = [t(0, 50), t(1, 25), t(2, 25), t(3, 25), t(4, 25)]
        #expect(episodes(titles) == [1, 2, 3, 4])
        #expect(role(0, titles) == .possibleEpisode)
    }

    @Test func twoEpisodesAndPlayAll() {
        let titles = [t(0, 90), t(1, 45.5), t(2, 44.5), t(3, 9)]
        #expect(episodes(titles) == [1, 2] && role(0, titles) == .playAll && role(3, titles) == .extra)
    }

    @Test func oneEpisodeAndNone() {
        #expect(episodes([t(0, 88), t(1, 6)]) == [0])
        #expect(EpisodeFinder.sort([]).isEmpty)
        #expect(episodes([t(0, 1)]) == [])
    }

    @Test func dvdDuplicatesNeedTheSameSize() {
        let titles = [t(0, 25, size: 900), t(1, 25, size: 800), t(2, 25, size: 900)]
        #expect(episodes(titles) == [0, 1] && role(2, titles) == .duplicate(of: 0))
    }

    @Test func aLongEpisodeBeatsShortExtras() {
        #expect(episodes([t(0, 90), t(1, 10), t(2, 11)]) == [0])
    }

    @Test func whatLooksLikeTV() throws {
        #expect(EpisodeFinder.looksLikeSeries(try disc("makemkv-dvd-series-playall.txt").titles, label: nil))
        #expect(EpisodeFinder.looksLikeSeries(try disc("makemkv-bluray-series.txt").titles, label: nil))
        #expect(!EpisodeFinder.looksLikeSeries(try disc("makemkv-bluray-obfuscated.txt").titles, label: nil))
        #expect(!EpisodeFinder.looksLikeSeries([t(0, 120), t(1, 20), t(2, 20), t(3, 21)], label: nil))   // a film with extras
        #expect(!EpisodeFinder.looksLikeSeries((0..<20).map { t($0, 100 + Double($0) / 10) }, label: nil)) // lookalike playlists
        #expect(EpisodeFinder.looksLikeSeries([t(0, 90)], label: SeriesQuery(title: "X", season: 1, isClearlySeries: true)))
    }
}

@Suite("EpisodePlan")
struct EpisodePlanTests {
    let season = (1...8).map { TMDBEpisode(id: $0, name: "E\($0)", seasonNumber: 1, episodeNumber: $0) }
    /// "Play all", four episodes, a short extra.
    let titles = [10_000, 2500, 2500, 2501, 2499, 300].enumerated().map { DiscTitle(index: $0.offset, durationSeconds: $0.element) }

    @Test func numbersFollowTheDisc() {
        var plan = EpisodePlan(titles: titles, first: 5)
        #expect(plan.picks(in: season).map(\.title.index) == [1, 2, 3, 4])
        #expect(plan.picks(in: season).map(\.episode.episodeNumber) == [5, 6, 7, 8])
        plan.setIncluded(2, false)
        #expect(plan.picks(in: season).map(\.episode.episodeNumber) == [5, 6, 7])
        plan.setFirst(1)
        #expect(plan.picks(in: season).map(\.episode.episodeNumber) == [1, 2, 3])
    }

    @Test func problemsBlockIt() {
        var plan = EpisodePlan(titles: titles)
        plan.setNumber(1, 2)
        #expect(plan.problem(in: season) == "Episode 2 is used twice." && plan.picks(in: season).isEmpty)
        plan.setNumber(2, 1)                          // swapped on purpose: fine
        #expect(plan.picks(in: season).map(\.episode.episodeNumber) == [2, 1, 3, 4])
        plan.setFirst(6)
        #expect(plan.problem(in: season) == "TMDB has no episode 9 in this season.")
        for id in 1...4 { plan.setIncluded(id, false) }
        #expect(plan.problem(in: season) == "Tick at least one episode.")
    }

    @Test func laterDiscsGoOn() {
        #expect(EpisodePlan.firstGuess(disc: 2, onDisc: 4, inSeason: 13) == 5)
        #expect(EpisodePlan.firstGuess(disc: 5, onDisc: 4, inSeason: 13) == 1)
        #expect(EpisodePlan.firstGuess(disc: nil, onDisc: 4, inSeason: 13) == 1)
        #expect(SeriesQuery(title: "Automan 2").discNumber(series: "Automan") == 2)
        #expect(SeriesQuery(title: "Babylon 5").discNumber(series: "Babylon 5") == nil)
    }

    @Test func episodeNamesAndSearch() {
        let item = LibraryItem.episode(TMDBSeries(id: 9, name: "Show", originalLanguage: "de", firstAirDate: "1983-12-15"), season[2])
        var s = Settings()
        s.tvDestination.moviesFolder = ""
        let path = item.videoPath(s)
        #expect(path == "Show (1983) {tmdb-9}/Season 01/Show (1983) - s01e03 - E3.mkv")
        #expect(item.scanFolder(videoPath: URL(filePath: "/lib/" + path)) == "Show (1983) {tmdb-9}")
        #expect(item.displayName == "Show s01e03 – E3" && item.id == "9-s01e03" && item.originalLanguage == Language("de"))
        #expect(item.subtitleQuery(hearingImpaired: false, foreignPartsOnly: false, movieHash: nil).episode == .init(season: 1, number: 3))
    }
}
