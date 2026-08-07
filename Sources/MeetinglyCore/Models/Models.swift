import Foundation
import GRDB

/// Which side of the stereo capture a transcript segment came from.
/// `me` is the microphone (left channel), `them` is the process tap (right channel).
/// See PRD 10.1 - attribution is a channel lookup, not diarization.
public enum Channel: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    case me
    case them

    /// The user-facing label required by FR-28.
    public var displayLabel: String {
        switch self {
        case .me: return "You"
        case .them: return "Others"
        }
    }
}

/// How a meeting's audio was captured, which drives the degraded-mode banners of FR-10/FR-11.
public enum CaptureMode: String, Codable, Sendable, DatabaseValueConvertible {
    case full          // mic + process tap
    case micOnly       // system audio recording denied or tap failed
    case systemOnly    // microphone denied
    case none          // nothing available

    public var displayLabel: String {
        switch self {
        case .full: return "Mic + system audio"
        case .micOnly: return "Mic only"
        case .systemOnly: return "System audio only"
        case .none: return "No audio"
        }
    }
}

public enum TranscriptionStatus: String, Codable, Sendable, DatabaseValueConvertible {
    case pending
    case running
    case complete
    case failed
}

public enum SummaryStatus: String, Codable, Sendable, DatabaseValueConvertible {
    case notConfigured
    case pending
    case running
    case complete
    case failed
}

public struct Meeting: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable, Equatable {
    public static let databaseTableName = "meetings"

    public var id: String
    public var startedAt: Date
    public var endedAt: Date?
    public var title: String
    public var sourceApp: String?
    public var sourceAppName: String?
    public var calendarEventId: String?
    /// JSON array of attendee names from EventKit; nil without calendar access.
    public var attendees: String?
    public var audioPath: String?
    /// nil = follow the global "Keep recordings" setting; 1/0 = per-meeting override.
    public var keepAudio: Bool?
    public var captureMode: CaptureMode
    public var transcriptionStatus: TranscriptionStatus
    public var summaryStatus: SummaryStatus
    public var durationMS: Int
    public var transcriptionError: String?
    public var summaryError: String?

