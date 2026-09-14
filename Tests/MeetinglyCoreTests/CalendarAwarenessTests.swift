import XCTest

@testable import MeetinglyCore

/// A calendar provider with no calendar, so the awareness rules can be tested without
/// a permission prompt or a real event store.
final class StubCalendarProvider: CalendarProvider, @unchecked Sendable {
    let id = "stub"
    let displayName = "Stub Calendar"

    private let lock = NSLock()
    private var _events: [UpcomingMeeting] = []
    private var _queries: [(Date, Date)] = []

    var authorized = true
    var error: Error?

    var isAuthorized: Bool { get async { authorized } }
    func requestAccess() async -> Bool { authorized }
    func calendarTitles() async -> [String] { ["Work", "Personal"] }

    var queries: [(Date, Date)] {
        lock.lock(); defer { lock.unlock() }
        return _queries
    }

    func setEvents(_ events: [UpcomingMeeting]) {
        lock.lock()
        _events = events
        lock.unlock()
    }

    func events(from: Date, to: Date) async throws -> [UpcomingMeeting] {
        lock.lock()
        _queries.append((from, to))
        let events = _events
        lock.unlock()
        if let error { throw error }
        return events
    }
}

final class ArmResolverTests: XCTestCase {

    private func process(_ bundleID: String, id: UInt32 = 7) -> AudioProcessInfo {
        AudioProcessInfo(
            id: id, bundleID: bundleID, pid: 42, isRunningInput: true, isRunningOutput: false)
    }

    func testArmingWhileAlreadyInTheCallStartsImmediately() {
        // The user clicks Join, the browser is already holding the microphone. Waiting
        // for the next detection tick would leave the meeting unrecorded meanwhile.
        let outcome = ArmResolver.resolve(
            inputUsers: [process("com.google.Chrome.helper")],
            policy: DetectionPolicy(),
            canRecord: true)

        XCTAssertEqual(outcome, .startNow(bundleID: "com.google.Chrome.helper", processObjectID: 7))
    }

    func testArmingBeforeTheCallWaitsForTheMicrophone() {
        let outcome = ArmResolver.resolve(
            inputUsers: [], policy: DetectionPolicy(), canRecord: true)
        XCTAssertEqual(outcome, .waitForMicrophone)
    }

    func testArmingIgnoresDenylistedMicrophoneHolders() {
        // Dictation holding the mic is not the meeting the user just armed.
        let outcome = ArmResolver.resolve(
            inputUsers: [process("com.apple.CoreSpeech")],
            policy: DetectionPolicy(),
            canRecord: true)
        XCTAssertEqual(outcome, .waitForMicrophone)
    }

    func testArmingWorksEvenWhenGlobalDetectionIsOff() {
        // Turning off prompts means "stop interrupting me", not "ignore me when I ask".
        let outcome = ArmResolver.resolve(
            inputUsers: [process("us.zoom.xos")],
            policy: DetectionPolicy(globallyEnabled: false),
            canRecord: true)
        XCTAssertEqual(outcome, .startNow(bundleID: "us.zoom.xos", processObjectID: 7))
    }

    func testArmingStillRespectsPerAppNeverAsk() {
        let outcome = ArmResolver.resolve(
            inputUsers: [process("us.zoom.xos")],
            policy: DetectionPolicy(neverAskApps: ["us.zoom.xos"]),
            canRecord: true)
        XCTAssertEqual(outcome, .waitForMicrophone)
    }

    func testArmingWithoutCapturePermissionSaysSo() {
        let outcome = ArmResolver.resolve(
            inputUsers: [process("us.zoom.xos")], policy: DetectionPolicy(), canRecord: false)
        XCTAssertEqual(outcome, .cannotRecord)
    }
}

