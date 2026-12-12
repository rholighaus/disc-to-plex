import Foundation
import Testing
@testable import DiscToPlexCore

@Suite("MainTitleSelector")
struct MainTitleSelectorTests {
    func t(_ index: Int, _ h: Int, _ m: Int, _ s: Int = 0, segments: [Int] = [], chapters: Int = 0, angle: Int? = nil) -> DiscTitle {
        DiscTitle(index: index, durationSeconds: h * 3600 + m * 60 + s, chapterCount: chapters, segmentMap: segments, angle: angle)
    }

    @Test func noTitles() {
        #expect(MainTitleSelector.select(from: [], tmdbRuntimeMinutes: nil) == .noTitles)
    }

    @Test func plainDVDPicksLongest() {
        let main = t(1, 1, 45)
        let outcome = MainTitleSelector.select(from: [t(0, 0, 3), main, t(2, 0, 25)], tmdbRuntimeMinutes: nil)
        #expect(outcome == .selected(main, .onlyCandidate))
    }

    @Test func shortFilmStillSelected() {
        let short = t(0, 0, 12)
        #expect(MainTitleSelector.select(from: [short, t(1, 0, 2)], tmdbRuntimeMinutes: nil) == .selected(short, .onlyCandidate))
    }

    @Test func fixtureDropsInterleavedPlaylists() throws {
        let text = try #require(String(data: fixture("makemkv-bluray-obfuscated.txt"), encoding: .utf8))
        let disc = MakeMKVInfoParser.parse(text)
        let outcome = MainTitleSelector.select(from: disc.titles, tmdbRuntimeMinutes: nil)
        guard case .selected(let title, _) = outcome else { Issue.record("expected selection, got \(outcome)"); return }
        #expect(title.index == 0)
    }

    @Test func duplicatesOfTheSamePlaylistAreNotAmbiguous() {
        let a = t(0, 2, 0, segments: [1, 2, 3])
        let b = t(1, 2, 0, segments: [1, 2, 3])
        #expect(MainTitleSelector.select(from: [a, b], tmdbRuntimeMinutes: nil) == .selected(a, .onlyCandidate))
    }

    @Test func extendedCutWithoutRuntimeIsLongestByMargin() {
        let theatrical = t(0, 2, 58)
        let extended = t(1, 3, 1)
        #expect(MainTitleSelector.select(from: [theatrical, extended], tmdbRuntimeMinutes: nil) == .selected(extended, .longest))
    }

    @Test func runtimePicksTheatricalOverExtended() {
        let theatrical = t(0, 2, 58)
        let extended = t(1, 3, 1)
        #expect(MainTitleSelector.select(from: [theatrical, extended], tmdbRuntimeMinutes: 178) == .selected(theatrical, .closestRuntime))
    }

    @Test func fakeLongPlaylistLosesToRuntimeMatch() {
        let fake = t(0, 2, 32, segments: Array(1...40))
        let real = t(1, 2, 1, segments: Array(41...70))
        #expect(MainTitleSelector.select(from: [fake, real], tmdbRuntimeMinutes: 121) == .selected(real, .runtimeMatch))
    }

    @Test func lionsgateStyleIdenticalPlaylistsAreAmbiguous() {
        // Same length, different linear clip lists: TMDB can't separate them.
        let titles = (0..<12).map { i in t(i, 1, 58, 30, segments: Array((i * 100)...(i * 100 + 20))) }
        let outcome = MainTitleSelector.select(from: titles, tmdbRuntimeMinutes: 118)
        guard case .ambiguous(let options) = outcome else { Issue.record("expected picker, got \(outcome)"); return }
        #expect(options.count == 5)
    }

    @Test func closestRuntimeWinsByMargin() {
        let a = t(0, 1, 58, 0, segments: [1, 2])
        let b = t(1, 2, 1, 0, segments: [3, 4])
        // TMDB 121 min: b is 0 s away, a is 180 s away (inside tolerance) → b by margin.
        #expect(MainTitleSelector.select(from: [a, b], tmdbRuntimeMinutes: 121) == .selected(b, .closestRuntime))
    }

    @Test func runtimeTooFarFallsBackToLength() {
        let main = t(0, 1, 40)
        #expect(MainTitleSelector.select(from: [main, t(1, 0, 10)], tmdbRuntimeMinutes: 150) == .selected(main, .onlyCandidate))
    }

    @Test func angleVariantsIgnored() {
        let main = t(0, 2, 0, segments: [1, 2])
        let angle2 = t(1, 2, 0, segments: [3, 4], angle: 2)
        #expect(MainTitleSelector.select(from: [main, angle2], tmdbRuntimeMinutes: nil) == .selected(main, .onlyCandidate))
    }

    @Test func equalLengthPrefersMoreChapters() {
        let few = t(0, 2, 0, segments: [1], chapters: 1)
        let many = t(1, 2, 0, segments: [2], chapters: 28)
        guard case .ambiguous(let options) = MainTitleSelector.select(from: [few, many], tmdbRuntimeMinutes: nil) else {
            Issue.record("expected picker"); return
        }
        #expect(options.first == many)
    }
}
