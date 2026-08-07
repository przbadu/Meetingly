import EventKit
import Foundation
import MeetinglyCore

/// Answers the one question the v2 calendar design hinges on: when a Google account is
/// synced into macOS Calendar, does EventKit actually hand us a usable Google Meet
/// join link, and where does it live?
///
/// Run with `Meetingly --calendar-probe`. It reads upcoming events, reports which
/// fields carry a conferencing URL, and prints nothing that identifies the meetings
/// beyond what is needed to answer the question.
enum CalendarProbe {
    /// `print` buffers when stdout is redirected, and that buffer is lost if the
    /// process is killed while waiting on the permission dialog - which is exactly the
    /// case this probe has to survive.
    static func emit(_ text: String = "") {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    static func run(requestAccess: Bool) async -> Int32 {
        let store = EKEventStore()
        let status = EKEventStore.authorizationStatus(for: .event)
        emit("authorization status: \(describe(status))")

        if status != .fullAccess {
            guard requestAccess else {
                emit("")
                emit("UNRESOLVED: Meetingly does not have calendar access yet, and this run was")
                emit("asked not to prompt for it. Re-run with --calendar-probe --request and")
                emit("click Allow on the system dialog to settle the question.")
                return 2
            }
            emit("requesting full access (a system prompt will appear - click Allow)…")
            let granted = (try? await store.requestFullAccessToEvents()) ?? false
            emit("granted: \(granted)")
            guard granted else {
                emit("\nUNRESOLVED: calendar access was not granted, so the probe could not run.")
                return 2
            }
        }

        let calendars = store.calendars(for: .event)
        emit("\ncalendars: \(calendars.count)")
        for calendar in calendars {
            let source = calendar.source
            emit("  - \(calendar.title) [source: \(source?.title ?? "?") / \(describe(source?.sourceType))]")
        }

        let googleish = calendars.filter {
            let type = $0.source?.sourceType
            return type == .calDAV || type == .exchange || type == .subscribed
        }
        emit("\nnon-local calendars (where a synced Google account would appear): \(googleish.count)")

        let now = Date()
        let predicate = store.predicateForEvents(
            withStart: now.addingTimeInterval(-7 * 86_400),
            end: now.addingTimeInterval(30 * 86_400),
            calendars: nil)
        let events = store.events(matching: predicate).filter { !$0.isAllDay }
        emit("events in the -7/+30 day window: \(events.count)")

        var withURL = 0
        var withMeetInURL = 0
        var withMeetInNotes = 0
        var withMeetInLocation = 0
        var withAttendees = 0
        var samples: [String] = []

        for event in events {
            if event.url != nil { withURL += 1 }
            if let url = event.url?.absoluteString, isConferenceLink(url) {
                withMeetInURL += 1
                if samples.count < 3 { samples.append("url -> \(redactLink(url))") }
            }
            if let notes = event.notes, let found = firstConferenceLink(in: notes) {
                withMeetInNotes += 1
                if samples.count < 6 { samples.append("notes -> \(redactLink(found))") }
            }
            if let location = event.location, let found = firstConferenceLink(in: location) {
                withMeetInLocation += 1
                if samples.count < 9 { samples.append("location -> \(redactLink(found))") }
            }
            if !(event.attendees ?? []).isEmpty { withAttendees += 1 }
        }

        emit("\n--- where conferencing links actually land ---")
        emit("events with any .url set:            \(withURL)")
        emit("events with a conference link in .url:      \(withMeetInURL)")
        emit("events with a conference link in .notes:    \(withMeetInNotes)")
        emit("events with a conference link in .location: \(withMeetInLocation)")
        emit("events with a populated .attendees array:   \(withAttendees)")

        if !samples.isEmpty {
            emit("\nsample link locations (host kept, path redacted):")
            for sample in samples { emit("  \(sample)") }
        }

        let reachable = withMeetInURL + withMeetInNotes + withMeetInLocation
        emit("\n--- verdict ---")
        if events.isEmpty {
            emit("INCONCLUSIVE: no events in the window, so nothing to inspect.")
            return 3
        }
        if reachable > 0 {
            emit("RESOLVED: EventKit does expose conferencing links. A Join button can be built with no OAuth.")
            return 0
        }
        emit("RESOLVED (negative): events are visible but no conferencing link was found in url, notes, or location.")
        emit("A Join button would need another source, so the Google API path deserves reconsideration.")
        return 1
    }

    /// Meet, Zoom, Teams, and Webex links, which is enough to answer the question.
    static func isConferenceLink(_ text: String) -> Bool {
        let hosts = ["meet.google.com", "zoom.us", "teams.microsoft.com", "webex.com", "whereby.com"]
        let lower = text.lowercased()
        return hosts.contains { lower.contains($0) }
    }

    static func firstConferenceLink(in text: String) -> String? {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let range = NSRange(text.startIndex..., in: text)
        let matches = detector?.matches(in: text, range: range) ?? []
        for match in matches {
            if let url = match.url?.absoluteString, isConferenceLink(url) { return url }
        }
        return nil
    }

    /// Keeps the host so the shape of the answer is visible, drops the meeting id so
    /// the probe never prints something that could join a real call.
    static func redactLink(_ raw: String) -> String {
        guard let url = URL(string: raw), let host = url.host else { return "<link>" }
        return "https://\(host)/<redacted>"
    }

    static func describe(_ status: EKAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .fullAccess: return "fullAccess"
        case .writeOnly: return "writeOnly"
        @unknown default: return "unknown"
        }
    }

    static func describe(_ type: EKSourceType?) -> String {
        switch type {
        case .local: return "local"
        case .exchange: return "exchange"
        case .calDAV: return "calDAV"
        case .mobileMe: return "mobileMe"
        case .subscribed: return "subscribed"
        case .birthdays: return "birthdays"
        default: return "?"
        }
    }
}