final class MeetingArmTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_754_560_000)

    private func meeting(startsIn minutes: Double) -> UpcomingMeeting {
        let start = now.addingTimeInterval(minutes * 60)
        return UpcomingMeeting(
            id: "m", title: "Standup", startsAt: start,
            endsAt: start.addingTimeInterval(30 * 60))
    }

    func testTheArmExpiresRatherThanRunningForever() {
        // An arm left live all day would silently adopt an unrelated call hours later.
        let arm = MeetingArm.make(meeting: meeting(startsIn: 5), armedAt: now)
        XCTAssertTrue(arm.isLive(at: now))
        XCTAssertTrue(arm.isLive(at: now.addingTimeInterval(10 * 60)))
        XCTAssertFalse(arm.isLive(at: now.addingTimeInterval(60 * 60)))
    }

    func testArmingEarlyDoesNotOpenAnHourLongAdoptionWindow() {
        // The bug this guards against: arming an hour ahead used to make the arm live
        // immediately, so any unrelated call in the intervening hour was adopted
        // silently as if it were the meeting the user chose.
        let arm = MeetingArm.make(meeting: meeting(startsIn: 60), armedAt: now)

        XCTAssertFalse(arm.isLive(at: now), "an early arm must not listen yet")
        XCTAssertTrue(arm.isPending(at: now), "but it does stand as a stated intention")
        XCTAssertFalse(
            arm.isLive(at: now.addingTimeInterval(30 * 60)),
            "a call half an hour before the meeting is not the meeting")

        // It wakes shortly before the scheduled start and stays live across it.
        XCTAssertTrue(arm.isLive(at: now.addingTimeInterval(50 * 60)))
        XCTAssertTrue(arm.isLive(at: now.addingTimeInterval(60 * 60)))
        XCTAssertTrue(arm.isLive(at: now.addingTimeInterval(65 * 60)))
        XCTAssertFalse(arm.isLive(at: now.addingTimeInterval(90 * 60)))
    }

    func testArmingAtTheLastMinuteIsLiveImmediately() {
        // Someone who arms as the meeting starts must not wait.
        let arm = MeetingArm.make(meeting: meeting(startsIn: 1), armedAt: now)
        XCTAssertTrue(arm.isLive(at: now))
        XCTAssertFalse(arm.isPending(at: now))
    }

    func testArmingAfterTheMeetingStartedIsLiveImmediatelyAndStillExpires() {
        let arm = MeetingArm.make(meeting: meeting(startsIn: -5), armedAt: now)
        XCTAssertTrue(arm.isLive(at: now))
        XCTAssertFalse(arm.isLive(at: now.addingTimeInterval(30 * 60)))
    }

    func testAdoptionOnlyHappensWhileTheArmIsLive() {
        let arm = MeetingArm.make(meeting: meeting(startsIn: 2), armedAt: now)

        XCTAssertTrue(
            ArmResolver.shouldAdopt(
                arm: arm, bundleID: "us.zoom.xos", policy: DetectionPolicy(), now: now))
        XCTAssertFalse(
            ArmResolver.shouldAdopt(
                arm: arm, bundleID: "us.zoom.xos", policy: DetectionPolicy(),
                now: now.addingTimeInterval(3600)),
            "an expired arm must not silently adopt a later call")
    }

    func testAPendingArmDoesNotAdopt() {
        // Armed well ahead of time: the intention stands, but a call happening now is
        // not the meeting it was armed for.
        let arm = MeetingArm.make(meeting: meeting(startsIn: 120), armedAt: now)
        XCTAssertFalse(
            ArmResolver.shouldAdopt(
                arm: arm, bundleID: "us.zoom.xos", policy: DetectionPolicy(), now: now))
    }

    func testNoArmMeansNoAdoption() {
        XCTAssertFalse(
            ArmResolver.shouldAdopt(arm: nil, bundleID: "us.zoom.xos", policy: DetectionPolicy()))
    }

    func testADenylistedAppIsNeverAdopted() {
        let arm = MeetingArm.make(meeting: meeting(startsIn: 2), armedAt: now)
        XCTAssertFalse(
            ArmResolver.shouldAdopt(
                arm: arm, bundleID: "com.apple.VoiceMemos", policy: DetectionPolicy(), now: now))
    }
}

final class CalendarAwarenessServiceTests: XCTestCase {

    /// The error-path test logs, and Log writes to the real application-support
    /// directory unless told otherwise. A test suite must never write into the user's
    /// own data.
    override class func setUp() {
        Log.fileLoggingEnabled = false
    }

    private let now = Date(timeIntervalSince1970: 1_754_560_000)

    private func meeting(
        id: String = "a", title: String = "Standup", startsIn minutes: Double = 10,
        attendees: [String] = ["Dana"]
    ) -> UpcomingMeeting {
        let start = now.addingTimeInterval(minutes * 60)
        return UpcomingMeeting(
            id: id, title: title, startsAt: start, endsAt: start.addingTimeInterval(1800),
            attendeeNames: attendees, calendarTitle: "Work")
    }

