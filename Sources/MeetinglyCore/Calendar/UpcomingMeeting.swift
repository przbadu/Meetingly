import Foundation

/// A calendar event Meetingly might record, reduced to exactly what the interface and
/// the capture path need.
///
/// This is deliberately a projection rather than a copy of the event. Event bodies
/// routinely contain agendas, dial-in PINs, and confidential context; the resolver
/// reads them, extracts a link, and this type carries the link forward while the body
/// goes out of scope. Nothing here is written to the database or sent to a
/// summarization provider except the title and attendee names, which v1 already sent.
public struct UpcomingMeeting: Sendable, Equatable, Identifiable {
    /// The calendar's stable identifier for the event, used to link a recording back
    /// to it and to remember per-event choices.
    public var id: String
    public var title: String
    public var startsAt: Date
    public var endsAt: Date
    public var isAllDay: Bool
    /// Names only. Email addresses are deliberately not carried: attendees flow into
    /// the summarization prompt, and addresses would quietly send a company directory
    /// to whichever provider the user configured.
    public var attendeeNames: [String]
    public var organizerName: String?
    public var calendarTitle: String
    public var link: ConferenceLink?
    /// True when the event looks like a video call but no link could be extracted, so
    /// the interface offers Record only and says why.
    public var looksLikeCallWithoutLink: Bool
    /// The user declined the invitation, which is the strongest signal they are not
    /// attending.
    public var isDeclined: Bool

    public init(
        id: String,
        title: String,
        startsAt: Date,
        endsAt: Date,
        isAllDay: Bool = false,
        attendeeNames: [String] = [],
        organizerName: String? = nil,
        calendarTitle: String = "",
        link: ConferenceLink? = nil,
        looksLikeCallWithoutLink: Bool = false,
        isDeclined: Bool = false
    ) {
        self.id = id
        self.title = title
        self.startsAt = startsAt
        self.endsAt = endsAt
        self.isAllDay = isAllDay
        self.attendeeNames = attendeeNames
        self.organizerName = organizerName
        self.calendarTitle = calendarTitle
        self.link = link
        self.looksLikeCallWithoutLink = looksLikeCallWithoutLink
        self.isDeclined = isDeclined
    }

    public var durationMS: Int {
        max(0, Int(endsAt.timeIntervalSince(startsAt) * 1000))
    }

    public func isInProgress(at now: Date = Date()) -> Bool {
        now >= startsAt && now < endsAt
    }

    /// Whether the meeting is close enough that offering to record it is useful rather
    /// than noise.
    public func isImminent(at now: Date = Date(), within window: TimeInterval = 300) -> Bool {
        let secondsUntilStart = startsAt.timeIntervalSince(now)
        return secondsUntilStart <= window && secondsUntilStart > -window
    }

    public func relativeLabel(at now: Date = Date()) -> String {
        if isInProgress(at: now) {
            let elapsed = Int(now.timeIntervalSince(startsAt) / 60)
            return elapsed < 1 ? "Now" : "Started \(elapsed) min ago"
        }
        let seconds = startsAt.timeIntervalSince(now)
        if seconds < 0 { return "Ended" }
        let minutes = Int(seconds / 60)
        if minutes < 1 { return "In under a minute" }
        if minutes < 60 { return "In \(minutes) min" }
        let hours = minutes / 60
        if hours < 24 { return "In \(hours)h \(minutes % 60)m" }
        return "In \(hours / 24)d"
    }
}

/// Why a calendar event was left out of the upcoming list, which the interface uses to
/// explain an empty list rather than just showing nothing.
public enum MeetingFilterReason: String, Sendable, Equatable {
    case allDay
    case declined
    case noAttendeesAndNoLink
    case outsideWindow
    case excludedCalendar
    case tooLong

