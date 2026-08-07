import Foundation
import os

/// Diagnostic logging that never records meeting content (FR-49).
///
/// Callers must pass only structural facts - counts, durations, states, error classes.
/// The `redact` helper exists so accidental content is truncated rather than written out.
public enum Log {
    public enum Category: String {
        case app, capture, detection, transcription, summarization, storage, update, model
    }

    nonisolated(unsafe) private static var loggers: [String: Logger] = [:]
    private static let lock = NSLock()

    private static func logger(_ category: Category) -> Logger {
        lock.lock()
        defer { lock.unlock() }
        if let existing = loggers[category.rawValue] { return existing }
        let created = Logger(subsystem: "com.meetingly.app", category: category.rawValue)
        loggers[category.rawValue] = created
        return created
    }

    /// Set false in tests to keep output quiet.
    nonisolated(unsafe) public static var fileLoggingEnabled = true

    public static func info(_ category: Category, _ message: String) {
        logger(category).info("\(message, privacy: .public)")
        append(category, "INFO", message)
    }

    public static func error(_ category: Category, _ message: String) {
        logger(category).error("\(message, privacy: .public)")
        append(category, "ERROR", message)
    }

    public static func debug(_ category: Category, _ message: String) {
        logger(category).debug("\(message, privacy: .public)")
    }

    /// Replaces user content with a length-only description so logs stay content-free.
    public static func redact(_ text: String) -> String {
        "<\(text.count) chars>"
    }

    private static let fileLock = NSLock()

    private static func append(_ category: Category, _ level: String, _ message: String) {
        guard fileLoggingEnabled else { return }
        fileLock.lock()
        defer { fileLock.unlock() }
        let line = "\(ISO8601DateFormatter().string(from: Date())) [\(level)] [\(category.rawValue)] \(message)\n"
        let url = AppPaths.logsDirectory.appendingPathComponent("meetingly.log")
        try? FileManager.default.createDirectory(at: AppPaths.logsDirectory, withIntermediateDirectories: true)
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }

    /// FR-49: local diagnostic logs are user-viewable and deletable.
    public static func clearLogs() {
        fileLock.lock()
        defer { fileLock.unlock() }
        try? FileManager.default.removeItem(at: AppPaths.logsDirectory)
        try? FileManager.default.createDirectory(at: AppPaths.logsDirectory, withIntermediateDirectories: true)
    }

    public static func logFileURL() -> URL {
        AppPaths.logsDirectory.appendingPathComponent("meetingly.log")
    }
}
