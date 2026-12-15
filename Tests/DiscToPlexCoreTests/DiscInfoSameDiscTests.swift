import Testing
@testable import DiscToPlexCore

@Suite("Same disc")
struct SameDiscTests {
    let titles = [DiscTitle(index: 0, durationSeconds: 8351, sizeBytes: 7_124_281_341), DiscTitle(index: 1, durationSeconds: 300, sizeBytes: 50_000_000)]

    @Test func sameLabelAndTitlesIsTheSameDisc() {
        let a = DiscInfo(kind: .dvd, name: nil, volumeLabel: "57032D1D2D3D4", titles: titles)
        #expect(a.isSameDisc(as: a))
    }

    @Test func otherTitlesOrLabelAreAnotherDisc() {
        let a = DiscInfo(kind: .dvd, name: nil, volumeLabel: "57032D1D2D3D4", titles: titles)
        var b = a; b.titles[0].durationSeconds += 1
        var c = a; c.volumeLabel = "OTHER"
        var d = a; d.titles = []
        #expect(!a.isSameDisc(as: b))
        #expect(!a.isSameDisc(as: c))
        #expect(!d.isSameDisc(as: d))
    }
}
