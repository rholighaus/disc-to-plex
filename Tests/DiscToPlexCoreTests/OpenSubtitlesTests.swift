import Foundation
import Testing
@testable import DiscToPlexCore

@Suite("OpenSubtitlesClient")
struct OpenSubtitlesClientTests {
    // Response shapes from the public v1 documentation; recheck against the live API.
    static let searchJSON = """
    {"total_count":4,"data":[
      {"id":"1","type":"subtitle","attributes":{"language":"en","download_count":900,"hearing_impaired":true,
        "foreign_parts_only":false,"fps":25.0,"from_trusted":false,"machine_translated":false,"ai_translated":false,
        "moviehash_match":false,"release":"PAL DVD","files":[{"file_id":101,"file_name":"a.srt"}]}},
      {"id":"2","type":"subtitle","attributes":{"language":"en","download_count":300,"hearing_impaired":true,
        "foreign_parts_only":false,"fps":23.976,"from_trusted":true,"machine_translated":false,"ai_translated":false,
        "release":"BluRay","files":[{"file_id":102,"file_name":"b.srt"}]}},
      {"id":"3","type":"subtitle","attributes":{"language":"en","download_count":5000,"hearing_impaired":true,
        "foreign_parts_only":false,"fps":23.976,"from_trusted":true,"machine_translated":false,"ai_translated":true,
        "files":[{"file_id":103,"file_name":"c.srt"}]}},
      {"id":"4","type":"subtitle","attributes":{"language":"en","download_count":10,"hearing_impaired":true,
        "files":[]}}
    ]}
    """

    final class Recorder: @unchecked Sendable {
        let lock = NSLock()
        var requests: [URLRequest] = []
        func add(_ r: URLRequest) { lock.withLock { requests.append(r) } }
    }

    func client(_ recorder: Recorder, downloadStatus: Int = 200) -> OpenSubtitlesClient {
        OpenSubtitlesClient(apiKey: "KEY") { request in
            recorder.add(request)
            let url = request.url!
            func reply(_ s: String, _ code: Int = 200) -> (Data, HTTPURLResponse) {
                (Data(s.utf8), HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
            }
            switch url.path {
            case "/api/v1/login": return reply(#"{"token":"TOK","base_url":"vip-api.opensubtitles.com","user":{}}"#)
            case "/api/v1/subtitles": return reply(Self.searchJSON)
            case "/api/v1/download":
                return downloadStatus == 200
                    ? reply(#"{"link":"https://dl.example.com/file.srt","remaining":19}"#)
                    : reply(#"{"message":"You have downloaded your allowed 20 subtitles"}"#, downloadStatus)
            default: return reply("1\n00:00:01,000 --> 00:00:02,000\nHello\n")
            }
        }
    }

    @Test func loginUsesReturnedHost() async throws {
        let rec = Recorder()
        let session = try await client(rec).login(username: "u", password: "p")
        #expect(session == .init(token: "TOK", host: "vip-api.opensubtitles.com"))
        let req = try #require(rec.requests.first)
        #expect(req.httpMethod == "POST")
        #expect(req.value(forHTTPHeaderField: "Api-Key") == "KEY")
        #expect(req.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("DiscToPlex") == true)
    }

    @Test func searchSendsSortedParameters() async throws {
        let rec = Recorder()
        let results = try await client(rec).search(.init(tmdbID: 603, hearingImpaired: true, movieHash: "0123456789abcdef"))
        #expect(results.map(\.fileID) == [101, 102, 103])   // the entry without files is dropped
        let query = try #require(rec.requests.first?.url?.query)
        #expect(query == "foreign_parts_only=exclude&hearing_impaired=only&languages=en&moviehash=0123456789abcdef&tmdb_id=603")
        #expect(results[2].machineTranslated)                // ai_translated counts as machine
    }

    @Test func rankingPrefersMatchingFPSAndDropsMachineTranslations() async throws {
        let results = try await client(Recorder()).search(.init(tmdbID: 603, hearingImpaired: true))
        let ranked = OpenSubtitlesClient.rank(results, query: .init(tmdbID: 603, hearingImpaired: true), videoFPS: 24000.0 / 1001)
        #expect(ranked.map(\.fileID) == [102, 101])
    }

    @Test func rankingFiltersHearingImpairedFlag() async throws {
        let results = try await client(Recorder()).search(.init(tmdbID: 603, hearingImpaired: true))
        #expect(OpenSubtitlesClient.rank(results, query: .init(tmdbID: 603, hearingImpaired: false), videoFPS: nil).isEmpty)
    }

    @Test func downloadFollowsLinkWithToken() async throws {
        let rec = Recorder()
        let text = try await client(rec).download(fileID: 102, session: .init(token: "TOK", host: "vip-api.opensubtitles.com"))
        #expect(text.contains("Hello"))
        let post = try #require(rec.requests.first)
        #expect(post.url?.host == "vip-api.opensubtitles.com")
        #expect(post.value(forHTTPHeaderField: "Authorization") == "Bearer TOK")
        #expect(String(data: post.httpBody ?? Data(), encoding: .utf8) == #"{"file_id":102}"#)
        #expect(rec.requests.last?.url?.absoluteString == "https://dl.example.com/file.srt")
    }

    @Test func quotaExhausted() async {
        await #expect(throws: OpenSubtitlesClient.ClientError.self) {
            try await client(Recorder(), downloadStatus: 406).download(fileID: 1, session: .init(token: "T", host: "api.opensubtitles.com"))
        }
    }

    @Test func timingCheck() {
        let cues = (0..<100).map { SubtitleCue(start: Double($0) * 60, end: Double($0) * 60 + 2, text: "x") }   // last ends at 5942 s
        #expect(OpenSubtitlesClient.timingFits(cues, filmDuration: 6300))        // credits after dialogue
        #expect(!OpenSubtitlesClient.timingFits(cues, filmDuration: 5000))       // runs past the film: other cut or fps
        #expect(!OpenSubtitlesClient.timingFits(cues, filmDuration: 12000))      // covers too little
        #expect(!OpenSubtitlesClient.timingFits(Array(cues.prefix(3)), filmDuration: 200))
    }
}