    public init(
        id: String = UUID().uuidString,
        startedAt: Date,
        endedAt: Date? = nil,
        title: String,
        sourceApp: String? = nil,
        sourceAppName: String? = nil,
        calendarEventId: String? = nil,
        attendees: String? = nil,
        audioPath: String? = nil,
        keepAudio: Bool? = nil,
        captureMode: CaptureMode = .full,
        transcriptionStatus: TranscriptionStatus = .pending,
        summaryStatus: SummaryStatus = .notConfigured,
        durationMS: Int = 0,
        transcriptionError: String? = nil,
        summaryError: String? = nil
    ) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.title = title
        self.sourceApp = sourceApp
        self.sourceAppName = sourceAppName
        self.calendarEventId = calendarEventId
        self.attendees = attendees
        self.audioPath = audioPath
        self.keepAudio = keepAudio
        self.captureMode = captureMode
        self.transcriptionStatus = transcriptionStatus
        self.summaryStatus = summaryStatus
        self.durationMS = durationMS
        self.transcriptionError = transcriptionError
        self.summaryError = summaryError
    }

    public var attendeeNames: [String] {
        guard let attendees, let data = attendees.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
    }

    public static func encodedAttendees(_ names: [String]) -> String? {
        guard !names.isEmpty, let data = try? JSONEncoder().encode(names) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

public struct Segment: Codable, FetchableRecord, MutablePersistableRecord, Identifiable, Sendable, Equatable {
    public static let databaseTableName = "segments"

    public var id: Int64?
    public var meetingId: String
    public var startMS: Int
    public var endMS: Int
    public var channel: Channel
    public var text: String
    public var engine: String

    public init(
        id: Int64? = nil,
        meetingId: String,
        startMS: Int,
        endMS: Int,
        channel: Channel,
        text: String,
        engine: String
    ) {
        self.id = id
        self.meetingId = meetingId
        self.startMS = startMS
        self.endMS = endMS
        self.channel = channel
        self.text = text
        self.engine = engine
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

public struct Note: Codable, FetchableRecord, MutablePersistableRecord, Identifiable, Sendable, Equatable {
    public static let databaseTableName = "notes"

    public var id: Int64?
    public var meetingId: String
    public var createdAt: Date
    /// Position on the meeting timeline (elapsed recorded, non-paused time).
    public var offsetMS: Int
    public var text: String

    public init(id: Int64? = nil, meetingId: String, createdAt: Date = Date(), offsetMS: Int, text: String) {
        self.id = id
        self.meetingId = meetingId
        self.createdAt = createdAt
        self.offsetMS = offsetMS
        self.text = text
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

public struct Highlight: Codable, FetchableRecord, MutablePersistableRecord, Identifiable, Sendable, Equatable {
    public static let databaseTableName = "highlights"

    public var id: Int64?
    public var meetingId: String
    public var offsetMS: Int
    public var createdAt: Date

    public init(id: Int64? = nil, meetingId: String, offsetMS: Int, createdAt: Date = Date()) {
        self.id = id
        self.meetingId = meetingId
        self.offsetMS = offsetMS
        self.createdAt = createdAt
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

/// A gap in the recording timeline (pause, sleep, device switch) - FR-14, FR-15, FR-9.
public struct Gap: Codable, FetchableRecord, MutablePersistableRecord, Identifiable, Sendable, Equatable {
    public static let databaseTableName = "gaps"

    public enum Reason: String, Codable, Sendable, DatabaseValueConvertible {
        case paused
        case sleep
        case deviceChange

        public var displayLabel: String {
            switch self {
            case .paused: return "Paused"
            case .sleep: return "Mac asleep"
            case .deviceChange: return "Audio device changed"
            }
        }
    }

    public var id: Int64?
    public var meetingId: String
    public var offsetMS: Int
    public var durationMS: Int
    public var reason: Reason

    public init(id: Int64? = nil, meetingId: String, offsetMS: Int, durationMS: Int, reason: Reason) {
        self.id = id
        self.meetingId = meetingId
        self.offsetMS = offsetMS
        self.durationMS = durationMS
        self.reason = reason
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

public struct StoredSummary: Codable, FetchableRecord, MutablePersistableRecord, Identifiable, Sendable, Equatable {
    public static let databaseTableName = "summaries"

    public var id: Int64?
    public var meetingId: String
    public var createdAt: Date
    public var model: String
    /// JSON payload matching `SummaryPayload` (PRD 10.4).
    public var json: String
    /// True once the user has hand-edited the summary (FR-36 regenerate warning).
    public var edited: Bool
    /// FR-49 / M5: lightweight local-only thumbs rating. nil = unrated.
    public var rating: Int?

    public init(
        id: Int64? = nil,
        meetingId: String,
        createdAt: Date = Date(),
        model: String,
        json: String,
        edited: Bool = false,
        rating: Int? = nil
    ) {
        self.id = id
        self.meetingId = meetingId
        self.createdAt = createdAt
        self.model = model
        self.json = json
        self.edited = edited
        self.rating = rating
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }

    public var payload: SummaryPayload? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(SummaryPayload.self, from: data)
    }
}

/// The structured-output schema from PRD 10.4, backing the five FR-33 summary sections.
public struct SummaryPayload: Codable, Sendable, Equatable {
    public struct ActionItem: Codable, Sendable, Equatable {
        public var owner: String
        public var task: String
        public init(owner: String, task: String) {
            self.owner = owner
            self.task = task
        }
    }

    public var overview: String
    public var keyPoints: [String]
    public var decisions: [String]
    public var actionItems: [ActionItem]
    public var openQuestions: [String]

    enum CodingKeys: String, CodingKey {
        case overview
        case keyPoints = "key_points"
        case decisions
        case actionItems = "action_items"
        case openQuestions = "open_questions"
    }

    public init(
        overview: String = "",
        keyPoints: [String] = [],
        decisions: [String] = [],
        actionItems: [ActionItem] = [],
        openQuestions: [String] = []
    ) {
        self.overview = overview
        self.keyPoints = keyPoints
        self.decisions = decisions
        self.actionItems = actionItems
        self.openQuestions = openQuestions
    }

    public var isEmpty: Bool {
        overview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && keyPoints.isEmpty && decisions.isEmpty && actionItems.isEmpty && openQuestions.isEmpty
    }

    public func encodedJSON() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}

/// A downloadable transcription model as described by the signed manifest (PRD 10.3).
public struct ModelRecord: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable, Equatable {
    public static let databaseTableName = "models"

    public var id: String
    public var engine: String
    public var version: String
    public var sizeBytes: Int64
    public var sha256: String
    public var installedAt: Date?
    public var path: String?

    public init(
        id: String,
        engine: String,
        version: String,
        sizeBytes: Int64,
        sha256: String,
        installedAt: Date? = nil,
        path: String? = nil
    ) {
        self.id = id
        self.engine = engine
        self.version = version
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
        self.installedAt = installedAt
        self.path = path
    }
}

/// A complete meeting with all associated rows - what the detail view and exporter consume.
public struct MeetingBundle: Sendable, Equatable {
    public var meeting: Meeting
    public var segments: [Segment]
    public var notes: [Note]
    public var highlights: [Highlight]
    public var gaps: [Gap]
    public var summary: StoredSummary?

    public init(
        meeting: Meeting,
        segments: [Segment] = [],
        notes: [Note] = [],
        highlights: [Highlight] = [],
        gaps: [Gap] = [],
        summary: StoredSummary? = nil
    ) {
        self.meeting = meeting
        self.segments = segments
        self.notes = notes
        self.highlights = highlights
        self.gaps = gaps
        self.summary = summary
    }
}
