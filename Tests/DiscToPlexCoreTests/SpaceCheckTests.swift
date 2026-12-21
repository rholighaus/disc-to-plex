import Testing
@testable import DiscToPlexCore

@Suite("SpaceCheck") struct SpaceCheckTests {
    @Test func countsRipEncodeAndFilmsInLine() {
        #expect(SpaceCheck.bytesNeeded(titleBytes: 5_000_000_000) == 12_000_000_000)
        #expect(SpaceCheck.bytesNeeded(titleBytes: 5_000_000_000, unencodedRips: [4_000_000_000, 6_000_000_000]) == 22_000_000_000)
    }
    @Test func unknownSizeIsNotChecked() { #expect(SpaceCheck.bytesNeeded(titleBytes: 0) == nil) }
}
