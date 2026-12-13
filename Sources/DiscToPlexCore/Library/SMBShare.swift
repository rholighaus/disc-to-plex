import Foundation

/// An SMB destination such as `smb://server/media/Plex`: the share is the first
/// path component, the rest is a folder inside it.
public struct SMBShare: Sendable, Equatable {
    public var host: String
    public var share: String
    /// Folders below the share, decoded.
    public var subpath: [String]
    public var user: String?

    public init?(_ string: String) {
        guard let url = URL(string: string.trimmingCharacters(in: .whitespaces)),
              url.scheme?.lowercased() == "smb", let host = url.host(), !host.isEmpty else { return nil }
        let parts = url.path().split(separator: "/").map { $0.removingPercentEncoding ?? String($0) }
        guard let share = parts.first else { return nil }
        self.host = host
        self.share = share
        self.subpath = Array(parts.dropFirst())
        self.user = url.user()
    }

    /// The URL to mount: the share only (sub-folders are reached inside the mount).
    public var mountURL: URL {
        var c = URLComponents()
        c.scheme = "smb"
        c.host = host
        c.user = user
        c.path = "/" + share
        return c.url!
    }

    /// Whether a mounted volume (its `volumeURLForRemounting`, e.g.
    /// `smb://user@server._smb._tcp.local/media`) is this share. Host names are
    /// compared without case and without a trailing `.local`/Bonjour suffix.
    public func isMounted(by remountURL: URL) -> Bool {
        guard remountURL.scheme?.lowercased() == "smb", let host = remountURL.host() else { return false }
        let parts = remountURL.path().split(separator: "/").map { $0.removingPercentEncoding ?? String($0) }
        guard let mountedShare = parts.first, parts.count == 1 else { return false }
        return Self.normalise(host) == Self.normalise(self.host)
            && mountedShare.caseInsensitiveCompare(share) == .orderedSame
    }

    static func normalise(_ host: String) -> String {
        var h = (host.removingPercentEncoding ?? host).lowercased()
        for suffix in ["._smb._tcp.local", ".local", "."] where h.hasSuffix(suffix) {
            h.removeLast(suffix.count)
        }
        return h
    }

    /// The library root inside a mount point.
    public func root(in mountPoint: URL) -> URL {
        subpath.reduce(mountPoint) { $0.appending(path: $1) }
    }
}
