import Foundation
import Testing
@testable import DiscToPlexCore

@Suite("SeriesMigration")
struct SeriesMigrationTests {
    struct FakeTMDB: TMDBSeriesSearching {
        let known = [TMDBSeries(id: 77, name: "Sample: The Series", firstAirDate: "2011-02-06"), TMDBSeries(id: 88, name: "Hills & Dales", firstAirDate: "2012-05-28")]
        func searchSeries(name: String, year: Int?) async throws -> [TMDBSeries] { known.filter { $0.name == name } }
        func seriesDetails(id: Int) async throws -> TMDBSeries {
            guard let s = known.first(where: { $0.id == id }) else { throw CancellationError() }
            return s
        }
        func episodes(seriesID: Int, season: Int) async throws -> [TMDBEpisode] {
            (1...3).map { TMDBEpisode(id: $0, name: "Name \($0)", seasonNumber: season, episodeNumber: $0, runtime: 60) }
        }
    }

    let base = "Sample - The Series (2011) {tmdb-77}/Season 01/Sample - The Series (2011) - s01e0"

    func plex(_ number: Int, _ files: String..., id: Int? = 77, minutes: Int? = 45) -> PlexEpisode {
        PlexEpisode(series: "Sample", seriesID: id, season: 1, number: number, versions: files.map { ["/TV/" + $0] }, minutes: minutes)
    }

    func plan(_ episodes: [PlexEpisode], _ files: [String]) async -> [MigrationRow] {
        let facts = await SeriesMigration.facts(for: episodes, serverFolder: "/TV/", files: files, tmdb: FakeTMDB())
        return SeriesMigration.plan(episodes: episodes, facts: facts, serverFolder: "/TV/", files: files)
    }

    @Test func episodesGetTheAppsNamesAndSubtitlesGoAlong() async {
        let f = "Sample The Series (2011)/SAMPLE - S01e01"
        let rows = await plan([plex(1, f + ".MP4")], [f + ".MP4", f + ".en.srt", "Sample The Series (2011)/SAMPLE - S01e011.srt"])
        #expect(rows.map(\.status) == [.move, .move])
        #expect(Set(rows.map(\.target)) == [base + "1 - Name 1.mp4", base + "1 - Name 1.en.srt"])
    }

    @Test func whatIsRightStays() async {
        let f = base + "1 - Name 1.mkv"
        #expect(await plan([plex(1, f)], [f, base + "1 - Name 1.en.srt"]).isEmpty)
        #expect(SeriesMigration.unlisted([f, "new.mkv", "new.en.srt"], episodes: [plex(1, f)], serverFolder: "/TV") == ["new.mkv"])
    }

    @Test func doubtsAreForReview() async {
        func reason(_ e: [PlexEpisode], _ file: String, more: [String] = []) async -> String {
            let r = await plan(e, [file] + more).first { $0.source == file }
            return r?.status == .review ? r!.reason : "NOT FOR REVIEW"
        }
        let d = "Sample The Series (2011)/"
        #expect(await reason([plex(2, d + "x s01e01.mp4")], d + "x s01e01.mp4").contains("Plex takes it for season 1, episode 2"))
        #expect(await reason([plex(1, d + "x.mp4")], d + "x.mp4").contains("no episode number"))
        #expect(await reason([plex(1, d + "x s01e01.mp4", minutes: 20)], d + "x s01e01.mp4").contains("incomplete"))
        #expect(await reason([plex(1, d + "x s01e01.mp4", minutes: 120)], d + "x s01e01.mp4").contains("several in one"))
        #expect(await reason([plex(1, d + "x s01e01.mp4", d + "y s01e01.mp4")], d + "x s01e01.mp4", more: [d + "y s01e01.mp4"]).contains("2 files"))
        #expect(await reason([plex(1, d + "x s01e01e02.mp4"), plex(2, d + "x s01e01e02.mp4")], d + "x s01e01e02.mp4").contains("several episodes"))
        #expect(await reason([plex(9, d + "x s01e09.mp4")], d + "x s01e09.mp4").contains("TMDB has no season 1, episode 9"))
        #expect(await reason([plex(1, d + "x s01e01.mp4", id: 5)], d + "x s01e01.mp4").contains("couldn't be read"))
        #expect(await reason([plex(1, "Other/x s01e01.mp4")], "Other/x s01e01.mp4").contains("name differs"))
        #expect(await reason([plex(1, "Sample The Series (1983)/x s01e01.mp4")], "Sample The Series (1983)/x s01e01.mp4").contains("from 2011"))
        #expect(await reason([plex(1, d + "x s01e01.mp4")], d + "x s01e01.mp4", more: [base + "1 - Name 1.mp4"]).contains("already a file"))
    }

    /// Seen for real: one episode saved four times under different numbers.
    @Test func copiesUnderOtherNumbersAreForReview() async {
        let files = (1...3).map { "Sample The Series (2011)/x s01e0\($0).mp4" }
        let episodes = (1...3).map { plex($0, files[$0 - 1]) }
        let facts = await SeriesMigration.facts(for: episodes, serverFolder: "/TV", files: files, tmdb: FakeTMDB())
        let rows = SeriesMigration.plan(episodes: episodes, facts: facts, serverFolder: "/TV", files: files, sizes: [files[0]: 5, files[1]: 7, files[2]: 7])
        #expect(rows.map(\.status) == [.move, .review, .review])
        #expect(rows[1].reason == "Exactly as large as x s01e03.mp4: probably the same episode")
    }

    /// Plex passes over "Part 1"; the plan still suggests a name, for someone to confirm.
    @Test func unlistedFilesGetASuggestion() async throws {
        let rows = await plan([], ["Hills & Dales/Hills & Dales Part 1.mp4", "loose.mp4"])
        let part = try #require(rows.first { $0.source.hasPrefix("Hills") })
        #expect(part.status == .review && part.target == "Hills & Dales (2012) {tmdb-88}/Season 01/Hills & Dales (2012) - s01e01 - Name 1.mp4")
        #expect(part.reason.contains("doesn't list") && part.reason.contains("guess"))
        #expect(rows.first { $0.source == "loose.mp4" }?.target == "")
    }

    @Test func seriesPlansAreNotFilmPlans() throws {
        let row = MigrationRow(status: .move, source: "S/a s01e01.mp4", target: "S (1) {tmdb-1}/Season 01/a.mp4", plexTitle: "S", year: 1, tmdbID: 1)
        let text = MigrationFile.encode([row], series: true)
        #expect(MigrationFile.isForSeries(text) && !MigrationFile.isForSeries(MigrationFile.encode([row])))
        #expect(try MigrationFile.decode(text) == [row])
        #expect(throws: MigrationFile.ParseError.self) { try MigrationFile.decode(MigrationFile.encode([row])) }
        for (from, to) in [("../a.mp4", "A/B/c.mp4"), ("/a.mp4", "A/B/c.mp4"), ("a.mp4", "A/../c.mp4"), ("a.mp4", "A/c.mp4")] {
            #expect(throws: MigrationFile.ParseError.self) { try MigrationFile.decode(MigrationFile.encode([.init(status: .move, source: from, target: to)], series: true)) }
        }
        #expect(MigrationUndoLog.isForSeries([("a", "A/B/c.mp4")]) && !MigrationUndoLog.isForSeries([("a", "A/c.mp4")]))
    }
}
