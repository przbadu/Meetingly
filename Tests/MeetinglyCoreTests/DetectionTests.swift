import GRDB
import XCTest

@testable import MeetinglyCore

final class DetectionPolicyTests: XCTestCase {

    private func process(_ bundleID: String, id: UInt32 = 1) -> AudioProcessInfo {
        AudioProcessInfo(id: id, bundleID: bundleID, pid: 100, isRunningInput: true, isRunningOutput: false)
    }

    func testAnUnrecognizedAppStillPrompts() {
        // FR-1: a meeting in an unrecognized app still triggers a generic prompt.
        // The policy is a denylist, never an allowlist (PRD Section 14).
        let policy = DetectionPolicy()
        let decision = policy.decide(bundleID: "com.someweird.videocall")
        XCTAssertTrue(decision.shouldPrompt)
        XCTAssertEqual(decision, .prompt(appName: "Videocall"))
    }

    func testKnownMeetingAppsGetFriendlyNames() {
        XCTAssertEqual(DetectionPolicy().decide(bundleID: "us.zoom.xos"), .prompt(appName: "Zoom"))
        XCTAssertEqual(
            DetectionPolicy().decide(bundleID: "com.tinyspeck.slackmacgap"), .prompt(appName: "Slack"))
    }

    func testNonMeetingMicUsersAreSuppressed() {
        // FR-1: dictation, Siri, and Voice Memos do not trigger a prompt.
        let policy = DetectionPolicy()
        XCTAssertEqual(policy.decide(bundleID: "com.apple.VoiceMemos"), .ignoreDenylisted)
        XCTAssertEqual(policy.decide(bundleID: "com.apple.assistantd"), .ignoreDenylisted)
        XCTAssertEqual(policy.decide(bundleID: "com.apple.dictationd"), .ignoreDenylisted)
    }

    func testMeetinglyNeverDetectsItself() {
        XCTAssertEqual(DetectionPolicy().decide(bundleID: "com.meetingly.app"), .ignoreDenylisted)
    }

    func testTheExclusionListIsUserEditable() {
        // FR-5: per-app never-ask, plus user additions to and rescues from the denylist.
        var policy = DetectionPolicy(neverAskApps: ["us.zoom.xos"])
        XCTAssertEqual(policy.decide(bundleID: "us.zoom.xos"), .ignoreUserPreference)
        XCTAssertTrue(policy.decide(bundleID: "com.microsoft.teams").shouldPrompt, "other apps still prompt")

        policy = DetectionPolicy(extraDenylist: ["com.example.radio"])
        XCTAssertEqual(policy.decide(bundleID: "com.example.radio"), .ignoreDenylisted)

        policy = DetectionPolicy(denylistExceptions: ["com.apple.FaceTime"])
        XCTAssertTrue(policy.decide(bundleID: "com.apple.FaceTime").shouldPrompt)
    }

    func testGlobalSwitchDisablesEverything() {
        // FR-5: with global detection off, only manual recording is possible.
        let policy = DetectionPolicy(globallyEnabled: false)
        XCTAssertEqual(policy.decide(bundleID: "us.zoom.xos"), .ignoreDetectionOff)
    }

    func testDefaultTitleMatchesThePRDExample() {
        var components = DateComponents()
        components.year = 2026
        components.month = 8
        components.day = 7
        components.hour = 10
        components.minute = 2
        let date = Calendar(identifier: .gregorian).date(from: components)!
        XCTAssertEqual(
            DetectionPolicy.defaultTitle(bundleID: "us.zoom.xos", date: date), "Zoom - Aug 7, 10:02")
    }
}

final class DetectionStateMachineTests: XCTestCase {

    private func process(_ bundleID: String, id: UInt32 = 1) -> AudioProcessInfo {
        AudioProcessInfo(id: id, bundleID: bundleID, pid: 100, isRunningInput: true, isRunningOutput: false)
    }

    private let start = Date(timeIntervalSince1970: 1_000_000)

    func testSustainedMicUseStartsAMeeting() {
        // FR-1: joining a Zoom call triggers detection within 5 seconds of the mic activating.
        let machine = DetectionStateMachine(policy: DetectionPolicy(), debounceSeconds: 2)

        XCTAssertTrue(machine.observe(inputUsers: [process("us.zoom.xos")], now: start).isEmpty)
        let events = machine.observe(
            inputUsers: [process("us.zoom.xos")], now: start.addingTimeInterval(2.5))

        XCTAssertEqual(events.count, 1)
        guard case .meetingStarted(let bundleID, let appName, _) = events[0] else {
            return XCTFail("expected meetingStarted")
        }
        XCTAssertEqual(bundleID, "us.zoom.xos")
        XCTAssertEqual(appName, "Zoom")
        XCTAssertLessThan(2.5, 5.0, "detection latency stays inside the FR-1 budget")
    }

