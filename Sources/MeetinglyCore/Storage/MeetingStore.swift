import Foundation
import GRDB

public struct SearchResult: Sendable, Equatable, Identifiable {
    public var meeting: Meeting
    /// The matching text with surrounding context, for the results list.
    public var snippet: String
    public var id: String { meeting.id }

    public init(meeting: Meeting, snippet: String) {
        self.meeting = meeting
        self.snippet = snippet
    }
}

public struct SearchFilters: Sendable, Equatable {
    public var from: Date?
    public var to: Date?
    public var sourceApp: String?

    public init(from: Date? = nil, to: Date? = nil, sourceApp: String? = nil) {
        self.from = from
        self.to = to
        self.sourceApp = sourceApp
    }

    public var isEmpty: Bool { from == nil && to == nil && sourceApp == nil }
}

/// All reads and writes of meeting data go through this store, so deletion,
/// search indexing, and Spotlight stay in lockstep (FR-44).
public final class MeetingStore: @unchecked Sendable {
    public let dbQueue: DatabaseQueue

    /// Called after any change to a meeting so the Spotlight index can follow (FR-42).
    /// Set by the app layer; nil in tests.
    public var onMeetingChanged: ((MeetingBundle) -> Void)?
    public var onMeetingDeleted: ((String) -> Void)?

    public init(dbQueue: DatabaseQueue) {
        self.dbQueue = dbQueue
    }

    public convenience init(url: URL) throws {
        self.init(dbQueue: try MeetinglyDatabase.makeQueue(at: url))
    }

    public static func inMemory() throws -> MeetingStore {
        MeetingStore(dbQueue: try MeetinglyDatabase.makeInMemoryQueue())
    }

    // MARK: - Meetings

    public func save(_ meeting: Meeting) throws {
        try dbQueue.write { db in try meeting.save(db) }
        try reindex(meetingId: meeting.id)
    }

    public func meeting(id: String) throws -> Meeting? {
        try dbQueue.read { db in try Meeting.fetchOne(db, key: id) }
    }

    public func allMeetings() throws -> [Meeting] {
        try dbQueue.read { db in
            try Meeting.order(Column("startedAt").desc).fetchAll(db)
        }
    }

    public func meetings(matching filters: SearchFilters) throws -> [Meeting] {
        try dbQueue.read { db in
            var request = Meeting.order(Column("startedAt").desc)
            if let from = filters.from { request = request.filter(Column("startedAt") >= from) }
            if let to = filters.to { request = request.filter(Column("startedAt") <= to) }
            if let app = filters.sourceApp { request = request.filter(Column("sourceApp") == app) }
            return try request.fetchAll(db)
        }
    }

