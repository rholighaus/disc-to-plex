import Foundation

public enum FreeSpace {
    /// Free bytes on the disk that holds `folder`, which need not exist yet; nil if unknown.
    public static func available(at folder: URL) -> Int64? {
        var url = folder.standardizedFileURL
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url.deleteLastPathComponent() }
        // Counts space macOS frees on demand, as Finder does; 0 or missing on some external disks.
        if let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, v > 0 { return v }
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).flatMap { $0 }.map(Int64.init)
    }
}
