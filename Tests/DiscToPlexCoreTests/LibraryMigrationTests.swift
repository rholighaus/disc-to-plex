import Foundation
import Testing
@testable import DiscToPlexCore

@Suite("LibraryMigration")
struct LibraryMigrationTests {
    func film(_ title: String, _ year: Int?, _ tmdb: Int?, _ files: [String]...) -> PlexFilm {
        PlexFilm(ratingKey: title, title: title, year: year, tmdbID: tmdb, versions: files.map { $0.map { "/Films/\($0)" } })
    }

    func timed(_ title: String, _ year: Int, _ tmdb: Int, _ file: String, minutes: Int) -> PlexFilm {
        PlexFilm(ratingKey: title, title: title, year: year, tmdbID: tmdb, versions: [["/Films/\(file)"]], minutes: minutes)
    }

    func movie(_ id: Int, _ title: String, _ year: Int, _ runtime: Int?) -> TMDBMovie {
        TMDBMovie(id: id, title: title, releaseDate: "\(year)-01-01", runtime: runtime)
    }

    func row(_ rows: [MigrationRow], _ source: String) throws -> MigrationRow {
        try #require(rows.first { $0.source == source })
    }

    @Test func cleanMatchIsMovedIntoItsOwnFolder() throws {
        let rows = LibraryMigration.plan(films: [film("Goldfinger", 1964, 658, ["03-Goldfinger 1964.mp4"])],
                                         serverFolder: "/Films/", files: ["03-Goldfinger 1964.mp4"])
        let r = try row(rows, "03-Goldfinger 1964.mp4")
        #expect(r.status == .move)
        #expect(r.target == "Goldfinger (1964) {tmdb-658}/Goldfinger (1964) {tmdb-658}.mp4")
    }

    @Test func titlesAreMadeSafeAndExtensionsLowerCased() throws {
        let rows = LibraryMigration.plan(films: [film("3:10 to Yuma", 2007, 5176, ["310 to Yuma.MKV"])],
                                         serverFolder: "/Films", files: ["310 to Yuma.MKV"])
        #expect(try row(rows, "310 to Yuma.MKV").target == "3 - 10 to Yuma (2007) {tmdb-5176}/3 - 10 to Yuma (2007) {tmdb-5176}.mkv")
    }

    @Test func doubtfulMatchesAreForReview() throws {
        let rows = LibraryMigration.plan(films: [
            film("Ratsasan", 2018, 1, ["Cinderella.mp4"]),            // wrong match
            film("Hatfields & McCoys Part 1", nil, nil, ["Hatfields & McCoys Part 1.mp4"]),   // no match
            film("Die Another Day 2", nil, 2, ["20-Die Another Day 2002.mp4"]),               // no year
        ], serverFolder: "/Films", files: ["Cinderella.mp4", "Hatfields & McCoys Part 1.mp4", "20-Die Another Day 2002.mp4"])
        #expect(try row(rows, "Cinderella.mp4").status == .review)
        #expect(try row(rows, "Cinderella.mp4").reason.contains("check the match"))
        #expect(try row(rows, "Hatfields & McCoys Part 1.mp4").reason.contains("no TMDB match"))
        #expect(try row(rows, "Hatfields & McCoys Part 1.mp4").target.isEmpty)
        #expect(try row(rows, "20-Die Another Day 2002.mp4").reason.contains("no year"))
    }

    @Test func severalFilesForOneFilmAreForReview() throws {
        let rows = LibraryMigration.plan(films: [
            film("Midnight Run", 1988, 9, ["Midnight Run.mp4"], ["Midnight Run 1988.mp4"]),
            film("The Flight of the Phoenix", 1965, 10, ["Flight Cd1.mp4", "Flight Cd2.mp4"]),
        ], serverFolder: "/Films", files: ["Midnight Run.mp4", "Midnight Run 1988.mp4", "Flight Cd1.mp4", "Flight Cd2.mp4"])
        #expect(rows.count == 4)
        #expect(rows.allSatisfy { $0.status == .review })
        #expect(try row(rows, "Midnight Run.mp4").reason.contains("2 files"))
        #expect(try row(rows, "Flight Cd1.mp4").reason.contains("split into 2 parts"))
    }

