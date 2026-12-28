import Foundation
import Testing
@testable import DiscToPlexCore

@Suite("SMBShare")
struct SMBShareTests {
    @Test func parsesShareAndSubfolders() throws {
        let s = try #require(SMBShare("smb://nas.example/media/Plex%20Films"))
        #expect(s.host == "nas.example")
        #expect(s.share == "media")
        #expect(s.subpath == ["Plex Films"])
        #expect(s.mountURL.absoluteString == "smb://nas.example/media")
        #expect(s.root(in: URL(filePath: "/Volumes/media-1")).path == "/Volumes/media-1/Plex Films")
        #expect(SMBShare("smb://user@nas.example/media")?.user == "user")
        #expect(SMBShare("https://nas.example/media") == nil)
        #expect(SMBShare("smb://nas.example") == nil)
        #expect(SMBShare("") == nil)
    }

    @Test func recognisesMountedVolume() throws {
        let s = try #require(SMBShare("smb://NAS.local/Media/Films"))
        #expect(s.isMounted(by: URL(string: "smb://user@nas._smb._tcp.local/media")!))
        #expect(s.isMounted(by: URL(string: "smb://nas/MEDIA")!))
        #expect(!s.isMounted(by: URL(string: "smb://nas/other")!))
        #expect(!s.isMounted(by: URL(string: "smb://other/media")!))
        #expect(!s.isMounted(by: URL(string: "afp://nas/media")!))
        #expect(try #require(SMBShare("smb://My%20NAS/media")).isMounted(by: URL(string: "smb://My%20NAS._smb._tcp.local/media")!))
    }
}

@Suite("Plex")
struct PlexTests {
    final class Recorder: @unchecked Sendable {
        let lock = NSLock()
        var requests: [URLRequest] = []
        func add(_ r: URLRequest) { lock.withLock { requests.append(r) } }
        var all: [URLRequest] { lock.withLock { requests } }
    }

    static let resourcesJSON = """
    [{"name":"Home Server","product":"Plex Media Server","provides":"server","clientIdentifier":"srv1","accessToken":"SERVERTOKEN","owned":true,
      "connections":[
        {"protocol":"https","address":"203.0.113.5","port":32400,"uri":"https://203-0-113-5.abc.plex.direct:32400","local":false,"relay":false},
        {"protocol":"https","address":"192.168.1.20","port":32400,"uri":"https://192-168-1-20.abc.plex.direct:32400","local":true,"relay":false},
        {"protocol":"https","address":"10.0.0.1","port":8443,"uri":"https://10-0-0-1.abc.plex.direct:8443","local":false,"relay":true}]},
     {"name":"Apple TV","product":"Plex for Apple TV","provides":"client,player","clientIdentifier":"atv","connections":[]}]
    """
    // Shape of /library/sections/{id}/all?includeGuids=1, as read from a real server.
    static let filmsJSON = """
    {"MediaContainer":{"size":3,"Metadata":[
      {"ratingKey":"10","title":"Goldfinger","year":1964,
       "Guid":[{"id":"imdb://tt0058150"},{"id":"tmdb://658"},{"id":"tvdb://1"}],
       "Media":[{"id":1,"duration":6600000,"Part":[{"id":1,"file":"/Films/03-Goldfinger 1964.mp4"}]}]},
      {"ratingKey":"11","title":"Midnight Run","year":1988,"Guid":[{"id":"tmdb://9013"}],
       "Media":[{"Part":[{"file":"/Films/Midnight Run.mp4"}]},{"Part":[{"file":"/Films/Midnight Run 1988.mp4"}]}]},
      {"ratingKey":"12","title":"Home Video"}]}}
    """
    static let seriesJSON = """
    {"MediaContainer":{"Metadata":[{"ratingKey":"20","title":"Sample","year":2011,"Guid":[{"id":"tvdb://5"},{"id":"tmdb://77"}]},{"ratingKey":"30","title":"Odd"}]}}
    """
    static let episodesJSON = """
    {"MediaContainer":{"Metadata":[
      {"ratingKey":"22","title":"Pilot","grandparentRatingKey":"20","grandparentTitle":"Sample","parentIndex":1,"index":1,"Guid":[{"id":"tmdb://999"}],
       "Media":[{"duration":2640000,"Part":[{"file":"/TV/Sample/a s01e01.mp4"}]}]},
      {"ratingKey":"32","title":"Episode 2","grandparentRatingKey":"30","grandparentTitle":"Odd","parentIndex":0,"index":2,"Media":[{"Part":[{"file":"/TV/Odd/b.mp4"}]}]},
      {"ratingKey":"33","title":"By date","grandparentRatingKey":"30","grandparentTitle":"Odd","parentIndex":1}]}}
    """
    static let sectionsJSON = """
    {"MediaContainer":{"size":2,"Directory":[
      {"key":"1","type":"movie","title":"Films","agent":"tv.plex.agents.movie","Location":[{"id":1,"path":"/data/media/Movies"}]},
      {"key":"2","type":"show","title":"TV","Location":[{"id":2,"path":"/data/media/TV"}]}]}}
    """

