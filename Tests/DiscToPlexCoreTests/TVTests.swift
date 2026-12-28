import Foundation
import Testing
@testable import DiscToPlexCore

@Suite("TVNaming")
struct TVNamingTests {
    let naming = TVNaming()
    func episode(series: String = "Fawlty Towers", year: Int? = 1975, season: Int = 2, number: Int = 6, name: String = "Basil the Rat") -> TVNaming.Episode {
        .init(series: series, year: year, tmdbID: 2207, season: season, number: number, name: name)
    }

    @Test func episodeAndSubtitles() {
        let base = "TV Shows/Fawlty Towers (1975) {tmdb-2207}/Season 02/Fawlty Towers (1975) - s02e06 - Basil the Rat"
        #expect(naming.episodePath(episode()) == base + ".mkv")
        #expect(naming.subtitlePath(episode(), language: .english, kind: .regular) == base + ".en.srt")
        #expect(naming.subtitlePath(episode(), language: .english, kind: .sdh) == base + ".en.sdh.srt")
        #expect(naming.subtitlePath(episode(), language: .english, kind: .forced) == base + ".en.forced.srt")
    }

    @Test func emptyFolderSpecialsAndNoName() {
        #expect(TVNaming(folder: " ").episodePath(episode(year: nil, season: 0, number: 113, name: " "))
                == "Fawlty Towers {tmdb-2207}/Season 00/Fawlty Towers - s00e113.mkv")
    }

    @Test func unsafeCharacters() {
        #expect(TVNaming.baseName(episode(series: "CSI: Miami", year: 2002, season: 1, number: 1, name: "Who/What? Part 1..."))
                == "CSI - Miami (2002) - s01e01 - Who-What Part 1")
    }

    @Test func everyNameFitsTheFileSystem() {
        let long = episode(series: String(repeating: "Ä", count: 300), name: String(repeating: "é ", count: 300))
        for part in naming.subtitlePath(long, language: .english, kind: .forced).split(separator: "/") {
            #expect(part.utf8.count <= 255)
        }
        #expect(TVNaming.baseName(long).contains("s02e06 - é"))
    }
}

@Suite("SeriesLabel")
struct SeriesLabelTests {
    @Test(arguments: [
        ("FAWLTY_TOWERS_SERIES_2_DISC_1", "Fawlty Towers", 2, 1, true),
        ("FRIENDS_SEASON_10_D3", "Friends", 10, 3, true),
        ("BREAKING_BAD_S01_D02", "Breaking Bad", 1, 2, true),
        ("BREAKING_BAD_S1D2", "Breaking Bad", 1, 2, true),
        ("SHERLOCK_SEASON1", "Sherlock", 1, nil, true),
        ("DOWNTON_ABBEY_SERIES_THREE_DISC_TWO", "Downton Abbey", 3, 2, true),
        ("THE_WIRE_THE_COMPLETE_FIRST_SEASON", "The Wire", 1, nil, true),
        ("Game of Thrones: Season 4 - Disc 2", "Game of Thrones", 4, 2, true),
        ("THE_OFFICE_S2", "The Office", 2, nil, false),
        ("BAND_OF_BROTHERS_DISC_3", "Band of Brothers", nil, 3, false),
        ("SEASON_1_DISC_2", "", 1, 2, true),
        ("THE_DARK_KNIGHT", "The Dark Knight", nil, nil, false),
    ] as [(String, String, Int?, Int?, Bool)])
    func parses(label: String, title: String, season: Int?, disc: Int?, clear: Bool) throws {
        let q = try #require(SeriesLabel.parse(label, currentYear: 2026))
        #expect(q.title == title && q.season == season && q.disc == disc && q.isClearlySeries == clear, "\(q)")
    }

    /// Words in film titles that must not look like a season.
    @Test(arguments: ["A_SERIES_OF_UNFORTUNATE_EVENTS", "OPEN_SEASON", "THE_FIRST_WIVES_CLUB", "WORLD_SERIES_2004", "MISSION_IMPOSSIBLE_S1"])
    func filmsAreNotSeries(label: String) throws {
        #expect(try #require(SeriesLabel.parse(label, currentYear: 2026)).isClearlySeries == false)
    }

    @Test func combinesLabelAndDiscName() {
        #expect(SeriesLabel.query(volumeLabel: "GOT_S4_D2", discName: "Game of Thrones", currentYear: 2026)
                == SeriesQuery(title: "Game of Thrones", season: 4, disc: 2, isClearlySeries: true))
        #expect(SeriesLabel.query(volumeLabel: "DVD_VIDEO", discName: nil, currentYear: 2026) == nil)
    }
}

@Suite("TMDB series")
struct TMDBSeriesTests {
    // Shapes from TMDB's v3 documentation (2026-12-28); recheck against the live API.
    static let search = """
    {"page":1,"results":[
      {"id":2996,"name":"The Office","original_name":"The Office","original_language":"en","first_air_date":"2001-07-09","popularity":40.5,"poster_path":null,"origin_country":["GB"]},
      {"id":2316,"name":"The Office","original_name":"The Office","original_language":"en","first_air_date":"2005-03-24","popularity":300.1,"poster_path":"/a.jpg","origin_country":["US"]}
    ],"total_pages":1,"total_results":2}
    """
    static func details(_ id: Int) -> String {
        let last = id == 2996 ? 2 : 9
        let seasons = (0...last).map { #"{"season_number":\#($0),"name":"Season \#($0)","episode_count":6}"# }.joined(separator: ",")
        return #"{"id":\#(id),"name":"The Office","original_name":"The Office","original_language":"en","first_air_date":"\#(id == 2996 ? "2001-07-09" : "2005-03-24")","popularity":\#(id == 2996 ? 40.5 : 300.1),"seasons":[\#(seasons)]}"#
    }
    static let season = """
    {"episodes":[
      {"id":2,"name":"Work Experience","season_number":1,"episode_number":2,"runtime":null,"episode_type":"standard"},
      {"id":1,"name":"Downsize","season_number":1,"episode_number":1,"runtime":29,"episode_type":"standard"}]}
    """

    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        var all: [URL] { lock.withLock { urls } }
        func add(_ u: URL) { lock.withLock { urls.append(u) } }
    }

