import XCTest

@testable import MeetinglyCore

final class StorageTests: XCTestCase {

    func testSaveAndFetchMeeting() throws {
        let store = try TestFixtures.makeStore()
        let meeting = TestFixtures.meeting(title: "Design Review")
        try store.save(meeting)

        let fetched = try XCTUnwrap(store.meeting(id: meeting.id))
        XCTAssertEqual(fetched.title, "Design Review")
        XCTAssertEqual(fetched.sourceApp, "us.zoom.xos")
    }

    func testMeetingsAreListedNewestFirst() throws {
        // FR-38: the library lists meetings newest first.
        let store = try TestFixtures.makeStore()
        let old = TestFixtures.meeting(title: "Old", startedAt: Date(timeIntervalSince1970: 1_000))
        let recent = TestFixtures.meeting(title: "Recent", startedAt: Date(timeIntervalSince1970: 9_000))
        try store.save(old)
        try store.save(recent)

        let listed = try store.allMeetings()
        XCTAssertEqual(listed.map(\.title), ["Recent", "Old"])
    }

    func testDeletingMeetingCascadesEverything() throws {
        // FR-44: deleting removes audio, transcript, notes, summary, and index entries.
        let store = try TestFixtures.makeStore()
        let meeting = TestFixtures.meeting()
        try store.save(meeting)
        try store.appendSegments(
            meetingId: meeting.id, segments: TestFixtures.segments(meetingID: meeting.id, count: 3))
        _ = try store.addNote(Note(meetingId: meeting.id, offsetMS: 1000, text: "a note"))
        _ = try store.addHighlight(Highlight(meetingId: meeting.id, offsetMS: 2000))
        try store.saveSummary(
            StoredSummary(meetingId: meeting.id, model: "m", json: TestFixtures.sampleSummaryJSON))

        var deletedID: String?
        store.onMeetingDeleted = { deletedID = $0 }
        try store.deleteMeeting(id: meeting.id)

        XCTAssertNil(try store.meeting(id: meeting.id))
        XCTAssertTrue(try store.segments(meetingId: meeting.id).isEmpty)
        XCTAssertTrue(try store.notes(meetingId: meeting.id).isEmpty)
        XCTAssertTrue(try store.highlights(meetingId: meeting.id).isEmpty)
        XCTAssertNil(try store.summary(meetingId: meeting.id))
        XCTAssertTrue(try store.search("transcript").isEmpty, "no search surface may return it")
        XCTAssertEqual(deletedID, meeting.id, "the Spotlight indexer must be told")
    }

