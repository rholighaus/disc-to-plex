import DiscToPlexCore
import Foundation
import NetFS

public protocol SMBMounting: Sendable {
    /// Where the share is mounted now, if it is (read-only check).
    func mountPoint(for share: SMBShare) -> URL?
    /// Mounts the share (or finds it mounted) and returns the mount point.
    func mount(_ share: SMBShare) async throws -> URL
}

public enum MountError: Error, Equatable, CustomStringConvertible {
    case cancelled
    case failed(share: String, status: Int32)
    case noMountPoint(String)

    public var description: String {
        switch self {
        case .cancelled: return "Connecting to the share was cancelled."
        case .failed(let share, let status):
            let reason: String
            switch status {
            case ENETFSNOSHARESAVAIL, -6003: reason = "no shares available to this account"
            case ENETFSACCOUNTRESTRICTED: reason = "the account is restricted"
            case -6602: reason = "mount failed"
            case ..<0: reason = "OSStatus"
            default: reason = String(cString: strerror(status))
            }
            return "Could not connect to \(share) (\(status): \(reason)). Check the address, and that the server is on."
        case .noMountPoint(let share): return "The share \(share) was mounted, but macOS did not say where."
        }
    }
}

/// Mounts SMB shares with NetFS, the framework Finder uses. Credentials are macOS's
/// business: it uses the Keychain entry if there is one and otherwise shows its own
/// sign-in dialog, so this app never sees the password.
///
/// Mounting writes no files, so it also happens in dry-run: without the share the
/// app can't check whether a film is already in the library (docs/DECISIONS.md).
public struct SMBMounter: SMBMounting {
    let allowUI: Bool
    /// `allowUI: false` never shows the sign-in dialog (tests).
    public init(allowUI: Bool = true) { self.allowUI = allowUI }

    public func mountPoint(for share: SMBShare) -> URL? {
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeURLForRemountingKey],
                                                            options: [.skipHiddenVolumes]) ?? []
        return volumes.first { volume in
            guard let remount = try? volume.resourceValues(forKeys: [.volumeURLForRemountingKey]).volumeURLForRemounting else { return false }
            return share.isMounted(by: remount)
        }
    }

    public func mount(_ share: SMBShare) async throws -> URL {
        if let existing = mountPoint(for: share) { return existing }
        let open = NSMutableDictionary()
        open[kNAUIOptionKey] = allowUI ? kNAUIOptionAllowUI : kNAUIOptionNoUI
        let mountOptions = NSMutableDictionary()
        let shareName = share.share
        let point: URL = try await withCheckedThrowingContinuation { cont in
            var request: AsyncRequestID?
            let status = NetFSMountURLAsync(share.mountURL as CFURL, nil, nil, nil, open, mountOptions, &request, .global()) { status, _, mountpoints in
                switch status {
                case 0, EEXIST:
                    if let path = (mountpoints as? [String])?.first {
                        cont.resume(returning: URL(filePath: path, directoryHint: .isDirectory))
                    } else {
                        cont.resume(throwing: MountError.noMountPoint(shareName))
                    }
                case ECANCELED, -128:   // -128 is userCanceledErr (NetFS.h)
                    cont.resume(throwing: MountError.cancelled)
                default:
                    cont.resume(throwing: MountError.failed(share: shareName, status: status))
                }
            }
            if status != 0 { cont.resume(throwing: MountError.failed(share: shareName, status: status)) }
        }
        // EEXIST can come without a mount point list; the volume list knows.
        return point
    }
}