    func client(_ log: Log = Log(), search: String = Self.search) -> TMDBClient {
        TMDBClient(credential: "k") { request in
            let url = request.url!
            log.add(url)
            let body = url.path.hasSuffix("/search/tv") ? search : url.path.contains("/season/") ? Self.season : Self.details(Int(url.lastPathComponent)!)
            return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    @Test func requestsAndEpisodeOrder() async throws {
        let log = Log(), tmdb = client(log)
        let found = try await tmdb.searchSeries(name: "The Office", year: 2001)
        #expect(found.map(\.year) == [2001, 2005])
        let episodes = try await tmdb.episodes(seriesID: 2996, season: 1)
        #expect(episodes.map(\.name) == ["Downsize", "Work Experience"] && episodes.map(\.runtime) == [29, nil])
        #expect(log.all[0].path == "/3/search/tv" && log.all[0].query()!.contains("first_air_date_year=2001"))
        #expect(log.all[1].path == "/3/tv/2996/season/1")
    }

    @Test func theSeasonAndYearTellNamesakesApart() async throws {
        let id = SeriesIdentifier(tmdb: client())
        let season9 = try await id.identify(SeriesQuery(title: "The Office", season: 9))
        #expect(season9.map(\.series.id) == [2316, 2996])
        let british = try await id.identify(SeriesQuery(title: "The Office", yearHint: 2001, season: 1))
        #expect(british.first?.series.id == 2996)
    }

    /// The label of a real disc was "Automan_1".
    @Test func aTrailingNumberIsDroppedOnlyWhenNothingIsFound() async throws {
        let q = try #require(SeriesLabel.query(volumeLabel: "Automan_1", discName: "Automan_1", currentYear: 2026))
        #expect(q.title == "Automan 1" && q.titleWithoutTrailingNumber == "Automan")
        let log = Log()
        _ = try await SeriesIdentifier(tmdb: client(log, search: #"{"results":[]}"#)).identify(q)
        #expect(log.all.map { URLComponents(url: $0, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "query" }!.value } == ["Automan 1", "Automan"])
        let found = Log()
        _ = try await SeriesIdentifier(tmdb: client(found)).identify(SeriesQuery(title: "Babylon 5"))
        #expect(found.all.filter { $0.path.hasSuffix("search/tv") }.count == 1)
        #expect(SeriesQuery(title: "24").titleWithoutTrailingNumber == nil)
    }

    @Test func aWrongYearSearchesAgainAndNoTitleDoesNot() async throws {
        let log = Log()
        _ = try await SeriesIdentifier(tmdb: client(log, search: #"{"results":[]}"#)).identify(SeriesQuery(title: "The Office", yearHint: 2011))
        #expect(log.all.count == 2 && !log.all[1].query()!.contains("year"))
        #expect(try await SeriesIdentifier(tmdb: client(log)).identify(SeriesQuery(title: "", season: 1)).isEmpty)
        #expect(log.all.count == 2)
    }
}

@Suite("TV settings and subtitles")
struct TVSettingsTests {
    @Test func olderSettingsKeepFilmsAndGetNoTVAddress() throws {
        let json = #"{"destination":{"kind":"smb","smbURL":"smb://nas.example/Films","moviesFolder":""},"plex":{"librarySectionID":"1"}}"#
        let s = try JSONDecoder().decode(Settings.self, from: Data(json.utf8))
        #expect(s.destination.smbURL == "smb://nas.example/Films" && s.destination.moviesFolder == "")
        #expect(s.tvDestination == .tv && s.tvDestination.smbURL.isEmpty && s.tvNaming.folder == "TV Shows")
        #expect(s.plex.librarySectionID == "1" && s.plex.tvLibrarySectionID == nil)
    }

    @Test func roundTrip() throws {
        var s = Settings()
        s.tvDestination.smbURL = "smb://nas.example/TV"
        s.tvDestination.moviesFolder = ""
        s.plex.tvLibrarySectionID = "2"
        s.plex.tvLibraryTitle = "TV"
        #expect(try JSONDecoder().decode(Settings.self, from: SettingsFile.export(s)) == s)
    }

    @Test func episodeSearchUsesTheSeriesID() async throws {
        let log = TMDBSeriesTests.Log()
        let client = OpenSubtitlesClient(apiKey: "k") { request in
            log.add(request.url!)
            return (Data(#"{"data":[]}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        _ = try await client.search(.init(tmdbID: 2207, episode: .init(season: 2, number: 6), hearingImpaired: false))
        #expect(log.all[0].query() == "episode_number=6&foreign_parts_only=exclude&hearing_impaired=exclude&languages=en&parent_tmdb_id=2207&season_number=2")
    }
}