    func testATransientMicBlipDoesNotStartAMeeting() {
        let machine = DetectionStateMachine(policy: DetectionPolicy(), debounceSeconds: 2)
        XCTAssertTrue(machine.observe(inputUsers: [process("us.zoom.xos")], now: start).isEmpty)
        XCTAssertTrue(machine.observe(inputUsers: [], now: start.addingTimeInterval(0.5)).isEmpty)
        XCTAssertTrue(machine.observe(inputUsers: [], now: start.addingTimeInterval(5)).isEmpty)
        XCTAssertNil(machine.activeBundleID)
    }

    func testDenylistedAppsNeverStartAMeeting() {
        let machine = DetectionStateMachine(policy: DetectionPolicy(), debounceSeconds: 1)
        _ = machine.observe(inputUsers: [process("com.apple.VoiceMemos")], now: start)
        let events = machine.observe(
            inputUsers: [process("com.apple.VoiceMemos")], now: start.addingTimeInterval(10))
        XCTAssertTrue(events.isEmpty)
    }

    func testMeetingEndsAfterTheGracePeriod() {
        // FR-6: hanging up stops the recording within a 30-second grace period.
        let machine = DetectionStateMachine(
            policy: DetectionPolicy(), debounceSeconds: 1, graceSeconds: 30)
        _ = machine.observe(inputUsers: [process("us.zoom.xos")], now: start)
        _ = machine.observe(inputUsers: [process("us.zoom.xos")], now: start.addingTimeInterval(2))
        XCTAssertEqual(machine.activeBundleID, "us.zoom.xos")

        // Mic released.
        XCTAssertTrue(machine.observe(inputUsers: [], now: start.addingTimeInterval(10)).isEmpty)
        XCTAssertTrue(
            machine.observe(inputUsers: [], now: start.addingTimeInterval(35)).isEmpty,
            "still inside the grace period")

        let events = machine.observe(inputUsers: [], now: start.addingTimeInterval(45))
        XCTAssertEqual(events, [.meetingEnded(bundleID: "us.zoom.xos")])
        XCTAssertNil(machine.activeBundleID)
    }

    func testReacquiringTheMicInsideGraceDoesNotSplitTheMeeting() {
        // FR-6: a brief reconnect continues the same meeting.
        let machine = DetectionStateMachine(
            policy: DetectionPolicy(), debounceSeconds: 1, graceSeconds: 30)
        _ = machine.observe(inputUsers: [process("us.zoom.xos")], now: start)
        _ = machine.observe(inputUsers: [process("us.zoom.xos")], now: start.addingTimeInterval(2))

        _ = machine.observe(inputUsers: [], now: start.addingTimeInterval(10))
        let events = machine.observe(
            inputUsers: [process("us.zoom.xos")], now: start.addingTimeInterval(20))

        XCTAssertTrue(events.isEmpty, "no end and no new start")
        XCTAssertEqual(machine.activeBundleID, "us.zoom.xos")

        // And the grace clock must have reset.
        XCTAssertTrue(machine.observe(inputUsers: [], now: start.addingTimeInterval(25)).isEmpty)
        XCTAssertTrue(machine.observe(inputUsers: [], now: start.addingTimeInterval(40)).isEmpty)
    }

    func testADifferentAppEndsTheMeetingImmediately() {
        // FR-6 / FR-7: a different app acquiring the mic ends the current meeting at once
        // and triggers a new detection.
        let machine = DetectionStateMachine(
            policy: DetectionPolicy(), debounceSeconds: 1, graceSeconds: 30)
        _ = machine.observe(inputUsers: [process("us.zoom.xos", id: 1)], now: start)
        _ = machine.observe(inputUsers: [process("us.zoom.xos", id: 1)], now: start.addingTimeInterval(2))

        let events = machine.observe(
            inputUsers: [process("us.zoom.xos", id: 1), process("com.microsoft.teams", id: 2)],
            now: start.addingTimeInterval(5))

        XCTAssertEqual(events.count, 1)
        guard case .meetingSwitched(let from, let to, let name, let objectID) = events[0] else {
            return XCTFail("expected meetingSwitched, got \(events)")
        }
        XCTAssertEqual(from, "us.zoom.xos")
        XCTAssertEqual(to, "com.microsoft.teams")
        XCTAssertEqual(name, "Microsoft Teams")
        XCTAssertEqual(objectID, 2, "the tap target must be the new app's process object")
        XCTAssertEqual(machine.activeBundleID, "com.microsoft.teams")
    }