    func testRefreshAppliesTheFilter() async {
        let provider = StubCalendarProvider()
        provider.setEvents([
            meeting(id: "shown", title: "Standup"),
            UpcomingMeeting(
                id: "allday", title: "Holiday", startsAt: now, endsAt: now.addingTimeInterval(86_400),
                isAllDay: true),
        ])
        let service = CalendarAwarenessService(provider: provider)

        let result = await service.refresh(now: now)
        XCTAssertEqual(result.map(\.id), ["shown"])
    }

    func testNoAuthorizationYieldsAnEmptyListRatherThanAnError() async {
        let provider = StubCalendarProvider()
        provider.authorized = false
        provider.setEvents([meeting()])
        let service = CalendarAwarenessService(provider: provider)

        let result = await service.refresh(now: now)
        XCTAssertTrue(result.isEmpty)
        XCTAssertTrue(provider.queries.isEmpty, "an unauthorized provider is never queried")
    }

    func testAProviderErrorKeepsTheLastGoodList() async {
        // A transient calendar failure must not blank the menu the user is looking at.
        let provider = StubCalendarProvider()
        provider.setEvents([meeting(id: "keep")])
        let service = CalendarAwarenessService(provider: provider)
        _ = await service.refresh(now: now)

        provider.error = NSError(domain: "test", code: 1)
        let after = await service.refresh(now: now)
        XCTAssertEqual(after.map(\.id), ["keep"])
    }

    func testStalenessIsReportedRatherThanHidden() async {
        let provider = StubCalendarProvider()
        provider.setEvents([meeting()])
        let service = CalendarAwarenessService(provider: provider)

        var stale = await service.isStale(at: now)
        XCTAssertTrue(stale, "never refreshed counts as stale")

        _ = await service.refresh(now: now)
        stale = await service.isStale(at: now)
        XCTAssertFalse(stale)

        stale = await service.isStale(at: now.addingTimeInterval(20 * 60))
        XCTAssertTrue(stale, "a list this old must be labelled rather than shown as current")
    }

    func testAnImminentMeetingIsAnnouncedExactlyOnce() async {
        let provider = StubCalendarProvider()
        provider.setEvents([meeting(id: "soon", startsIn: 2)])
        let service = CalendarAwarenessService(provider: provider)

        let box = AnnouncementBox()
        await service.setHandlers(onImminent: { box.append($0.id) })

        _ = await service.refresh(now: now)
        _ = await service.refresh(now: now.addingTimeInterval(30))
        _ = await service.refresh(now: now.addingTimeInterval(60))

        XCTAssertEqual(box.values, ["soon"], "a repeating refresh must not re-prompt")
    }

    func testAMeetingFarAheadIsNotAnnounced() async {
        let provider = StubCalendarProvider()
        provider.setEvents([meeting(id: "later", startsIn: 120)])
        let service = CalendarAwarenessService(provider: provider)

        let box = AnnouncementBox()
        await service.setHandlers(onImminent: { box.append($0.id) })
        _ = await service.refresh(now: now)

        XCTAssertTrue(box.values.isEmpty)
    }

    func testChangeHandlerFiresOnlyWhenTheListActuallyChanges() async {
        let provider = StubCalendarProvider()
        provider.setEvents([meeting(id: "a")])
        let service = CalendarAwarenessService(provider: provider)

        let box = AnnouncementBox()
        await service.setHandlers(onChange: { box.append("change:\($0.count)") })

        _ = await service.refresh(now: now)
        _ = await service.refresh(now: now)
        XCTAssertEqual(box.values.count, 1, "an unchanged list must not churn the menu")

        provider.setEvents([meeting(id: "a"), meeting(id: "b", startsIn: 20)])
        _ = await service.refresh(now: now)
        XCTAssertEqual(box.values.count, 2)
    }

    func testTheQueryWindowCoversBothDirections() async {
        // Meetings that already started must still be fetchable, or a call joined late
        // disappears from the list precisely when the user reaches for it.
        let provider = StubCalendarProvider()
        let service = CalendarAwarenessService(provider: provider)
        _ = await service.refresh(now: now)

        let (from, to) = provider.queries[0]
        XCTAssertLessThan(from, now)
        XCTAssertGreaterThan(to, now)
    }
}

final class AnnouncementBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ value: String) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }
    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
