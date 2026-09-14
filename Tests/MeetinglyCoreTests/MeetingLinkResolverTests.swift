import XCTest

@testable import MeetinglyCore

/// The Join button rests entirely on this type, because EventKit has no conferencing
/// API and the link has to be recovered from human-facing fields. The fixtures below
/// are the shapes real invites actually take.
final class MeetingLinkResolverTests: XCTestCase {

    // MARK: - Platform classification

    func testRecognizesTheMajorPlatforms() {
        func platform(_ raw: String) -> ConferencePlatform? {
            MeetingLinkResolver.platform(for: URL(string: raw)!)
        }

        XCTAssertEqual(platform("https://meet.google.com/abc-defg-hij"), .googleMeet)
        XCTAssertEqual(platform("https://us02web.zoom.us/j/81234567890?pwd=abc"), .zoom)
        XCTAssertEqual(platform("https://zoom.us/j/81234567890"), .zoom)
        XCTAssertEqual(
            platform("https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc"), .microsoftTeams)
        XCTAssertEqual(platform("https://teams.live.com/meet/9312345"), .microsoftTeams)
        XCTAssertEqual(platform("https://acme.webex.com/acme/j.php?MTID=m123"), .webex)
        XCTAssertEqual(platform("https://whereby.com/meetingly"), .whereby)
    }

    func testNonMeetingPagesOnConferencingDomainsAreNotJoinLinks() {
        // Invite bodies routinely link to help pages and account settings. Treating
        // those as the join URL would open the wrong thing at the worst moment.
        func platform(_ raw: String) -> ConferencePlatform? {
            MeetingLinkResolver.platform(for: URL(string: raw)!)
        }

        XCTAssertNil(platform("https://zoom.us/download"))
        XCTAssertNil(platform("https://support.zoom.us/hc/en-us/articles/201362193"))
        XCTAssertNil(platform("https://teams.microsoft.com/downloads"))
        XCTAssertNil(platform("https://www.webex.com/pricing.html"))
        XCTAssertNil(platform("https://example.com/not-a-meeting"))
    }

    func testHostMatchingIsNotSubstringMatching() {
        // A lookalike domain must not be classified as the real service.
        XCTAssertNil(
            MeetingLinkResolver.platform(for: URL(string: "https://evil-zoom.us.attacker.com/j/1")!))
        XCTAssertNil(
            MeetingLinkResolver.platform(for: URL(string: "https://meet.google.com.evil.test/abc")!))
    }

    // MARK: - Field precedence

    func testUserSuppliedLinkBeatsEverythingInferred() {
        // A link the user pasted for a series must never be overridden by one guessed
        // out of an event body.
        let link = MeetingLinkResolver.resolve(
            url: URL(string: "https://meet.google.com/from-url-field"),
            location: "https://zoom.us/j/111",
            notes: "https://meet.google.com/from-notes",
            userSupplied: URL(string: "https://meet.google.com/pasted-by-user"))

        XCTAssertEqual(link?.source, .userSupplied)
        XCTAssertEqual(link?.url.absoluteString, "https://meet.google.com/pasted-by-user")
    }

    func testEventURLBeatsLocationAndNotes() {
        let link = MeetingLinkResolver.resolve(
            url: URL(string: "https://meet.google.com/from-url-field"),
            location: "https://zoom.us/j/111",
            notes: "https://meet.google.com/from-notes")

        XCTAssertEqual(link?.source, .eventURL)
        XCTAssertTrue(link!.source.isHighConfidence)
    }

    func testLocationBeatsNotes() {
        let link = MeetingLinkResolver.resolve(
            location: "https://zoom.us/j/999", notes: "https://meet.google.com/from-notes")
        XCTAssertEqual(link?.source, .location)
        XCTAssertEqual(link?.platform, .zoom)
        XCTAssertFalse(link!.source.isHighConfidence, "a scraped link is worth flagging as such")
    }