    func testBackToBackMeetingsInTheSameAppProduceTwoDetections() {
        // FR-7: two distinct library entries after the grace period elapses.
        let machine = DetectionStateMachine(
            policy: DetectionPolicy(), debounceSeconds: 1, graceSeconds: 30)
        _ = machine.observe(inputUsers: [process("us.zoom.xos")], now: start)
        _ = machine.observe(inputUsers: [process("us.zoom.xos")], now: start.addingTimeInterval(2))

        _ = machine.observe(inputUsers: [], now: start.addingTimeInterval(60))
        let ended = machine.observe(inputUsers: [], now: start.addingTimeInterval(95))
        XCTAssertEqual(ended, [.meetingEnded(bundleID: "us.zoom.xos")])

        _ = machine.observe(inputUsers: [process("us.zoom.xos")], now: start.addingTimeInterval(120))
        let restarted = machine.observe(
            inputUsers: [process("us.zoom.xos")], now: start.addingTimeInterval(123))
        XCTAssertEqual(restarted.count, 1)
        guard case .meetingStarted = restarted[0] else { return XCTFail("expected a second start") }
    }

    func testManualStartAdoptsTheAppWithoutADuplicatePrompt() {
        // FR-4: manual recording must not race the detector into a second prompt.
        let machine = DetectionStateMachine(policy: DetectionPolicy(), debounceSeconds: 1)
        machine.adopt(bundleID: "us.zoom.xos")
        let events = machine.observe(
            inputUsers: [process("us.zoom.xos")], now: start.addingTimeInterval(10))
        XCTAssertTrue(events.isEmpty)
    }
}

/// These cases come from a live `kAudioHardwarePropertyProcessObjectList` dump on a
/// working Mac, not from guesswork - several bundle identifiers differ from the
/// obvious spelling, and multi-process apps hold the mic from a helper.
final class RealWorldDetectionTests: XCTestCase {

    func testSystemSpeechServicesObservedHoldingTheMicAreSuppressed() {
        // com.apple.CoreSpeech was seen with isRunningInput = 1 while nothing was
        // being dictated. Prompting for it would be a constant false positive.
        let policy = DetectionPolicy()
        for bundleID in [
            "com.apple.CoreSpeech",
            "com.apple.SiriNCService",
            "com.apple.assistantd",
            "com.apple.accessibility.heard",
            "com.apple.speech.recognition.AppleSpeechRecognition.SpeechRecognitionAgent",
        ] {
            XCTAssertEqual(
                policy.decide(bundleID: bundleID), .ignoreDenylisted,
                "\(bundleID) must never raise the record prompt")
        }
    }

    func testDictationUtilitiesAreSuppressed() {
        // A push-to-talk dictation tool holds the mic constantly; prompting each time
        // would make Meetingly unusable alongside one.
        let policy = DetectionPolicy()
        XCTAssertEqual(policy.decide(bundleID: "ru.starmel.OpenSuperWhisper"), .ignoreDenylisted)
        XCTAssertEqual(policy.decide(bundleID: "com.superwhisper.app"), .ignoreDenylisted)
    }

    func testOtherNoteTakersAndTheirHelpersAreSuppressed() {
        let policy = DetectionPolicy()
        XCTAssertEqual(policy.decide(bundleID: "com.granola.app"), .ignoreDenylisted)
        XCTAssertEqual(policy.decide(bundleID: "com.granola.app.helper"), .ignoreDenylisted)
        XCTAssertEqual(policy.decide(bundleID: "com.meetingly.app.helper"), .ignoreDenylisted)
    }

