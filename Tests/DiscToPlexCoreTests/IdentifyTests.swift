import Foundation
import Testing
@testable import DiscToPlexCore

@Suite("LabelCleaner")
struct LabelCleanerTests {
    @Test(arguments: [
        ("THE_DARK_KNIGHT", "The Dark Knight", nil),
        ("THE_DARK_KNIGHT_DISC_1", "The Dark Knight", nil),
        ("INCEPTION_D1", "Inception", nil),
        ("AVATAR_2009", "Avatar", 2009),
        ("AVATAR_2009_BD", "Avatar", 2009),
        ("BLADE_RUNNER_2049", "Blade Runner 2049", nil),   // 2049 is not a plausible year
        ("1917", "1917", nil),                              // never strip to nothing
        ("2001_A_SPACE_ODYSSEY", "2001 a Space Odyssey", nil),
        ("STAR_WARS_EPISODE_IV", "Star Wars Episode IV", nil),
        ("SHREK2", "Shrek 2", nil),
        ("X-MEN_UHD", "X-Men", nil),
        ("LORD_OF_THE_RINGS_EE_D2", "Lord of the Rings", nil),
        ("KILL_BILL_VOL_2", "Kill Bill Vol 2", nil),
        ("AMELIE_WS_PAL", "Amelie", nil),
        ("MOVIE_16X9", "Movie", nil),
        ("THE.MATRIX.1999.UHD", "The Matrix", 1999),
        ("BEE_MOVIE", "Bee Movie", nil),
    ] as [(String, String, Int?)])
    func cleans(label: String, title: String, year: Int?) throws {
        let q = try #require(LabelCleaner.clean(label, currentYear: 2026))
        #expect(q.title == title)
        #expect(q.yearHint == year)
    }

    @Test func prefersProperDiscName() {
        let q = LabelCleaner.query(volumeLabel: "DARKKNIGHT_BD", discName: "The Dark Knight", currentYear: 2026)
        #expect(q == TitleQuery(title: "The Dark Knight"))
    }

    @Test func fallsBackToLabelWhenNameIsJustTheLabel() {
        let q = LabelCleaner.query(volumeLabel: "INCEPTION_D1", discName: "INCEPTION_D1", currentYear: 2026)
        #expect(q?.title == "Inception")
    }

    @Test(arguments: ["57032D1D2D3D4", "DVD_VIDEO", "DVD_VOLUME", "VIDEO_TS", "dvd", "Movie", "20110315", "A1B2C3"])
    func meaninglessLabelsGiveNoQuery(label: String) {
        #expect(LabelCleaner.isMeaningless(label))
        #expect(LabelCleaner.query(volumeLabel: label, discName: nil, currentYear: 2026) == nil)
    }

    @Test(arguments: ["1917", "300", "SHREK2", "AVATAR_2009", "X-MEN_UHD", "BLADE_RUNNER_2049", "UP", "M"])
    func realLabelsAreKept(label: String) {
        #expect(!LabelCleaner.isMeaningless(label))
        #expect(LabelCleaner.query(volumeLabel: label, discName: nil, currentYear: 2026) != nil)
    }

    @Test func meaninglessLabelFallsBackToDiscName() {
        let q = LabelCleaner.query(volumeLabel: "57032D1D2D3D4", discName: "CHITTY_CHITTY", currentYear: 2026)
        #expect(q?.title == "Chitty Chitty")
    }

    @Test func emptyLabel() {
        #expect(LabelCleaner.clean("___", currentYear: 2026) == nil)
        #expect(LabelCleaner.query(volumeLabel: nil, discName: nil, currentYear: 2026) == nil)
    }
}

@Suite("TitleMatcher")
struct TitleMatcherTests {
    let matrix = TMDBMovie(id: 603, title: "The Matrix", originalLanguage: "en", releaseDate: "1999-03-31", runtime: 136, popularity: 80)
    let matrixReloaded = TMDBMovie(id: 604, title: "The Matrix Reloaded", originalLanguage: "en", releaseDate: "2003-05-15", runtime: 138, popularity: 50)
    let matrixDoc = TMDBMovie(id: 9999, title: "The Matrix Revisited", releaseDate: "2001-11-20", runtime: 123, popularity: 3)

    @Test func exactTitleAndRuntimeWins() {
        let ranked = TitleMatcher.rank([matrixReloaded, matrixDoc, matrix], query: TitleQuery(title: "The Matrix"), discRuntimeSeconds: 136 * 60 + 17)
        #expect(ranked.first?.movie.id == 603)
        #expect(ranked.first?.runtimeDeltaMinutes == 0)
        #expect(TitleMatcher.isConfident(ranked))
    }

    @Test func runtimeSeparatesRemakes() {
        let original = TMDBMovie(id: 1, title: "Total Recall", releaseDate: "1990-06-01", runtime: 113, popularity: 30)
        let remake = TMDBMovie(id: 2, title: "Total Recall", releaseDate: "2012-08-02", runtime: 118, popularity: 40)
        let ranked = TitleMatcher.rank([remake, original], query: TitleQuery(title: "Total Recall"), discRuntimeSeconds: 113 * 60)
        #expect(ranked.first?.movie.id == 1)
    }