    @Test func editionsGetPlexsEditionTag() throws {
        let rows = LibraryMigration.plan(films: [film("Avatar", 2009, 19995, ["Avatar - Extended Version.mp4"])],
                                         serverFolder: "/Films", files: ["Avatar - Extended Version.mp4"])
        #expect(try row(rows, "Avatar - Extended Version.mp4").target
                == "Avatar (2009) {tmdb-19995}/Avatar (2009) {tmdb-19995} {edition-Extended}.mp4")
        #expect(LibraryMigration.edition(in: "Amadeus Directors Cut.mp4") == "Director's Cut")
        #expect(LibraryMigration.edition(in: "Blade Runner  Final Cut.mp4") == "Final Cut")
        #expect(LibraryMigration.edition(in: "Sense_and_Sensibility_(Special_Edition)_t00.mkv") == "Special Edition")
        #expect(LibraryMigration.edition(in: "Gladiator.mp4") == nil)
    }

    @Test func clashesAndExistingFoldersAreForReview() throws {
        let rows = LibraryMigration.plan(films: [
            film("Up", 2009, 1, ["Up.mp4"]),
            film("Up", 2009, 1, ["Up 2009.mp4"]),       // Plex listed the same film twice
            film("Heat", 1995, 949, ["Heat.mp4"]),
        ], serverFolder: "/Films", files: ["Up.mp4", "Up 2009.mp4", "Heat.mp4"], folders: ["Heat (1995) {tmdb-949}"])
        #expect(try row(rows, "Up.mp4").reason == "Another file would get the same name")
        #expect(try row(rows, "Up 2009.mp4").status == .review)
        #expect(try row(rows, "Heat.mp4").reason == "The folder already exists")
    }

    @Test func filesPlexAndTheShareDisagreeAbout() throws {
        let rows = LibraryMigration.plan(films: [
            film("Miss Pettigrew Lives for a Day", 2008, 4, ["MISS_PETTIGREW\u{F01F}.mp4"]),
            film("Already Tidy", 2000, 5, []),
        ], serverFolder: "/Films", files: ["Les Mise\u{301}rables.mp4", ".DS_Store"])
        #expect(try row(rows, "MISS_PETTIGREW\u{F01F}.mp4").status == .skip)
        #expect(try row(rows, "Les Misérables.mp4").reason == "Plex doesn't list this file")   // NFC on both sides
        #expect(!rows.contains { $0.source == ".DS_Store" })
    }

    @Test func filesAlreadyInFoldersAreLeftAlone() {
        let f = PlexFilm(ratingKey: "1", title: "Up", year: 2009, tmdbID: 1, versions: [["/Films/Up (2009) {tmdb-1}/Up (2009) {tmdb-1}.mkv"]])
        #expect(LibraryMigration.plan(films: [f], serverFolder: "/Films", files: []).isEmpty)
    }

    @Test(arguments: [
        ("03-Goldfinger 1964.mp4", "Goldfinger"),
        ("LA Confidential.mp4", "L.A. Confidential"),
        ("Rocky.II.1979.1080p.BrRip.x264.YIFY.mp4", "Rocky II"),
        ("Mr & Mrs Smith.mp4", "Mr. & Mrs. Smith"),
        ("1917.mp4", "1917"),
        ("RUN_LOLA_RUN.mp4", "Run Lola Run"),
        ("Gladiator EXTENDED.mp4", "Gladiator"),
        ("Argo Extended Cut.mp4", "Argo"),
        ("Amadeus Directors Cut.mp4", "Amadeus"),
        ("Concussion - {2015}.mp4", "Concussion"),
        ("Midnight Special.mp4", "Midnight Special"),        // "special" alone isn't an edition
        ("Special Correspondents.mp4", "Special Correspondents"),
        ("Final Destination.mp4", "Final Destination"),
    ])
    func similarNamesMatch(file: String, title: String) {
        #expect(LibraryMigration.similarity(fileName: file, title: title) >= LibraryMigration.similarityThreshold)
    }

    @Test(arguments: [
        ("21.mp4", "Two Is a Family"),
        ("Into the Woods.mp4", "The Evil Dead"),
        ("Rush.mp4", "Hard Rush"),
        ("Lucy.mp4", "Lucy in the Sky"),
    ])
    func differentNamesDoNot(file: String, title: String) {
        #expect(LibraryMigration.similarity(fileName: file, title: title) < LibraryMigration.similarityThreshold)
    }
}

@Suite("MigrationFile")
struct MigrationFileTests {
    @Test func roundTrips() throws {
        let rows = [
            MigrationRow(status: .move, source: "Up.mp4", target: "Up (2009) {tmdb-1}/Up (2009) {tmdb-1}.mp4", plexTitle: "Up", year: 2009, tmdbID: 1),
            MigrationRow(status: .review, source: "Odd\tname.mp4", target: "", reason: "Plex doesn't list this file"),
        ]
        let decoded = try MigrationFile.decode(MigrationFile.encode(rows))
        #expect(decoded[0] == rows[0])
        #expect(decoded[1].source == "Odd name.mp4")   // tabs can't survive in a TSV
        #expect(decoded[1].status == .review)
    }

    @Test func editedStatusIsAccepted() throws {
        let text = "status\tfile\tnew path\nMOVE\tA.mp4\tA (1) {tmdb-1}/A (1) {tmdb-1}.mp4\n\n"
        #expect(try MigrationFile.decode(text) == [MigrationRow(status: .move, source: "A.mp4", target: "A (1) {tmdb-1}/A (1) {tmdb-1}.mp4")])
    }

    @Test func rejectsPathsThatEscapeTheLibrary() {
        let bad = [
            "move\tA.mp4\t../A/A.mp4",
            "move\tA.mp4\tA.mp4",
            "move\tsub/A.mp4\tA/A.mp4",
            "move\tA.mp4\tA/B/A.mp4",
            "maybe\tA.mp4\tA/A.mp4",
        ]
        for line in bad {
            #expect(throws: MigrationFile.ParseError.self) { try MigrationFile.decode("status\tfile\tnew path\n" + line) }
        }
        #expect(throws: MigrationFile.ParseError.notAPlan) { try MigrationFile.decode("hello\n") }
    }