    public func sourceApps() throws -> [String] {
        try dbQueue.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT DISTINCT sourceApp FROM meetings WHERE sourceApp IS NOT NULL ORDER BY sourceApp")
        }
    }

    public func updateMeeting(id: String, _ mutate: (inout Meeting) -> Void) throws {
        try dbQueue.write { db in
            guard var meeting = try Meeting.fetchOne(db, key: id) else { return }
            mutate(&meeting)
            try meeting.update(db)
        }
        try reindex(meetingId: id)
    }

    /// FR-44: removes rows, FTS entries, audio, and notifies the Spotlight indexer.
    public func deleteMeeting(id: String) throws {
        let audioPath = try meeting(id: id)?.audioPath
        try dbQueue.write { db in
            _ = try Meeting.deleteOne(db, key: id)
            try db.execute(sql: "DELETE FROM meeting_fts WHERE meetingId = ?", arguments: [id])
        }
        if let audioPath { try? FileManager.default.removeItem(at: URL(fileURLWithPath: audioPath)) }
        try? FileManager.default.removeItem(at: AppPaths.meetingChunksDirectory(id))
        onMeetingDeleted?(id)
    }

    // MARK: - Segments

    public func replaceSegments(meetingId: String, segments: [Segment]) throws {
        try dbQueue.write { db in
            try db.execute(sql: "DELETE FROM segments WHERE meetingId = ?", arguments: [meetingId])
            for var segment in segments {
                segment.id = nil
                segment.meetingId = meetingId
                try segment.insert(db)
            }
        }
        try reindex(meetingId: meetingId)
    }

    public func appendSegments(meetingId: String, segments: [Segment]) throws {
        guard !segments.isEmpty else { return }
        try dbQueue.write { db in
            for var segment in segments {
                segment.id = nil
                segment.meetingId = meetingId
                try segment.insert(db)
            }
        }
        try reindex(meetingId: meetingId)
    }

    public func segments(meetingId: String) throws -> [Segment] {
        try dbQueue.read { db in
            try Segment.filter(Column("meetingId") == meetingId)
                .order(Column("startMS"), Column("id"))
                .fetchAll(db)
        }
    }

    /// FR-27: transcript corrections persist and are reflected in search after reindexing.
    public func updateSegmentText(id: Int64, text: String) throws {
        let meetingId: String? = try dbQueue.write { db in
            guard var segment = try Segment.fetchOne(db, key: id) else { return nil }
            segment.text = text
            try segment.update(db)
            return segment.meetingId
        }
        if let meetingId { try reindex(meetingId: meetingId) }
    }

    // MARK: - Notes & highlights

    @discardableResult
    public func addNote(_ note: Note) throws -> Note {
        var stored = note
        try dbQueue.write { db in try stored.insert(db) }
        try reindex(meetingId: note.meetingId)
        return stored
    }

    public func notes(meetingId: String) throws -> [Note] {
        try dbQueue.read { db in
            try Note.filter(Column("meetingId") == meetingId).order(Column("offsetMS")).fetchAll(db)
        }
    }

    /// The notes panel autosaves continuously (FR-19); rather than one row per keystroke,
    /// the panel owns a single "live note" row per anchor which this upserts.
    public func upsertNote(id: Int64?, meetingId: String, offsetMS: Int, text: String) throws -> Int64 {
        let rowID: Int64 = try dbQueue.write { db in
            if let id, var existing = try Note.fetchOne(db, key: id) {
                existing.text = text
                try existing.update(db)
                return id
            }
            var note = Note(meetingId: meetingId, offsetMS: offsetMS, text: text)
            try note.insert(db)
            return note.id ?? 0
        }
        try reindex(meetingId: meetingId)
        return rowID
    }

    public func deleteNote(id: Int64, meetingId: String) throws {
        try dbQueue.write { db in _ = try Note.deleteOne(db, key: id) }
        try reindex(meetingId: meetingId)
    }

    @discardableResult
    public func addHighlight(_ highlight: Highlight) throws -> Highlight {
        var stored = highlight
        try dbQueue.write { db in try stored.insert(db) }
        return stored
    }

    public func highlights(meetingId: String) throws -> [Highlight] {
        try dbQueue.read { db in
            try Highlight.filter(Column("meetingId") == meetingId).order(Column("offsetMS")).fetchAll(db)
        }
    }

    @discardableResult
    public func addGap(_ gap: Gap) throws -> Gap {
        var stored = gap
        try dbQueue.write { db in try stored.insert(db) }
        return stored
    }

    public func gaps(meetingId: String) throws -> [Gap] {
        try dbQueue.read { db in
            try Gap.filter(Column("meetingId") == meetingId).order(Column("offsetMS")).fetchAll(db)
        }
    }

    // MARK: - Summaries

    public func saveSummary(_ summary: StoredSummary) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "DELETE FROM summaries WHERE meetingId = ?", arguments: [summary.meetingId])
            var stored = summary
            try stored.insert(db)
        }
        try reindex(meetingId: summary.meetingId)
    }

    public func summary(meetingId: String) throws -> StoredSummary? {
        try dbQueue.read { db in
            try StoredSummary.filter(Column("meetingId") == meetingId)
                .order(Column("createdAt").desc).fetchOne(db)
        }
    }

    public func rateSummary(meetingId: String, rating: Int?) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "UPDATE summaries SET rating = ? WHERE meetingId = ?",
                arguments: [rating, meetingId])
        }
    }

    // MARK: - Bundles

    public func bundle(meetingId: String) throws -> MeetingBundle? {
        guard let meeting = try meeting(id: meetingId) else { return nil }
        return MeetingBundle(
            meeting: meeting,
            segments: try segments(meetingId: meetingId),
            notes: try notes(meetingId: meetingId),
            highlights: try highlights(meetingId: meetingId),
            gaps: try gaps(meetingId: meetingId),
            summary: try summary(meetingId: meetingId)
        )
    }

    // MARK: - Search

    /// FR-41: full-text search over titles, transcripts, notes, and summaries.
    public func search(_ query: String, filters: SearchFilters = SearchFilters()) throws -> [SearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return try meetings(matching: filters).map {
                SearchResult(meeting: $0, snippet: "")
            }
        }
        guard let pattern = FTS5Pattern(matchingAllPrefixesIn: trimmed) else { return [] }

        return try dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT meetingId,
                           snippet(meeting_fts, -1, '', '', '…', 20) AS snip
                    FROM meeting_fts
                    WHERE meeting_fts MATCH ?
                    ORDER BY rank
                    """,
                arguments: [pattern])

            var results: [SearchResult] = []
            for row in rows {
                let meetingId: String = row["meetingId"]
                guard let meeting = try Meeting.fetchOne(db, key: meetingId) else { continue }
                if let from = filters.from, meeting.startedAt < from { continue }
                if let to = filters.to, meeting.startedAt > to { continue }
                if let app = filters.sourceApp, meeting.sourceApp != app { continue }
                let snippet: String = row["snip"] ?? ""
                results.append(SearchResult(meeting: meeting, snippet: snippet))
            }
            return results
        }
    }

    /// Rebuilds the FTS row for one meeting and notifies the Spotlight indexer.
    public func reindex(meetingId: String) throws {
        let bundle = try bundle(meetingId: meetingId)
        guard let bundle else {
            try dbQueue.write { db in
                try db.execute(sql: "DELETE FROM meeting_fts WHERE meetingId = ?", arguments: [meetingId])
            }
            return
        }
        let transcript = bundle.segments.map(\.text).joined(separator: " ")
        let notes = bundle.notes.map(\.text).joined(separator: " ")
        let summaryText = bundle.summary?.payload.map(SearchIndexText.flatten) ?? ""

        try dbQueue.write { db in
            try db.execute(sql: "DELETE FROM meeting_fts WHERE meetingId = ?", arguments: [meetingId])
            try db.execute(
                sql: """
                    INSERT INTO meeting_fts (meetingId, title, transcript, notes, summary)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                arguments: [meetingId, bundle.meeting.title, transcript, notes, summaryText])
        }
        onMeetingChanged?(bundle)
    }

    public func reindexAll() throws {
        for meeting in try allMeetings() {
            try reindex(meetingId: meeting.id)
        }
    }

    // MARK: - Maintenance

    /// FR-46: auto-delete kept audio older than `age` while preserving everything else.
    /// Returns the ids of meetings whose audio was removed.
    @discardableResult
    public func pruneAudio(olderThan age: TimeInterval, now: Date = Date()) throws -> [String] {
        let cutoff = now.addingTimeInterval(-age)
        var pruned: [String] = []
        for meeting in try allMeetings() {
            guard let path = meeting.audioPath, meeting.startedAt < cutoff else { continue }
            // Never delete audio whose transcription has not succeeded (FR-17, NFR-13).
            guard meeting.transcriptionStatus == .complete else { continue }
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: path))
            try updateMeeting(id: meeting.id) { $0.audioPath = nil }
            pruned.append(meeting.id)
        }
        return pruned
    }

    /// Storage & Privacy pane (FR-46).
    public func totalAudioBytes() throws -> Int64 {
        try allMeetings().reduce(Int64(0)) { total, meeting in
            guard let path = meeting.audioPath else { return total }
            return total + DiskSpace.fileSize(URL(fileURLWithPath: path))
        }
    }

    public func audioBytes(meetingId: String) throws -> Int64 {
        guard let path = try meeting(id: meetingId)?.audioPath else { return 0 }
        return DiskSpace.fileSize(URL(fileURLWithPath: path))
    }

    /// Meetings whose transcription still needs to run (FR-25 queue, NFR-12 recovery).
    public func meetingsPendingTranscription() throws -> [Meeting] {
        try dbQueue.read { db in
            try Meeting
                .filter([TranscriptionStatus.pending.rawValue, TranscriptionStatus.failed.rawValue]
                    .contains(Column("transcriptionStatus")))
                .filter(Column("audioPath") != nil)
                .order(Column("startedAt"))
                .fetchAll(db)
        }
    }

    /// Meetings queued for summarization (FR-34 retry-on-reachable).
    public func meetingsPendingSummary() throws -> [Meeting] {
        try dbQueue.read { db in
            try Meeting
                .filter([SummaryStatus.pending.rawValue, SummaryStatus.failed.rawValue]
                    .contains(Column("summaryStatus")))
                .filter(Column("transcriptionStatus") == TranscriptionStatus.complete.rawValue)
                .order(Column("startedAt"))
                .fetchAll(db)
        }
    }
}

public enum SearchIndexText {
    public static func flatten(_ payload: SummaryPayload) -> String {
        var parts: [String] = [payload.overview]
        parts.append(contentsOf: payload.keyPoints)
        parts.append(contentsOf: payload.decisions)
        parts.append(contentsOf: payload.actionItems.map { "\($0.owner) \($0.task)" })
        parts.append(contentsOf: payload.openQuestions)
        return parts.joined(separator: " ")
    }
}
