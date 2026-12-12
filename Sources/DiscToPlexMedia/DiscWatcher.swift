import DiscToPlexCore
import DiskArbitration
import Foundation

/// An optical disc in a drive (or a disc folder/ISO opened by hand).
public struct DetectedDisc: Sendable, Equatable, Identifiable {
    public var id: String { bsdName ?? source.argument }
    /// `disk4`; nil for folders and ISOs.
    public var bsdName: String?
    public var volumeLabel: String?
    public var kind: DiscKind
    public var source: MakeMKVArguments.Source

    public init(bsdName: String?, volumeLabel: String?, kind: DiscKind, source: MakeMKVArguments.Source) {
        self.bsdName = bsdName
        self.volumeLabel = volumeLabel
        self.kind = kind
        self.source = source
    }

    /// A folder containing VIDEO_TS or BDMV, or an .iso file.
    public static func fromFile(_ url: URL) -> DetectedDisc? {
        let fm = FileManager.default
        if url.pathExtension.lowercased() == "iso" {
            return DetectedDisc(bsdName: nil, volumeLabel: url.deletingPathExtension().lastPathComponent, kind: .bluray, source: .iso(url.path))
        }
        let folder = ["VIDEO_TS", "BDMV"].contains(url.lastPathComponent.uppercased()) ? url.deletingLastPathComponent() : url
        let kind: DiscKind
        if fm.fileExists(atPath: folder.appending(path: "BDMV").path) {
            kind = isUHD(folder) ? .uhd : .bluray   // CERTIFICATE exists on plain Blu-rays too
        } else if fm.fileExists(atPath: folder.appending(path: "VIDEO_TS").path) {
            kind = .dvd
        } else {
            return nil
        }
        return DetectedDisc(bsdName: nil, volumeLabel: folder.lastPathComponent, kind: kind, source: .folder(folder.path))
    }

    /// UHD discs carry `BDMV/index.bdmv` version "0300".
    static func isUHD(_ folder: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: folder.appending(path: "BDMV/index.bdmv")),
              let head = try? handle.read(upToCount: 8) else { return false }
        return String(decoding: head, as: UTF8.self) == "INDX0300"
    }
}

/// Watches for DVD and Blu-ray media with DiskArbitration.
///
/// A disc is reported once its volume is mounted, because the volume label is what
/// identification starts from. Callbacks arrive on the main queue.
public final class DiscWatcher: @unchecked Sendable {
    public var onInsert: ((DetectedDisc) -> Void)?
    public var onRemove: ((String) -> Void)?

    private let session: DASession
    private var reported: Set<String> = []

    public init?() {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return nil }
        self.session = session
    }

    public func start() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        DASessionSetDispatchQueue(session, .main)
        DARegisterDiskAppearedCallback(session, nil, { disk, context in
            Unmanaged<DiscWatcher>.fromOpaque(context!).takeUnretainedValue().examine(disk)
        }, context)
        DARegisterDiskDescriptionChangedCallback(session, nil, nil, { disk, _, context in
            Unmanaged<DiscWatcher>.fromOpaque(context!).takeUnretainedValue().examine(disk)
        }, context)
        DARegisterDiskDisappearedCallback(session, nil, { disk, context in
            Unmanaged<DiscWatcher>.fromOpaque(context!).takeUnretainedValue().gone(disk)
        }, context)
    }

    public func stop() {
        DASessionSetDispatchQueue(session, nil)
    }

    /// Ejects through DiskArbitration (call only from a live `ActionPerformer`).
    public func eject(bsdName: String) async throws {
        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName) else { throw EjectError.notFound(bsdName) }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let box = Unmanaged.passRetained(ContinuationBox(cont)).toOpaque()
            DADiskUnmount(disk, DADiskUnmountOptions(kDADiskUnmountOptionWhole), { disk, dissenter, context in
                let box = Unmanaged<ContinuationBox>.fromOpaque(context!)
                if let dissenter {
                    box.takeRetainedValue().cont.resume(throwing: EjectError.refused(DADissenterGetStatus(dissenter)))
                    return
                }
                DADiskEject(disk, DADiskEjectOptions(kDADiskEjectOptionDefault), { _, dissenter, context in
                    let box = Unmanaged<ContinuationBox>.fromOpaque(context!).takeRetainedValue()
                    if let dissenter { box.cont.resume(throwing: EjectError.refused(DADissenterGetStatus(dissenter))) }
                    else { box.cont.resume() }
                }, context)
            }, box)
        }
    }

    public enum EjectError: Error, Equatable {
        case notFound(String)
        case refused(DAReturn)
    }

    final class ContinuationBox {
        let cont: CheckedContinuation<Void, Error>
        init(_ cont: CheckedContinuation<Void, Error>) { self.cont = cont }
    }

    private func examine(_ disk: DADisk) {
        guard let info = DADiskCopyDescription(disk) as? [CFString: Any],
              let kind = Self.kind(info[kDADiskDescriptionMediaKindKey] as? String),
              let bsd = info[kDADiskDescriptionMediaBSDNameKey] as? String,
              info[kDADiskDescriptionVolumePathKey] != nil,
              !reported.contains(bsd) else { return }
        reported.insert(bsd)
        let label = info[kDADiskDescriptionVolumeNameKey] as? String
        onInsert?(DetectedDisc(bsdName: bsd, volumeLabel: label, kind: kind, source: .device("/dev/r\(bsd)")))
    }

    private func gone(_ disk: DADisk) {
        guard let bsd = DADiskGetBSDName(disk).map({ String(cString: $0) }), reported.remove(bsd) != nil else { return }
        onRemove?(bsd)
    }

    /// IOKit media classes. UHD discs report IOBDMedia too; MakeMKV tells them apart later.
    static func kind(_ mediaKind: String?) -> DiscKind? {
        switch mediaKind {
        case "IODVDMedia": return .dvd
        case "IOBDMedia": return .bluray
        default: return nil
        }
    }
}