    func client(_ rec: Recorder, status: Int = 200, pinToken: String? = nil) -> PlexClient {
        PlexClient(clientIdentifier: "CID") { request in
            rec.add(request)
            let url = request.url!
            let fixedStatus = status
            func reply(_ s: String, _ code: Int? = nil) -> (Data, HTTPURLResponse) {
                (Data(s.utf8), HTTPURLResponse(url: url, statusCode: code ?? fixedStatus, httpVersion: nil, headerFields: nil)!)
            }
            switch url.path {
            case "/api/v2/pins": return reply(#"{"id":42,"code":"abc123","expiresIn":1800,"authToken":null}"#)
            case "/api/v2/pins/42": return reply(#"{"id":42,"code":"abc123","authToken":\#(pinToken.map { "\"\($0)\"" } ?? "null")}"#)
            case "/api/v2/user": return reply(#"{"id":1,"username":"someone","title":"Someone"}"#)
            case "/api/v2/resources": return reply(Self.resourcesJSON)
            case "/library/sections": return reply(Self.sectionsJSON)
            case "/library/sections/1/all": return reply(Self.filmsJSON)
            case "/library/sections/2/all": return reply(url.query!.contains("type=2") ? Self.seriesJSON : Self.episodesJSON)
            default: return reply("", 404)
            }
        }
    }

    @Test func pinFlowRequests() async throws {
        let rec = Recorder()
        let c = client(rec, pinToken: "USERTOKEN")
        let pin = try await c.createPin()
        #expect(pin == .init(id: 42, code: "abc123", expiresIn: 1800, authToken: nil))
        let create = try #require(rec.all.first)
        #expect(create.httpMethod == "POST")
        #expect(create.url?.query == "strong=true")
        #expect(create.value(forHTTPHeaderField: "X-Plex-Client-Identifier") == "CID")
        #expect(create.value(forHTTPHeaderField: "X-Plex-Product") == "Disc to Plex")
        #expect(create.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(try await c.checkPin(id: 42).authToken == "USERTOKEN")
        #expect(rec.all.last?.value(forHTTPHeaderField: "X-Plex-Client-Identifier") == "CID")
    }

    @Test func authURLPutsParametersInTheFragment() {
        let url = PlexClient(clientIdentifier: "C I D").authURL(for: .init(id: 1, code: "xyz"))
        #expect(url.absoluteString == "https://app.plex.tv/auth#?clientID=C%20I%20D&code=xyz&context%5Bdevice%5D%5Bproduct%5D=Disc%20to%20Plex")
    }

    @Test func deadTokenIsUnauthorized() async throws {
        let rec = Recorder()
        await #expect(throws: PlexClient.ClientError.unauthorized) { try await client(rec, status: 401).username(token: "bad") }
        #expect(rec.all.first?.value(forHTTPHeaderField: "X-Plex-Token") == "bad")
        #expect(try await client(Recorder()).username(token: "good") == "someone")
    }

    @Test func serversOnlyWithConnectionsBestFirst() async throws {
        let servers = try await client(Recorder()).servers(token: "T")
        #expect(servers.count == 1)
        let s = try #require(servers.first)
        #expect(s.name == "Home Server" && s.accessToken == "SERVERTOKEN" && s.owned)
        #expect(s.connections.map(\.uri) == [
            "http://192.168.1.20:32400",                      // local, plain address first
            "https://192-168-1-20.abc.plex.direct:32400",
            "https://203-0-113-5.abc.plex.direct:32400",
            "https://10-0-0-1.abc.plex.direct:8443",          // relay last
        ])
    }

    @Test func sectionsWithLocations() async throws {
        let rec = Recorder()
        let sections = try await client(rec).sections(server: URL(string: "http://plex.example:32400")!, token: "T")
        #expect(sections == [
            .init(id: "1", title: "Films", type: "movie", locations: ["/data/media/Movies"]),
            .init(id: "2", title: "TV", type: "show", locations: ["/data/media/TV"]),
        ])
        #expect(rec.all.first?.url?.absoluteString == "http://plex.example:32400/library/sections")
    }

    @Test func filmsWithMatchesAndFiles() async throws {
        let rec = Recorder()
        let films = try await client(rec).films(server: URL(string: "http://plex.example:32400")!, token: "T", sectionID: "1")
        #expect(films == [
            PlexFilm(ratingKey: "10", title: "Goldfinger", year: 1964, tmdbID: 658, versions: [["/Films/03-Goldfinger 1964.mp4"]], minutes: 110),
            PlexFilm(ratingKey: "11", title: "Midnight Run", year: 1988, tmdbID: 9013,
                     versions: [["/Films/Midnight Run.mp4"], ["/Films/Midnight Run 1988.mp4"]]),
            PlexFilm(ratingKey: "12", title: "Home Video", year: nil, tmdbID: nil, versions: []),
        ])
        #expect(rec.all.first?.url?.absoluteString == "http://plex.example:32400/library/sections/1/all?includeGuids=1")
        #expect(rec.all.first?.value(forHTTPHeaderField: "X-Plex-Token") == "T")
    }

    @Test func episodesCarryTheirSeriesID() async throws {
        let rec = Recorder()
        let found = try await client(rec).episodes(server: URL(string: "http://plex.example:32400")!, token: "T", sectionID: "2")
        #expect(found == [
            PlexEpisode(series: "Sample", seriesID: 77, season: 1, number: 1, versions: [["/TV/Sample/a s01e01.mp4"]], minutes: 44),
            PlexEpisode(series: "Odd", seriesID: nil, season: 0, number: 2, versions: [["/TV/Odd/b.mp4"]]),
        ])
        #expect(rec.all.map { $0.url!.query! } == ["type=2&includeGuids=1", "type=4&includeGuids=1"])
    }

    @Test func scanRequestKeepsTokenOutOfTheLog() {
        let r = PlexClient(clientIdentifier: "CID").scanRequest(server: URL(string: "http://plex.example:32400")!, token: "SECRET",
                                                                sectionID: "1", path: "/data/media/Movies/Film & Co (2020) {tmdb-1}")
        #expect(r.method == "GET")
        #expect(r.url.absoluteString == "http://plex.example:32400/library/sections/1/refresh?path=/data/media/Movies/Film%20%26%20Co%20(2020)%20%7Btmdb-1%7D")
        #expect(r.headers["X-Plex-Token"] == "SECRET")
        #expect(!r.redactedURL.contains("SECRET"))
        #expect(!r.url.absoluteString.contains("SECRET"))
        let whole = PlexClient(clientIdentifier: "CID").scanRequest(server: URL(string: "http://p:32400")!, token: "T", sectionID: "3", path: nil)
        #expect(whole.url.absoluteString == "http://p:32400/library/sections/3/refresh")
    }

    @Test func scanPathOnlyWhenTheFolderNameMatches() {
        let film = "Film (2020) {tmdb-1}"
        #expect(PlexScanPath.serverPath(filmFolder: film, moviesFolder: "Movies", locations: ["/data/media/Movies"]) == "/data/media/Movies/\(film)")
        #expect(PlexScanPath.serverPath(filmFolder: film, moviesFolder: "Movies", locations: ["/data/movies/"]) == "/data/movies/\(film)")
        #expect(PlexScanPath.serverPath(filmFolder: film, moviesFolder: "Movies", locations: ["/films", "/data/Movies"]) == "/data/Movies/\(film)")
        #expect(PlexScanPath.serverPath(filmFolder: film, moviesFolder: "Movies", locations: [#"D:\Media\Movies"#]) == #"D:\Media\Movies\"# + film)
        // One folder with another name could be Movies itself or its parent: no guess.
        #expect(PlexScanPath.serverPath(filmFolder: film, moviesFolder: "Movies", locations: ["/data/media"]) == nil)
        #expect(PlexScanPath.serverPath(filmFolder: film, moviesFolder: "Movies", locations: ["/a/Movies", "/b/movies"]) == nil)
        #expect(PlexScanPath.serverPath(filmFolder: film, moviesFolder: "Movies", locations: []) == nil)
    }
}

