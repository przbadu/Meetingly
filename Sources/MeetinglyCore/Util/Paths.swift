import Foundation

/// Every path Meetingly writes to lives under one documented directory (FR-55, NFR-4).
public enum AppPaths {
    /// Overridable so tests and the headless harness get an isolated sandbox.
    nonisolated(unsafe) public static var supportDirectoryOverride: URL?

    public static var supportDirectory: URL {
        if let override = supportDirectoryOverride { return override }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Meetingly", isDirectory: true)
    }

    public static var databaseURL: URL {
        supportDirectory.appendingPathComponent("meetingly.sqlite")
    }

    public static var recordingsDirectory: URL {
        supportDirectory.appendingPathComponent("Recordings", isDirectory: true)
    }

    public static var modelsDirectory: URL {
        supportDirectory.appendingPathComponent("Models", isDirectory: true)
    }

    public static var logsDirectory: URL {
        supportDirectory.appendingPathComponent("Logs", isDirectory: true)
    }

    /// In-progress capture chunks. Anything left here on launch is an interrupted
    /// recording to be recovered (NFR-12).
    public static var chunksDirectory: URL {
        supportDirectory.appendingPathComponent("Chunks", isDirectory: true)
    }

    public static func meetingChunksDirectory(_ meetingID: String) -> URL {
        chunksDirectory.appendingPathComponent(meetingID, isDirectory: true)
    }

    public static func createDirectories() throws {
        for url in [supportDirectory, recordingsDirectory, modelsDirectory, logsDirectory, chunksDirectory] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }
}

public enum DiskSpace {
    /// Free space in bytes on the volume holding the app's data directory.
    public static func availableBytes(at url: URL = AppPaths.supportDirectory) -> Int64 {
        let probe = FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent()
        let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let capacity = values?.volumeAvailableCapacityForImportantUsage {
            return Int64(capacity)
        }
        let attrs = try? FileManager.default.attributesOfFileSystem(forPath: probe.path)
        return (attrs?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    }

    /// FR-12: warn below 2 GB before starting a recording.
    public static let recordingWarningThreshold: Int64 = 2 * 1024 * 1024 * 1024

    public static func directorySize(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey],
            options: []
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
            total += Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? 0)
        }
        return total
    }

    public static func fileSize(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }
}