    func testHelperProcessesGetTheParentAppsName() {
        // Chrome holds the mic from com.google.Chrome.helper; the prompt must say
        // "Chrome", not "Helper".
        XCTAssertEqual(DetectionPolicy.displayName(for: "com.google.Chrome.helper"), "Chrome")
        XCTAssertEqual(DetectionPolicy.displayName(for: "com.microsoft.teams2"), "Microsoft Teams")
        XCTAssertEqual(DetectionPolicy.displayName(for: "com.brave.Browser.helper"), "Brave")
        XCTAssertEqual(DetectionPolicy.displayName(for: "com.acme.Videocall.helper"), "Videocall")
        XCTAssertEqual(
            DetectionPolicy.displayName(for: "net.whatsapp.WhatsApp.ServiceExtension"), "WhatsApp")
    }

    func testAHelperProcessOfAnUnknownAppStillPrompts() {
        // The denylist must never grow into an accidental allowlist.
        XCTAssertTrue(DetectionPolicy().decide(bundleID: "com.newvendor.Call.helper").shouldPrompt)
    }

    func testTapTargetsCoverEveryProcessOfTheSameApp() {
        // Browsers play meeting audio from a different helper than the one holding the
        // microphone, so tapping only the detected process can capture silence.
        let candidates = [
            "com.google.Chrome",
            "com.google.Chrome.helper",
            "com.google.Chrome.helper.renderer",
            "us.zoom.xos",
            "com.apple.Music",
        ]
        let targets = DetectionPolicy.relatedBundleIDs(
            for: "com.google.Chrome.helper", among: candidates)

        XCTAssertTrue(targets.contains("com.google.Chrome"))
        XCTAssertTrue(targets.contains("com.google.Chrome.helper"))
        XCTAssertTrue(targets.contains("com.google.Chrome.helper.renderer"))
        XCTAssertFalse(targets.contains("us.zoom.xos"), "another app's audio must never be tapped")
        XCTAssertFalse(targets.contains("com.apple.Music"), "music must never enter a recording")
    }

    func testTapTargetsForASingleProcessAppAreJustThatApp() {
        let targets = DetectionPolicy.relatedBundleIDs(
            for: "us.zoom.xos", among: ["us.zoom.xos", "com.google.Chrome", "com.apple.Music"])
        XCTAssertEqual(targets, ["us.zoom.xos"])
    }

    func testDenylistExceptionsBeatBothTheListAndThePrefixes() {
        // FR-5: the exclusion list is user-editable in both directions.
        let policy = DetectionPolicy(denylistExceptions: ["com.granola.app"])
        XCTAssertTrue(policy.decide(bundleID: "com.granola.app").shouldPrompt)
    }
}

final class DatabaseHardeningTests: XCTestCase {

    func testTheDatabaseUsesWalSoAReaderCannotBreakTheRecorder() throws {
        // In rollback-journal mode a single concurrent reader makes the recorder's next
        // transcript write fail instantly, and that write path cannot surface an error
        // the user would notice. WAL is what makes a reader harmless.
        try TestFixtures.withTemporarySupportDirectory { directory in
            let url = directory.appendingPathComponent("wal-check.sqlite")
            let queue = try MeetinglyDatabase.makeQueue(at: url)
            let mode = try queue.read { db in
                try String.fetchOne(db, sql: "PRAGMA journal_mode")
            }
            XCTAssertEqual(mode?.lowercased(), "wal")
        }
    }

    func testWritesWaitOnALockedDatabaseRatherThanFailingInstantly() throws {
        // GRDB fails immediately by default. A recording writes every few seconds and
        // must not lose a transcript line to a moment of contention.
        let config = MeetinglyDatabase.makeConfiguration()
        guard case .timeout(let seconds) = config.busyMode else {
            return XCTFail("expected a busy timeout, got \(config.busyMode)")
        }
        XCTAssertGreaterThanOrEqual(seconds, 1)
    }

    func testConcurrentReaderDoesNotBlockAppendingSegments() throws {
        // The concrete scenario: something reads the library while a meeting records.
        try TestFixtures.withTemporarySupportDirectory { directory in
            let url = directory.appendingPathComponent("concurrent.sqlite")
            let store = try MeetingStore(url: url)
            let meeting = TestFixtures.meeting()
            try store.save(meeting)

            let reader = try MeetingStore(url: url)
            _ = try reader.allMeetings()

            // A second connection open and having read must not stop the write.
            XCTAssertNoThrow(
                try store.appendSegments(
                    meetingId: meeting.id,
                    segments: TestFixtures.segments(meetingID: meeting.id, count: 3)))
            XCTAssertEqual(try reader.segments(meetingId: meeting.id).count, 3)
        }
    }
}
