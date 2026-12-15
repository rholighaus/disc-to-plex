import DiscToPlexCore
import Foundation
import Testing
@testable import DiscToPlexMedia

@Suite("DetectedDisc from files")
struct DetectedDiscTests {
    func folder(_ entries: [String: Data?]) throws -> URL {
        let root = try makeTempDir().appending(path: "MY_FILM")
        for (path, data) in entries {
            let url = root.appending(path: path)
            if let data {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url)
            } else {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            }
        }
        return root
    }

    @Test func dvdFolder() throws {
        let root = try folder(["VIDEO_TS": nil])
        let disc = try #require(DetectedDisc.fromFile(root))
        #expect(disc.kind == .dvd && disc.volumeLabel == "MY_FILM" && disc.source == .folder(root.path))
        #expect(DetectedDisc.fromFile(root.appending(path: "VIDEO_TS"))?.source == .folder(root.path))   // picking VIDEO_TS itself
    }

    @Test func blurayAndUHD() throws {
        let bd = try folder(["BDMV/index.bdmv": Data("INDX0200".utf8), "CERTIFICATE": nil])
        #expect(DetectedDisc.fromFile(bd)?.kind == .bluray)
        let uhd = try folder(["BDMV/index.bdmv": Data("INDX0300".utf8)])
        #expect(DetectedDisc.fromFile(uhd)?.kind == .uhd)
    }

    @Test func isoAndNonDisc() throws {
        #expect(DetectedDisc.fromFile(URL(filePath: "/x/Some Film.iso"))?.source == .iso("/x/Some Film.iso"))
        #expect(DetectedDisc.fromFile(try folder(["notes.txt": Data()])) == nil)
    }

    @Test func mediaKinds() {
        #expect(DiscWatcher.kind("IODVDMedia") == .dvd)
        #expect(DiscWatcher.kind("IOBDMedia") == .bluray)
        #expect(DiscWatcher.kind("IOCDMedia") == nil)
        #expect(DiscWatcher.kind(nil) == nil)
    }
}

/// Uses the real login Keychain under a throwaway service name and removes what it wrote.
@Suite("KeychainSecretStore", .serialized)
struct KeychainSecretStoreTests {
    @Test func roundTripUpdateAndDelete() throws {
        let store = KeychainSecretStore(service: "Disc to Plex tests \(UUID().uuidString)")
        defer { for key in SecretKey.allCases { try? store.set(nil, for: key) } }
        #expect(try store.get(.tmdbCredential) == nil)
        try store.set("first", for: .tmdbCredential)
        #expect(try store.get(.tmdbCredential) == "first")
        try store.set("second", for: .tmdbCredential)
        #expect(try store.get(.tmdbCredential) == "second")
        #expect(try store.get(.plexToken) == nil)
        try store.set(nil, for: .tmdbCredential)
        #expect(try store.get(.tmdbCredential) == nil)
        try store.set(nil, for: .tmdbCredential)   // deleting twice is fine
    }
}

@Suite("App support")
struct AppSupportTests {
    @Test func settingsStoreDefaultsToDryRunAndRoundTrips() throws {
        let store = SettingsStore(folder: try makeTempDir().appending(path: "support"))
        #expect(store.load().behaviour.dryRun)                      // first run
        var s = Settings()
        s.behaviour.dryRun = false
        s.encoding.hevcQuality = 70
        try store.save(s)
        #expect(store.load() == s)                                  // own settings keep dry-run off
        try Data("garbage".utf8).write(to: store.file)
        #expect(store.load().behaviour.dryRun)                      // unreadable → defaults
    }

    struct FakeMounter: SMBMounting {
        var mounted: URL?
        var mountTo: URL?
        func mountPoint(for share: SMBShare) -> URL? { mounted }
        func mount(_ share: SMBShare, allowUI: Bool) async throws -> URL {
            if let mounted { return mounted }
            guard let mountTo else { throw MountError.failed(share: share.share, status: 64) }
            return mountTo
        }
    }

    @Test func smbDestinationUsesTheMountPoint() async throws {
        let volume = try makeTempDir()
        try FileManager.default.createDirectory(at: volume.appending(path: "Plex Films"), withIntermediateDirectories: true)
        var d = Settings.Destination()
        d.smbURL = "smb://nas.example/media/Plex%20Films"
        #expect(try Destination(d, mounter: FakeMounter(mounted: volume)).status.get() == volume.appending(path: "Plex Films"))
        // Not mounted: not a problem for the menu, and mounted when a job needs it.
        let unmounted = Destination(d, mounter: FakeMounter(mounted: nil, mountTo: volume))
        #expect(unmounted.status == .failure(.notMounted("media")))
        #expect(!DestinationError.notMounted("media").isProblem)
        #expect(try await unmounted.root() == volume.appending(path: "Plex Films"))
        await #expect(throws: DestinationError.self) { try await Destination(d, mounter: FakeMounter()).root() }
        d.smbURL = "https://nas.example/media"
        #expect(Destination(d, mounter: FakeMounter()).status == .failure(.notConfigured))
    }

    @Test func localDestination() async throws {
        var d = Settings.Destination()
        d.kind = .local
        #expect(Destination(d).status == .failure(.notConfigured))
        let dir = try makeTempDir()
        d.localPath = dir.path
        #expect(try Destination(d).status.get() == dir)
        #expect(try await Destination(d).root() == dir)
        d.localPath = dir.appending(path: "missing").path
        #expect(Destination(d).status == .failure(.missingFolder(dir.appending(path: "missing").path)))
    }

    /// Real NetFS call against a name that can't resolve, without any dialog.
    @Test func mountingAnUnknownServerFails() async throws {
        let share = try #require(SMBShare("smb://disc-to-plex-test.invalid/media"))
        let mounter = SMBMounter(allowUI: false)
        #expect(mounter.mountPoint(for: share) == nil)
        await #expect(throws: MountError.self) { try await mounter.mount(share, allowUI: true) }
    }
}