    @Test func yearHintSeparatesRemakes() {
        let a = TMDBMovie(id: 1, title: "Dune", releaseDate: "1984-12-14", popularity: 20)
        let b = TMDBMovie(id: 2, title: "Dune", releaseDate: "2021-09-15", popularity: 90)
        let ranked = TitleMatcher.rank([b, a], query: TitleQuery(title: "Dune", yearHint: 1984), discRuntimeSeconds: nil)
        #expect(ranked.first?.movie.id == 1)
    }

    @Test func notConfidentWhenTitlesDiffer() {
        let ranked = TitleMatcher.rank([matrixReloaded], query: TitleQuery(title: "Inception"), discRuntimeSeconds: nil)
        #expect(!TitleMatcher.isConfident(ranked))
    }

    @Test func notConfidentWhenRuntimeFarOff() {
        let ranked = TitleMatcher.rank([matrix], query: TitleQuery(title: "The Matrix"), discRuntimeSeconds: 100 * 60)
        #expect(!TitleMatcher.isConfident(ranked))
    }

    @Test(arguments: [
        ("The Matrix", "Matrix", 1.0),
        ("Amelie", "Amélie", 1.0),
        ("Fast and Furious", "Fast & Furious", 1.0),
        ("Star Wars", "Star Wars: Episode IV - A New Hope", 0.8),
    ])
    func similarity(a: String, b: String, atLeast: Double) {
        #expect(TitleMatcher.similarity(a, b) >= atLeast)
    }
}

@Suite("TMDBClient")
struct TMDBClientTests {
    // Response shapes follow TMDB's v3 API documentation. Recheck against the live API
    // once a key is configured (docs/DECISIONS.md).
    static let searchJSON = """
    {"page":1,"results":[
      {"id":603,"title":"The Matrix","original_title":"The Matrix","original_language":"en",
       "release_date":"1999-03-31","popularity":84.3,"poster_path":"/f89U3ADr1oiB1s9GkdPOEpXUk5H.jpg"},
      {"id":604,"title":"The Matrix Reloaded","original_title":"The Matrix Reloaded","original_language":"en",
       "release_date":"2003-05-15","popularity":50.1,"poster_path":null}
    ],"total_pages":1,"total_results":2}
    """
    static let detailsJSON = """
    {"id":603,"title":"The Matrix","original_title":"The Matrix","original_language":"en",
     "release_date":"1999-03-31","runtime":136,"popularity":84.3,"poster_path":"/f89U3ADr1oiB1s9GkdPOEpXUk5H.jpg"}
    """

    final class Recorder: @unchecked Sendable {
        var requests: [URLRequest] = []
        let lock = NSLock()
        func add(_ r: URLRequest) { lock.withLock { requests.append(r) } }
    }

    func client(credential: String, recorder: Recorder, status: Int = 200) -> TMDBClient {
        TMDBClient(credential: credential) { request in
            recorder.add(request)
            let body = request.url!.path.contains("search") ? Self.searchJSON : Self.detailsJSON
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    @Test func searchDecodesAndSendsApiKey() async throws {
        let rec = Recorder()
        let results = try await client(credential: "abc123", recorder: rec).search(title: "The Matrix", year: 1999)
        #expect(results.map(\.id) == [603, 604])
        #expect(results[0].year == 1999)
        #expect(results[0].posterURL()?.absoluteString == "https://image.tmdb.org/t/p/w342/f89U3ADr1oiB1s9GkdPOEpXUk5H.jpg")
        let url = try #require(rec.requests.first?.url?.absoluteString)
        #expect(url.hasPrefix("https://api.themoviedb.org/3/search/movie?"))
        #expect(url.contains("query=The%20Matrix"))
        #expect(url.contains("year=1999"))
        #expect(url.contains("api_key=abc123"))
    }

    @Test func bearerTokenGoesInHeaderNotURL() async throws {
        let rec = Recorder()
        _ = try await client(credential: "eyJhbGciOiJIUzI1NiJ9.x.y", recorder: rec).details(id: 603)
        let request = try #require(rec.requests.first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer eyJhbGciOiJIUzI1NiJ9.x.y")
        #expect(!(request.url?.absoluteString.contains("api_key") ?? true))
    }

    @Test func httpErrorsSurface() async {
        await #expect(throws: TMDBError.http(status: 401)) {
            try await client(credential: "bad", recorder: Recorder(), status: 401).search(title: "x", year: nil)
        }
    }

    @Test func missingKey() async {
        await #expect(throws: TMDBError.missingAPIKey) {
            try await client(credential: "", recorder: Recorder()).search(title: "x", year: nil)
        }
    }

    @Test func identifierFetchesRuntimeAndRanks() async throws {
        let rec = Recorder()
        let identifier = TitleIdentifier(tmdb: client(credential: "k", recorder: rec), detailsLimit: 1)
        let matches = try await identifier.identify(query: TitleQuery(title: "The Matrix", yearHint: 1999), discRuntimeSeconds: 136 * 60)
        #expect(matches.first?.movie.runtime == 136)
        #expect(matches.first?.runtimeDeltaMinutes == 0)
    }
}
