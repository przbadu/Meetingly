import Foundation
import GRDB

/// The SQLite schema of PRD 10.5, plus the FTS5 index that powers library search (FR-41).
public enum MeetinglyDatabase {
    public static func makeQueue(at url: URL) throws -> DatabaseQueue {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        let queue = try DatabaseQueue(path: url.path, configuration: config)
        try migrator.migrate(queue)
        return queue
    }

    public static func makeInMemoryQueue() throws -> DatabaseQueue {
        var config = Configuration()
        config.foreignKeysEnabled = true
        let queue = try DatabaseQueue(configuration: config)
        try migrator.migrate(queue)
        return queue
    }

    public static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1") { db in
            try db.create(table: "meetings") { t in
                t.column("id", .text).primaryKey()
                t.column("startedAt", .datetime).notNull()
                t.column("endedAt", .datetime)
                t.column("title", .text).notNull()
                t.column("sourceApp", .text)
                t.column("sourceAppName", .text)
                t.column("calendarEventId", .text)
                t.column("attendees", .text)
                t.column("audioPath", .text)
                t.column("keepAudio", .boolean)
                t.column("captureMode", .text).notNull().defaults(to: CaptureMode.full.rawValue)
                t.column("transcriptionStatus", .text).notNull()
                    .defaults(to: TranscriptionStatus.pending.rawValue)
                t.column("summaryStatus", .text).notNull()
                    .defaults(to: SummaryStatus.notConfigured.rawValue)
                t.column("durationMS", .integer).notNull().defaults(to: 0)
                t.column("transcriptionError", .text)
                t.column("summaryError", .text)
            }
            try db.create(index: "meetings_startedAt", on: "meetings", columns: ["startedAt"])

            try db.create(table: "segments") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("meetingId", .text).notNull()
                    .references("meetings", onDelete: .cascade)
                t.column("startMS", .integer).notNull()
                t.column("endMS", .integer).notNull()
                t.column("channel", .text).notNull().check { ["me", "them"].contains($0) }
                t.column("text", .text).notNull()
                t.column("engine", .text).notNull()
            }
            try db.create(index: "segments_meeting", on: "segments", columns: ["meetingId", "startMS"])

            try db.create(table: "summaries") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("meetingId", .text).notNull()
                    .references("meetings", onDelete: .cascade)
                t.column("createdAt", .datetime).notNull()
                t.column("model", .text).notNull()
                t.column("json", .text).notNull()
                t.column("edited", .boolean).notNull().defaults(to: false)
                t.column("rating", .integer)
            }
            try db.create(index: "summaries_meeting", on: "summaries", columns: ["meetingId"])

            try db.create(table: "notes") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("meetingId", .text).notNull()
                    .references("meetings", onDelete: .cascade)
                t.column("createdAt", .datetime).notNull()
                t.column("offsetMS", .integer).notNull()
                t.column("text", .text).notNull()
            }
            try db.create(index: "notes_meeting", on: "notes", columns: ["meetingId"])

            try db.create(table: "highlights") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("meetingId", .text).notNull()
                    .references("meetings", onDelete: .cascade)
                t.column("offsetMS", .integer).notNull()
                t.column("createdAt", .datetime).notNull()
            }
            try db.create(index: "highlights_meeting", on: "highlights", columns: ["meetingId"])

            try db.create(table: "gaps") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("meetingId", .text).notNull()
                    .references("meetings", onDelete: .cascade)
                t.column("offsetMS", .integer).notNull()
                t.column("durationMS", .integer).notNull()
                t.column("reason", .text).notNull()
            }
            try db.create(index: "gaps_meeting", on: "gaps", columns: ["meetingId"])

            try db.create(table: "models") { t in
                t.column("id", .text).primaryKey()
                t.column("engine", .text).notNull()
                t.column("version", .text).notNull()
                t.column("sizeBytes", .integer).notNull()
                t.column("sha256", .text).notNull()
                t.column("installedAt", .datetime)
                t.column("path", .text)
            }

            // One FTS5 row per meeting, holding everything searchable about it.
            // Rebuilt on change rather than synchronized per-row, which keeps
            // search semantics simple and matches the corpus size in NFR-10.
            try db.create(virtualTable: "meeting_fts", using: FTS5()) { t in
                t.tokenizer = .porter(wrapping: .unicode61())
                t.column("meetingId").notIndexed()
                t.column("title")
                t.column("transcript")
                t.column("notes")
                t.column("summary")
            }
        }

        return migrator
    }
}
