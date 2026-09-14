import EventKit
import Foundation

/// Reads upcoming meetings from macOS Calendar.
///
/// This is the zero-network path. If the user has a Google or Exchange account in
/// System Settings, macOS is already syncing it whether Meetingly is installed or not;
/// this reads what has already arrived, sees no token, and adds no request that anyone
/// upstream can observe. The honest claim is "Meetingly adds no network traffic of its
/// own", not "your calendar never touches the network".
public final class EventKitCalendarProvider: CalendarProvider, @unchecked Sendable {
    public let id = "eventkit"
    public let displayName = "macOS Calendar"

    private let store: EKEventStore
    /// Links the user pasted for a recurring series, keyed by the series identifier.
    /// EventKit has no conferencing API, so this is the escape hatch when a platform
    /// writes its link somewhere unreadable.
    private let linkOverrides: () -> [String: URL]

    public init(store: EKEventStore = EKEventStore(), linkOverrides: @escaping () -> [String: URL] = { [:] }) {
        self.store = store
        self.linkOverrides = linkOverrides
    }

    public var isAuthorized: Bool {
        get async { EKEventStore.authorizationStatus(for: .event) == .fullAccess }
    }

    public nonisolated var authorizationStatus: EKAuthorizationStatus {
        EKEventStore.authorizationStatus(for: .event)
    }

    public func requestAccess() async -> Bool {
        (try? await store.requestFullAccessToEvents()) ?? false
    }

    public func calendarTitles() async -> [String] {
        guard await isAuthorized else { return [] }
        return store.calendars(for: .event).map(\.title).sorted()
    }

    public func events(from start: Date, to end: Date) async throws -> [UpcomingMeeting] {
        guard await isAuthorized else { return [] }
        let overrides = linkOverrides()
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return store.events(matching: predicate).compactMap { event in
            Self.convert(event, overrides: overrides)
        }
    }

    /// Projects an `EKEvent` down to what the interface needs, reading the body only to
    /// extract a link and letting it go in the same call. The body is never stored.
    static func convert(_ event: EKEvent, overrides: [String: URL]) -> UpcomingMeeting? {
        guard let identifier = event.calendarItemIdentifier as String?, !identifier.isEmpty,
            let start = event.startDate, let end = event.endDate
        else { return nil }

        let seriesKey = event.calendarItemExternalIdentifier ?? identifier
        let link = MeetingLinkResolver.resolve(
            url: event.url,
            location: event.location,
            notes: event.notes,
            userSupplied: overrides[seriesKey])

        let looksLikeCall =
            link == nil
            && MeetingLinkResolver.mentionsConferencingWithoutLink(
                location: event.location, notes: event.notes)

        return UpcomingMeeting(
            id: identifier,
            title: event.title?.isEmpty == false ? event.title! : "Untitled meeting",
            startsAt: start,
            endsAt: end,
            isAllDay: event.isAllDay,
            attendeeNames: attendeeNames(event),
            organizerName: event.organizer?.name,
            calendarTitle: event.calendar?.title ?? "",
            link: link,
            looksLikeCallWithoutLink: looksLikeCall,
            isDeclined: isDeclined(event))
    }

    /// EventKit does not always synthesize a display name, and an invite addressed to a
    /// bare address yields a participant with a nil `name`. Falling back to the address
    /// local-part keeps the attendee list useful without carrying the full address into
    /// the summarization prompt.
    static func attendeeNames(_ event: EKEvent) -> [String] {
        (event.attendees ?? []).compactMap { participant in
            if let name = participant.name, !name.isEmpty { return name }
            guard let url = participant.url as URL?, url.scheme?.lowercased() == "mailto" else {
                return nil
            }
            let address = url.absoluteString.replacingOccurrences(of: "mailto:", with: "")
            let local = address.split(separator: "@").first.map(String.init)
            guard let local, !local.isEmpty else { return nil }
            return local.replacingOccurrences(of: ".", with: " ").capitalized
        }
    }

    /// The user's own response, which is the strongest signal they are not attending.
    static func isDeclined(_ event: EKEvent) -> Bool {
        guard let attendees = event.attendees else { return false }
        return attendees.contains { $0.isCurrentUser && $0.participantStatus == .declined }
    }
}

/// The one link EventKit does reliably expose: a URL that opens the event in Calendar.
/// It is the fallback when no conferencing link could be extracted, so the user is one
/// click from the invite rather than stranded.
public enum CalendarDeepLink {
    public static func openEvent(identifier: String) -> URL? {
        URL(string: "ical://ekevent/\(identifier)")
    }
}