    public var explanation: String {
        switch self {
        case .allDay: return "All-day events are not meetings."
        case .declined: return "You declined this invitation."
        case .noAttendeesAndNoLink:
            return "No other attendees and no conferencing link, so this looks like a personal block."
        case .outsideWindow: return "Outside the window Meetingly looks ahead."
        case .excludedCalendar: return "This calendar is excluded in Settings."
        case .tooLong: return "Longer than a working day, so more likely a holiday or trip."
        }
    }
}

/// Decides which calendar events are worth showing, kept separate from EventKit so the
/// rules are testable without a calendar store or a permission prompt.
public struct UpcomingMeetingFilter: Sendable {
    /// How far ahead the list looks.
    public var lookAheadSeconds: TimeInterval
    /// How long a meeting stays in the list after it was due to start, so a call joined
    /// late is still one click away.
    public var lookBehindSeconds: TimeInterval
    public var excludedCalendarTitles: Set<String>
    /// Events longer than this are treated as blocks rather than meetings.
    public var maximumDurationSeconds: TimeInterval
    public var hideDeclined: Bool
    /// A solo event with no link is a focus block, not a meeting. Some users do want
    /// to record those, so this is a preference rather than a rule.
    public var hideSoloEvents: Bool

    public init(
        lookAheadSeconds: TimeInterval = 12 * 3600,
        lookBehindSeconds: TimeInterval = 15 * 60,
        excludedCalendarTitles: Set<String> = [],
        maximumDurationSeconds: TimeInterval = 8 * 3600,
        hideDeclined: Bool = true,
        hideSoloEvents: Bool = true
    ) {
        self.lookAheadSeconds = lookAheadSeconds
        self.lookBehindSeconds = lookBehindSeconds
        self.excludedCalendarTitles = excludedCalendarTitles
        self.maximumDurationSeconds = maximumDurationSeconds
        self.hideDeclined = hideDeclined
        self.hideSoloEvents = hideSoloEvents
    }

    /// Returns nil when the meeting should be shown, or the reason it was filtered out.
    public func reasonToHide(_ meeting: UpcomingMeeting, now: Date = Date()) -> MeetingFilterReason? {
        if meeting.isAllDay { return .allDay }
        if excludedCalendarTitles.contains(meeting.calendarTitle) { return .excludedCalendar }
        if hideDeclined, meeting.isDeclined { return .declined }
        if Double(meeting.durationMS) / 1000 > maximumDurationSeconds { return .tooLong }

        if meeting.endsAt < now.addingTimeInterval(-lookBehindSeconds) { return .outsideWindow }
        if meeting.startsAt > now.addingTimeInterval(lookAheadSeconds) { return .outsideWindow }

        // A link is the strongest evidence something is a call, so it overrides the
        // solo-event rule: a one-person Meet link is still a meeting the user may join.
        if hideSoloEvents, meeting.attendeeNames.isEmpty, meeting.link == nil,
            !meeting.looksLikeCallWithoutLink
        {
            return .noAttendeesAndNoLink
        }
        return nil
    }

    public func apply(to meetings: [UpcomingMeeting], now: Date = Date()) -> [UpcomingMeeting] {
        meetings
            .filter { reasonToHide($0, now: now) == nil }
            .sorted { $0.startsAt < $1.startsAt }
    }
}

/// The calendar layer behind a protocol, so EventKit is an implementation rather than
/// an assumption. A provider that talks to a calendar API directly would conform to
/// this without anything above it changing.
public protocol CalendarProvider: AnyObject, Sendable {
    var id: String { get }
    var displayName: String { get }
    /// Whether this provider can currently return events, which for EventKit means the
    /// permission was granted.
    var isAuthorized: Bool { get async }
    /// Requests whatever access the provider needs. Returns the resulting authorization.
    func requestAccess() async -> Bool
    /// Events overlapping the window, unfiltered. Filtering is the caller's job so the
    /// rules stay testable in one place.
    func events(from: Date, to: Date) async throws -> [UpcomingMeeting]
    /// The titles of every calendar the provider can see, for the exclusion setting.
    func calendarTitles() async -> [String]
}
