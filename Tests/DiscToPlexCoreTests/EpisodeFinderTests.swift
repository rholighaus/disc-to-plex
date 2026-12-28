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
}