    func testNotesAreTheLastResort() {
        let link = MeetingLinkResolver.resolve(notes: "Dial in: https://meet.google.com/xyz-abcd-efg")
        XCTAssertEqual(link?.source, .notes)
        XCTAssertEqual(link?.platform, .googleMeet)
    }

    // MARK: - Real invite bodies

    func testExtractsMeetLinkFromAGoogleInviteBody() {
        // The shape Google Calendar writes into the description.
        let notes = """
            Hi team,

            Agenda attached.

            -::~:~::~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~::~:~::-
            Join with Google Meet: https://meet.google.com/qrs-tuvw-xyz
            Or dial: (US) +1 555-555-5555 PIN: 123456789#
            More phone numbers: https://tel.meet/qrs-tuvw-xyz?pin=1234567890
            -::~:~::~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~:~::~:~::-
            """
        let link = MeetingLinkResolver.resolve(notes: notes)
        XCTAssertEqual(link?.platform, .googleMeet)
        XCTAssertEqual(link?.url.absoluteString, "https://meet.google.com/qrs-tuvw-xyz")
    }

    func testExtractsZoomLinkFromAnInviteBodyWithSurroundingPunctuation() {
        let notes = """
            Alice is inviting you to a scheduled Zoom meeting.

            Join Zoom Meeting
            https://us06web.zoom.us/j/89012345678?pwd=Zm9vYmFy

            Meeting ID: 890 1234 5678
            Passcode: 123456
            """
        let link = MeetingLinkResolver.resolve(notes: notes)
        XCTAssertEqual(link?.platform, .zoom)
        XCTAssertTrue(link!.url.absoluteString.contains("89012345678"))
    }

    func testExtractsTeamsLinkFromLocationField() {
        let link = MeetingLinkResolver.resolve(
            location: "Microsoft Teams Meeting https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc%40thread.v2/0")
        XCTAssertEqual(link?.platform, .microsoftTeams)
        XCTAssertEqual(link?.source, .location)
    }

    func testSkipsTheHelpLinkAndFindsTheRealJoinLink() {
        // Zoom bodies carry a support link before the join link in some clients.
        let notes = """
            Need help? https://support.zoom.us/hc/en-us/articles/201362193
            Join Zoom Meeting https://us02web.zoom.us/j/71234567890
            """
        let link = MeetingLinkResolver.resolve(notes: notes)
        XCTAssertEqual(link?.platform, .zoom)
        XCTAssertTrue(link!.url.absoluteString.contains("/j/71234567890"))
    }

    // MARK: - Absence

    func testAnInPersonMeetingHasNoLink() {
        XCTAssertNil(
            MeetingLinkResolver.resolve(
                location: "Room 4B, second floor", notes: "Bring the printouts."))
    }

    func testEmptyInputYieldsNothing() {
        XCTAssertNil(MeetingLinkResolver.resolve())
        XCTAssertNil(MeetingLinkResolver.resolve(location: "", notes: ""))
    }

    func testDetectsAVideoCallWhoseLinkCouldNotBeExtracted() {
        // The case worth telling the user about: clearly a video call, but Meetingly
        // cannot open it, so the interface must offer Record only rather than Join.
        XCTAssertTrue(
            MeetingLinkResolver.mentionsConferencingWithoutLink(
                location: "Google Meet", notes: "Link to follow"))
        XCTAssertFalse(
            MeetingLinkResolver.mentionsConferencingWithoutLink(
                location: nil, notes: "https://meet.google.com/abc-defg-hij"),
            "a resolvable link is not a missing link")
        XCTAssertFalse(
            MeetingLinkResolver.mentionsConferencingWithoutLink(
                location: "Room 4B", notes: "Bring the printouts."))
    }

    func testPrecedenceRanksAreTotalAndOrdered() {
        // Guards against a future case being added without a rank, which would make
        // precedence silently arbitrary.
        let ranks = LinkSource.allCases.map(\.rank)
        XCTAssertEqual(Set(ranks).count, LinkSource.allCases.count, "ranks must be distinct")
        XCTAssertEqual(ranks.sorted(), ranks, "allCases must already be in precedence order")
    }
}
