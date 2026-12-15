import Foundation
import Testing
@testable import DiscToPlexCore

@Suite("PlexNaming")
struct PlexNamingTests {
    let naming = PlexNaming()

    @Test func moviePath() {
        #expect(naming.moviePath(title: "The Matrix", year: 1999, tmdbID: 603)
                == "Movies/The Matrix (1999) {tmdb-603}/The Matrix (1999) {tmdb-603}.mkv")
    }

    @Test func customMoviesFolder() {
        #expect(PlexNaming(moviesFolder: "Films").moviePath(title: "Up", year: 2009, tmdbID: 14160)
                == "Films/Up (2009) {tmdb-14160}/Up (2009) {tmdb-14160}.mkv")
    }

    @Test func emptyMoviesFolderMeansTopOfDestination() {
        let naming = PlexNaming(moviesFolder: "  ")
        #expect(naming.moviePath(title: "Up", year: 2009, tmdbID: 1) == "Up (2009) {tmdb-1}/Up (2009) {tmdb-1}.mkv")
        #expect(naming.subtitlePath(title: "Up", year: 2009, tmdbID: 1, language: .english, kind: .regular)
                == "Up (2009) {tmdb-1}/Up (2009) {tmdb-1}.en.srt")
    }

    @Test func libraryFolderName() {
        var d = Settings.Destination()
        d.smbURL = "smb://nas.example/Films"
        #expect(d.libraryFolderName == "Movies")
        d.moviesFolder = ""
        #expect(d.libraryFolderName == "Films")
        d.smbURL = "smb://nas.example/media/Plex%20Films"
        #expect(d.libraryFolderName == "Plex Films")
        d.kind = .local
        d.localPath = "/Volumes/Media/Films/"
        #expect(d.libraryFolderName == "Films")
        d.localPath = ""
        #expect(d.libraryFolderName == nil)
    }

    @Test(arguments: [(SubtitleKind.regular, ".en.srt"), (.sdh, ".en.sdh.srt"), (.forced, ".en.forced.srt")])
    func subtitleSidecarsShareTheVideoBaseName(kind: SubtitleKind, suffix: String) {
        let path = naming.subtitlePath(title: "The Matrix", year: 1999, tmdbID: 603, language: .english, kind: kind)
        #expect(path == "Movies/The Matrix (1999) {tmdb-603}/The Matrix (1999) {tmdb-603}" + suffix)
    }

    @Test func missingYear() {
        #expect(PlexNaming.baseName(title: "Unknown Film", year: nil, tmdbID: 42) == "Unknown Film {tmdb-42}")
    }

    @Test(arguments: [
        ("Mission: Impossible", "Mission - Impossible"),
        ("Star Wars: Episode IV - A New Hope", "Star Wars - Episode IV - A New Hope"),
        ("AC/DC: Live", "AC-DC - Live"),
        ("What's Up, Doc?", "What's Up, Doc"),
        ("Who Framed Roger Rabbit?", "Who Framed Roger Rabbit"),
        ("Se7en", "Se7en"),
        ("Amélie", "Amélie"),
        ("Mr. Smith Goes to Washington...", "Mr. Smith Goes to Washington"),
        ("...And Justice for All", "And Justice for All"),
        ("  Spaced   Out  ", "Spaced Out"),
        ("A {Weird} Title", "A (Weird) Title"),
        ("???", "Untitled"),
    ])
    func sanitize(input: String, expected: String) {
        #expect(PlexNaming.sanitize(input) == expected)
    }

    @Test func decomposedInputBecomesNFC() {
        let decomposed = "Ame\u{301}lie"   // e + combining acute
        #expect(PlexNaming.sanitize(decomposed).unicodeScalars.count == "Amélie".unicodeScalars.count)
    }

    @Test func longTitlesAreCapped() {
        let long = String(repeating: "Ä", count: 200)
        #expect(PlexNaming.sanitize(long).utf8.count <= 180)
    }
}

@Suite("Settings")
struct SettingsTests {
    @Test func defaultsMatchTheBrief() {
        let s = Settings()
        #expect(s.behaviour.dryRun)
        #expect(s.behaviour.ejectWhenDone)
        #expect(!s.behaviour.keepTempFiles)
        #expect(s.encoding.videoMode == .hevc)
        #expect(s.encoding.keepOriginalAudio)
        #expect(s.destination.moviesFolder == "Movies")
        #expect(s.subtitles.sdhForEnglishFilms && s.subtitles.englishForForeignFilms && s.subtitles.forced)
    }

    @Test func roundTrip() throws {
        var s = Settings()
        s.destination.smbURL = "smb://example.local/media"
        s.encoding.hevcQuality = 70
        s.behaviour.dryRun = false
        let back = try JSONDecoder().decode(Settings.self, from: SettingsFile.export(s))
        #expect(back == s)
    }

    @Test func importForcesDryRun() throws {
        var s = Settings()
        s.behaviour.dryRun = false
        let imported = try SettingsFile.importSettings(SettingsFile.export(s))
        #expect(imported.behaviour.dryRun)
    }

    @Test func importToleratesMissingSections() throws {
        let imported = try SettingsFile.importSettings(Data(#"{"schemaVersion":1,"encoding":{"videoMode":"remux"}}"#.utf8))
        #expect(imported.encoding.videoMode == .remux)
        #expect(imported.destination.moviesFolder == "Movies")
    }

    @Test func importRejectsNewerSchema() {
        #expect(throws: SettingsFile.ImportError.newerSchema(found: 99, supported: 1)) {
            try SettingsFile.importSettings(Data(#"{"schemaVersion":99}"#.utf8))
        }
    }

    @Test func importRejectsGarbage() {
        #expect(throws: SettingsFile.ImportError.self) { try SettingsFile.importSettings(Data("nope".utf8)) }
    }

    /// The export must never carry a secret. Secrets are not fields of Settings, so this
    /// checks that none of the secret names (or obvious variants) ever appear as keys.
    @Test func exportContainsNoSecretFields() throws {
        let json = String(decoding: try SettingsFile.export(Settings()), as: UTF8.self).lowercased()
        for word in ["token", "password", "apikey", "api_key", "secret", "webhook", "credential"] {
            #expect(!json.contains(word), "export mentions \(word)")
        }
    }

    @Test func planningPreferencesClampQuality() {
        var s = Settings()
        s.encoding.hevcQuality = 500
        s.encoding.hevcQualitySD = 0
        #expect(s.planningPreferences.hevcQuality == 100)
        #expect(s.planningPreferences.hevcQualitySD == 1)
    }

    @Test func olderSettingsGetTheDVDQuality() throws {
        let json = #"{"encoding":{"hevcQuality":65,"videoMode":"hevc"}}"#
        let s = try JSONDecoder().decode(Settings.self, from: Data(json.utf8))
        #expect(s.encoding.hevcQuality == 65)
        #expect(s.encoding.hevcQualitySD == 53)
    }

    @Test func inMemorySecretStore() throws {
        let store = InMemorySecretStore()
        try store.set("k", for: .tmdbCredential)
        #expect(try store.get(.tmdbCredential) == "k")
        try store.set(nil, for: .tmdbCredential)
        #expect(try store.get(.tmdbCredential) == nil)
    }
}