    func testSearchFindsPhraseSpokenInAMeeting() throws {
        // FR-41: searching a phrase spoken in one meeting returns that meeting.
        let store = try TestFixtures.makeStore()
        let target = TestFixtures.meeting(title: "Pricing sync")
        let other = TestFixtures.meeting(title: "Standup")
        try store.save(target)
        try store.save(other)

        try store.appendSegments(
            meetingId: target.id,
            segments: [
                Segment(
                    meetingId: target.id, startMS: 0, endMS: 3000, channel: .them,
                    text: "We should postpone the pricing rollout until legal signs off.",
                    engine: "stub")
            ])
        try store.appendSegments(
            meetingId: other.id,
            segments: [
                Segment(
                    meetingId: other.id, startMS: 0, endMS: 3000, channel: .me,
                    text: "Nothing to report today.", engine: "stub")
            ])

        let results = try store.search("pricing rollout")
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].meeting.id, target.id)
        XCTAssertFalse(results[0].snippet.isEmpty, "a matching-context snippet is required")
    }

    func testSearchCoversTitlesNotesAndSummaries() throws {
        let store = try TestFixtures.makeStore()
        let meeting = TestFixtures.meeting(title: "Quarterly planning")
        try store.save(meeting)
        _ = try store.addNote(
            Note(meetingId: meeting.id, offsetMS: 0, text: "check with legal on the pricing page"))
        try store.saveSummary(
            StoredSummary(meetingId: meeting.id, model: "m", json: TestFixtures.sampleSummaryJSON))

        XCTAssertEqual(try store.search("quarterly").first?.meeting.id, meeting.id)
        XCTAssertEqual(try store.search("legal").first?.meeting.id, meeting.id)
        XCTAssertEqual(try store.search("migration banner").first?.meeting.id, meeting.id)
    }

    func testSearchFiltersByDateRangeAndApp() throws {
        let store = try TestFixtures.makeStore()
        let zoom = TestFixtures.meeting(
            title: "Zoom call", startedAt: Date(timeIntervalSince1970: 1_000), sourceApp: "us.zoom.xos")
        let teams = TestFixtures.meeting(
            title: "Teams call", startedAt: Date(timeIntervalSince1970: 90_000),
            sourceApp: "com.microsoft.teams")
        try store.save(zoom)
        try store.save(teams)

        let byApp = try store.search("call", filters: SearchFilters(sourceApp: "us.zoom.xos"))
        XCTAssertEqual(byApp.map(\.meeting.id), [zoom.id])

        let byDate = try store.search(
            "call", filters: SearchFilters(from: Date(timeIntervalSince1970: 50_000)))
        XCTAssertEqual(byDate.map(\.meeting.id), [teams.id])
    }

    func testEditedTranscriptIsReflectedInSearch() throws {
        // FR-27: corrections persist and are reflected in search after reindexing.
        let store = try TestFixtures.makeStore()
        let meeting = TestFixtures.meeting()
        try store.save(meeting)
        try store.appendSegments(
            meetingId: meeting.id,
            segments: [
                Segment(
                    meetingId: meeting.id, startMS: 0, endMS: 1000, channel: .me,
                    text: "we discussed metingly", engine: "stub")
            ])
        let segment = try XCTUnwrap(store.segments(meetingId: meeting.id).first)

        XCTAssertTrue(try store.search("Meetingly").isEmpty)
        try store.updateSegmentText(id: XCTUnwrap(segment.id), text: "we discussed Meetingly")
        XCTAssertEqual(try store.search("Meetingly").first?.meeting.id, meeting.id)
    }

    func testRetentionPruneKeepsTranscriptsAndPendingAudio() throws {
        // FR-46: "delete audio after 30 days" removes only audio, and never audio whose
        // transcription has not completed (FR-17, NFR-13).
        try TestFixtures.withTemporarySupportDirectory { directory in
            let store = try TestFixtures.makeStore()
            let audioDirectory = directory.appendingPathComponent("audio")
            try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)

            func makeAudio(_ name: String) throws -> String {
                let url = audioDirectory.appendingPathComponent(name)
                try Data("fake".utf8).write(to: url)
                return url.path
            }

            let now = Date()
            var oldDone = TestFixtures.meeting(
                title: "Old", startedAt: now.addingTimeInterval(-40 * 86_400))
            oldDone.audioPath = try makeAudio("old.caf")
            oldDone.transcriptionStatus = .complete

            var oldPending = TestFixtures.meeting(
                title: "Old pending", startedAt: now.addingTimeInterval(-40 * 86_400))
            oldPending.audioPath = try makeAudio("pending.caf")
            oldPending.transcriptionStatus = .pending

            var recent = TestFixtures.meeting(title: "Recent", startedAt: now)
            recent.audioPath = try makeAudio("recent.caf")
            recent.transcriptionStatus = .complete

            try store.save(oldDone)
            try store.save(oldPending)
            try store.save(recent)
            try store.appendSegments(
                meetingId: oldDone.id,
                segments: TestFixtures.segments(meetingID: oldDone.id, count: 2))

            let pruned = try store.pruneAudio(olderThan: 30 * 86_400, now: now)

            XCTAssertEqual(pruned, [oldDone.id])
            XCTAssertNil(try store.meeting(id: oldDone.id)?.audioPath)
            XCTAssertEqual(try store.segments(meetingId: oldDone.id).count, 2, "transcript survives")
            XCTAssertNotNil(
                try store.meeting(id: oldPending.id)?.audioPath,
                "audio pending transcription is never pruned")
            XCTAssertNotNil(try store.meeting(id: recent.id)?.audioPath)
        }
    }

    func testPendingQueues() throws {
        let store = try TestFixtures.makeStore()
        var pendingTranscript = TestFixtures.meeting(title: "Needs transcript")
        pendingTranscript.transcriptionStatus = .pending
        pendingTranscript.audioPath = "/tmp/does-not-matter.caf"

        var pendingSummary = TestFixtures.meeting(title: "Needs summary")
        pendingSummary.transcriptionStatus = .complete
        pendingSummary.summaryStatus = .pending

        try store.save(pendingTranscript)
        try store.save(pendingSummary)

        XCTAssertEqual(try store.meetingsPendingTranscription().map(\.id), [pendingTranscript.id])
        XCTAssertEqual(try store.meetingsPendingSummary().map(\.id), [pendingSummary.id])
    }

    func testUpsertNoteReusesTheSameRow() throws {
        // FR-19: the panel autosaves continuously without creating a row per keystroke.
        let store = try TestFixtures.makeStore()
        let meeting = TestFixtures.meeting()
        try store.save(meeting)

        let id = try store.upsertNote(id: nil, meetingId: meeting.id, offsetMS: 5_000, text: "che")
        let sameID = try store.upsertNote(
            id: id, meetingId: meeting.id, offsetMS: 5_000, text: "check with legal")

        XCTAssertEqual(id, sameID)
        let notes = try store.notes(meetingId: meeting.id)
        XCTAssertEqual(notes.count, 1)
        XCTAssertEqual(notes[0].text, "check with legal")
        XCTAssertEqual(notes[0].offsetMS, 5_000, "the note stays anchored where typing began")
    }

    func testAttendeeRoundTrip() throws {
        let store = try TestFixtures.makeStore()
        var meeting = TestFixtures.meeting()
        meeting.attendees = Meeting.encodedAttendees(["Maya Chen", "Daniel Ortiz"])
        try store.save(meeting)

        let fetched = try XCTUnwrap(store.meeting(id: meeting.id))
        XCTAssertEqual(fetched.attendeeNames, ["Maya Chen", "Daniel Ortiz"])
    }
}