@Suite("HomeAssistant")
struct HomeAssistantTests {
    @Test func validatesWebhookURLs() throws {
        #expect(try HomeAssistantWebhook.validate("http://ha.example:8123/api/webhook/disc-to-plex").path() == "/api/webhook/disc-to-plex")
        #expect(throws: HomeAssistantWebhook.URLError.invalid) { try HomeAssistantWebhook.validate("http://ha.example:8123/api/services") }
        #expect(throws: HomeAssistantWebhook.URLError.invalid) { try HomeAssistantWebhook.validate("disc-to-plex") }
        #expect(throws: HomeAssistantWebhook.URLError.invalid) { try HomeAssistantWebhook.validate("ftp://ha/api/webhook/x") }
    }

    @Test func postsJSONAndHidesTheID() throws {
        let url = URL(string: "http://ha.example:8123/api/webhook/SECRET-ID")!
        let r = try HomeAssistantWebhook.request(url: url, event: .init(event: .filmDone, title: "Film", year: 2020, tmdbID: 7,
                                                                       path: "/Volumes/media/Movies/Film (2020) {tmdb-7}/Film (2020) {tmdb-7}.mkv", dryRun: false))
        #expect(r.method == "POST" && r.url == url)
        #expect(r.headers["Content-Type"] == "application/json")
        #expect(String(decoding: r.body ?? Data(), as: UTF8.self) ==
                #"{"dry_run":false,"event":"film_done","path":"/Volumes/media/Movies/Film (2020) {tmdb-7}/Film (2020) {tmdb-7}.mkv","title":"Film","tmdb_id":7,"year":2020}"#)
        #expect(r.redactedURL == "http://ha.example:8123/api/webhook/… (film_done)")
        #expect(!r.redactedURL.contains("SECRET"))
    }
}

@Suite("HTTPRequest")
struct HTTPRequestTests {
    @Test func redactsQueryAndCredentials() {
        #expect(HTTPRequest.redact(URL(string: "http://u:p@h/x?token=1")!) == "http://h/x?…")
        #expect(HTTPRequest(method: "GET", url: URL(string: "http://h/x")!).redactedURL == "http://h/x")
        let r = HTTPRequest(method: "POST", url: URL(string: "http://h/x")!, headers: ["A": "b"], body: Data("z".utf8))
        #expect(r.urlRequest.httpMethod == "POST" && r.urlRequest.value(forHTTPHeaderField: "A") == "b" && r.urlRequest.httpBody == Data("z".utf8))
    }

    @Test func plexSettingsDecodeOlderFiles() throws {
        let s = try JSONDecoder().decode(Settings.self, from: Data(#"{"plex":{"serverURL":"http://p:32400"}}"#.utf8))
        #expect(s.plex.serverURL == "http://p:32400" && s.plex.serverName == "" && s.plex.librarySectionID == nil)
    }
}