    @Test func undoLog() {
        let text = MigrationUndoLog.line(from: "Up.mp4", to: "Up (2009) {tmdb-1}/Up (2009) {tmdb-1}.mp4") + "junk\n"
        let moves = MigrationUndoLog.decode(text)
        #expect(moves.count == 1)
        #expect(moves[0].from == "Up.mp4")
    }
}

@Suite("LengthCheck")
struct LengthCheckTests {
    let t = LibraryMigrationTests()

    // Cases from a real library, where Plex had picked a namesake.
    @Test func namesakeThatFitsIsNamed() throws {
        let facts = RuntimeFacts(runtime: 96, sameTitle: [t.movie(320, "Insomnia", 2002, 118)])
        let rows = LibraryMigration.plan(films: [t.timed("Insomnia", 1997, 26610, "Insomnia.mp4", minutes: 118)],
                                         serverFolder: "/Films", files: ["Insomnia.mp4"], runtimes: [26610: facts])
        let r = try t.row(rows, "Insomnia.mp4")
        #expect(r.status == .review)
        #expect(r.reason == "The file is 118 min; TMDB's Insomnia (1997) runs 96 min, but Insomnia (2002) {tmdb-320} runs 118 min: probably the wrong film")
    }

    @Test func shortFilmOrFarTooShortIsForReview() throws {
        let rows = LibraryMigration.plan(films: [
            t.timed("Red", 2017, 446106, "Red.mp4", minutes: 111),            // matched to a 15-minute short
            t.timed("Malcolm X", 1992, 1883, "Malcolm X.mp4", minutes: 115),  // really another film
        ], serverFolder: "/Films", files: ["Red.mp4", "Malcolm X.mp4"],
           runtimes: [446106: RuntimeFacts(runtime: 15), 1883: RuntimeFacts(runtime: 202)])
        #expect(try t.row(rows, "Red.mp4").status == .review)
        #expect(try t.row(rows, "Red.mp4").reason.contains("or a broken file"))
        #expect(try t.row(rows, "Malcolm X.mp4").status == .review)
        #expect(try t.row(rows, "Malcolm X.mp4").reason.contains("or an incomplete file"))
    }

    @Test(arguments: [
        (118, 118), (113, 118),   // PAL copy, 4% fast
        (196, 147),               // Apocalypse Now Redux: a long cut, no namesake
        (123, 120),
    ])
    func fittingOrLongerCutsAreMoved(file: Int, runtime: Int) throws {
        let rows = LibraryMigration.plan(films: [t.timed("Some Film", 1979, 1, "Some Film.mp4", minutes: file)],
                                         serverFolder: "/Films", files: ["Some Film.mp4"], runtimes: [1: RuntimeFacts(runtime: runtime)])
        #expect(try t.row(rows, "Some Film.mp4").status == .move)
    }

    @Test func withoutTMDBFactsNothingChanges() throws {
        let rows = LibraryMigration.plan(films: [t.timed("Red", 2017, 446106, "Red.mp4", minutes: 111)],
                                         serverFolder: "/Films", files: ["Red.mp4"])
        #expect(try t.row(rows, "Red.mp4").status == .move)
    }

    @Test func namesakesShareTheFilesOrPlexsTitle() {
        let found = [t.movie(26610, "Insomnia", 1997, nil), t.movie(320, "Insomnia", 2002, nil),
                     t.movie(9, "Insomnia Nights", 2010, nil), t.movie(112205, "The Family", 2013, nil)]
        #expect(LengthCheck.namesakes(found, fileName: "Insomnia.mp4", plexTitle: "Insomnia", matchedID: 26610).map(\.id) == [320])
        // Plex had "Family (2018)" for "The Family.mp4"; "the" doesn't count.
        #expect(LengthCheck.namesakes(found, fileName: "The Family.mp4", plexTitle: "Family", matchedID: 462550).map(\.id) == [112205])
    }

    @Test func onlyMisfitsAreWorthASearch() {
        #expect(!LengthCheck.needsNamesakes(fileMinutes: 113, runtime: 118))
        #expect(LengthCheck.needsNamesakes(fileMinutes: 139, runtime: 123))
        #expect(!LengthCheck.needsNamesakes(fileMinutes: 100, runtime: 0))
    }

    @Test func closestNamesakeWins() {
        let facts = RuntimeFacts(runtime: 123, sameTitle: [t.movie(1, "Godzilla", 1954, 96), t.movie(929, "Godzilla", 1998, 139),
                                                           t.movie(2, "Godzilla", 2099, 135)])
        let reason = LengthCheck.problem(fileMinutes: 139, title: "Godzilla", year: 2014, facts: facts)
        #expect(reason?.contains("Godzilla (1998) {tmdb-929} runs 139 min") == true)
    }
}
