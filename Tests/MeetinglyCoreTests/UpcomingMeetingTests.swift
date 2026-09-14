import XCTest

@testable import MeetinglyCore

final class UpcomingMeetingFilterTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_754_560_000)

    private func meeting(
        title: String = "Standup",
        startsIn minutes: Double = 10,
        durationMinutes: Double = 30,
        attendees: [String] = ["Dana"],
        link: ConferenceLink? = nil,
        isAllDay: Bool = false,
        isDeclined: Bool = false,
        calendar: String = "Work",
        looksLikeCallWithoutLink: Bool = false
    ) -> UpcomingMeeting {
        let start = now.addingTimeInterval(minutes * 60)
        return UpcomingMeeting(
            id: UUID().uuidString,
            title: title,
            startsAt: start,
            endsAt: start.addingTimeInterval(durationMinutes * 60),
            isAllDay: isAllDay,
            attendeeNames: attendees,
            calendarTitle: calendar,
            link: link,
            looksLikeCallWithoutLink: looksLikeCallWithoutLink,
            isDeclined: isDeclined)
    }

    private var meetLink: ConferenceLink {
        ConferenceLink(
            url: URL(string: "https://meet.google.com/abc-defg-hij")!,
            platform: .googleMeet,
            source: .eventURL)
    }

    func testAnOrdinaryUpcomingMeetingIsShown() {
        XCTAssertNil(UpcomingMeetingFilter().reasonToHide(meeting(), now: now))
    }

    func testAllDayEventsAreNotMeetings() {
        XCTAssertEqual(
            UpcomingMeetingFilter().reasonToHide(meeting(isAllDay: true), now: now), .allDay)
    }

    func testDeclinedInvitationsAreHiddenByDefault() {
        XCTAssertEqual(
            UpcomingMeetingFilter().reasonToHide(meeting(isDeclined: true), now: now), .declined)

        var filter = UpcomingMeetingFilter()
        filter.hideDeclined = false
        XCTAssertNil(filter.reasonToHide(meeting(isDeclined: true), now: now))
    }

    func testASoloBlockWithNoLinkIsNotAMeeting() {
        // Focus time and personal blocks would otherwise flood the list.
        XCTAssertEqual(
            UpcomingMeetingFilter().reasonToHide(meeting(attendees: []), now: now),
            .noAttendeesAndNoLink)
    }

    func testASoloEventWithAConferenceLinkIsStillAMeeting() {
        // A link is the strongest evidence something is a call, and a one-person Meet
        // link is a real thing - a client dialling in, or a recurring room.
        XCTAssertNil(
            UpcomingMeetingFilter().reasonToHide(meeting(attendees: [], link: meetLink), now: now))
    }

    func testASoloEventThatMentionsAVideoCallIsStillShown() {
        XCTAssertNil(
            UpcomingMeetingFilter().reasonToHide(
                meeting(attendees: [], looksLikeCallWithoutLink: true), now: now))
    }

    func testMultiDayEventsAreTreatedAsBlocksNotMeetings() {
        XCTAssertEqual(
            UpcomingMeetingFilter().reasonToHide(
                meeting(durationMinutes: 60 * 24 * 3), now: now),
            .tooLong)
    }

    func testExcludedCalendarsAreHidden() {
        var filter = UpcomingMeetingFilter()
        filter.excludedCalendarTitles = ["Personal"]
        XCTAssertEqual(
            filter.reasonToHide(meeting(calendar: "Personal"), now: now), .excludedCalendar)
        XCTAssertNil(filter.reasonToHide(meeting(calendar: "Work"), now: now))
    }

    func testMeetingsBeyondTheLookAheadWindowAreHidden() {
        let filter = UpcomingMeetingFilter(lookAheadSeconds: 3600)
        XCTAssertNil(filter.reasonToHide(meeting(startsIn: 30), now: now))
        XCTAssertEqual(filter.reasonToHide(meeting(startsIn: 120), now: now), .outsideWindow)
    }

    func testAMeetingJoinedLateStaysInTheListForAWhile() {
        // The user is most likely to reach for Meetingly just after a call started, so
        // dropping the row the moment it begins would be exactly wrong.
        let filter = UpcomingMeetingFilter(lookBehindSeconds: 15 * 60)
        let started = meeting(startsIn: -5, durationMinutes: 30)
        XCTAssertNil(filter.reasonToHide(started, now: now))
        XCTAssertTrue(started.isInProgress(at: now))
    }

    func testALongFinishedMeetingDropsOut() {
        let filter = UpcomingMeetingFilter(lookBehindSeconds: 15 * 60)
        XCTAssertEqual(
            filter.reasonToHide(meeting(startsIn: -180, durationMinutes: 30), now: now),
            .outsideWindow)
    }

    func testApplySortsByStartTime() {
        let later = meeting(title: "Later", startsIn: 60)
        let sooner = meeting(title: "Sooner", startsIn: 5)
        let hidden = meeting(title: "Declined", startsIn: 10, isDeclined: true)

        let shown = UpcomingMeetingFilter().apply(to: [later, hidden, sooner], now: now)
        XCTAssertEqual(shown.map(\.title), ["Sooner", "Later"])
    }

    func testEveryFilterReasonExplainsItself() {
        for reason in [
            MeetingFilterReason.allDay, .declined, .noAttendeesAndNoLink, .outsideWindow,
            .excludedCalendar, .tooLong,
        ] {
            XCTAssertFalse(reason.explanation.isEmpty, "\(reason) needs a user-facing explanation")
        }
    }
}

final class UpcomingMeetingTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_754_560_000)

    private func meeting(startsIn minutes: Double, durationMinutes: Double = 30) -> UpcomingMeeting {
        let start = now.addingTimeInterval(minutes * 60)
        return UpcomingMeeting(
            id: "x", title: "T", startsAt: start,
            endsAt: start.addingTimeInterval(durationMinutes * 60))
    }

    func testInProgressIsBoundedByStartAndEnd() {
        XCTAssertFalse(meeting(startsIn: 1).isInProgress(at: now))
        XCTAssertTrue(meeting(startsIn: -5).isInProgress(at: now))
        XCTAssertFalse(meeting(startsIn: -45).isInProgress(at: now))
    }

    func testImminenceSpansBothSidesOfTheStart() {
        // The prompt is useful just before a meeting and just after, and noise outside.
        XCTAssertTrue(meeting(startsIn: 3).isImminent(at: now))
        XCTAssertTrue(meeting(startsIn: -3).isImminent(at: now))
        XCTAssertFalse(meeting(startsIn: 30).isImminent(at: now))
        XCTAssertFalse(meeting(startsIn: -30).isImminent(at: now))
    }

    func testRelativeLabelsReadNaturally() {
        XCTAssertEqual(meeting(startsIn: 0.5).relativeLabel(at: now), "In under a minute")
        XCTAssertEqual(meeting(startsIn: 25).relativeLabel(at: now), "In 25 min")
        XCTAssertEqual(meeting(startsIn: 90).relativeLabel(at: now), "In 1h 30m")
        XCTAssertEqual(meeting(startsIn: -2).relativeLabel(at: now), "Started 2 min ago")
        XCTAssertEqual(meeting(startsIn: -0.5).relativeLabel(at: now), "Now")
        XCTAssertEqual(meeting(startsIn: -120, durationMinutes: 30).relativeLabel(at: now), "Ended")
    }

    func testDurationIsNeverNegative() {
        let inverted = UpcomingMeeting(
            id: "x", title: "T", startsAt: now, endsAt: now.addingTimeInterval(-600))
        XCTAssertEqual(inverted.durationMS, 0)
    }
}
