import AVFoundation
import XCTest

@testable import MeetinglyCore

/// End-to-end exercises of the pipeline the PRD describes: audio on disk, transcript,
/// notes, summary, export - with the model and the LLM stubbed but every stage of
/// Meetingly's own code running for real.
final class PipelineTests: XCTestCase {

    /// `simulateCrash` skips the final close, leaving the in-flight chunk unfinalized -
    /// exactly what a force-quit or power loss leaves behind.
    private func writeChunks(
        into directory: URL,
        seconds: Double,
        leftLoud: Bool = true,
        rightLoud: Bool = true,
        simulateCrash: Bool = false
    ) throws {
        let writer = try ChunkWriter(directory: directory, sampleRate: 48_000, chunkSeconds: 2)
        let left = leftLoud
            ? TestFixtures.tone(seconds: seconds, frequency: 220, sampleRate: 48_000)
            : [Float](repeating: 0, count: Int(seconds * 48_000))
        let right = rightLoud
            ? TestFixtures.tone(seconds: seconds, frequency: 440, sampleRate: 48_000)
            : [Float](repeating: 0, count: Int(seconds * 48_000))
        try writer.write(left: left, right: right)
        if !simulateCrash { writer.close() }
    }

    private func makeCoordinator(
        store: MeetingStore,
        preferences: Preferences,
        engine: StubTranscriptionEngine,
        client: StubChatClient
    ) -> RecordingCoordinator {
        RecordingCoordinator(
            store: store,
            preferences: preferences,
            secrets: InMemorySecretStore(),
            engineProvider: { engine },
            chatClient: client)
    }

    func testRecordedAudioBecomesTranscriptSummaryAndExport() async throws {
        try await TestFixtures.withTemporarySupportDirectoryAsync { directory in
            try AppPaths.createDirectories()

            let store = try MeetingStore.inMemory()
            let preferences = Preferences(store: InMemoryKeyValueStore())
            preferences.summarizationBaseURL = "http://localhost:11434/v1"
            preferences.summarizationModel = "llama3.1:8b"

            let engine = StubTranscriptionEngine()
            engine.textByChannel = [
                .me: "Let's talk about the pricing page.",
                .them: "Legal still has to sign off on it.",
            ]
            let client = StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON)
            let coordinator = makeCoordinator(
                store: store, preferences: preferences, engine: engine, client: client)

            // A meeting whose audio exists but which was never live-transcribed - the
            // FR-25 path (recorded before a model was available).
            let meeting = TestFixtures.meeting(title: "Pricing sync")
            var pending = meeting
            pending.transcriptionStatus = .pending
            pending.summaryStatus = .pending

            let chunkDirectory = AppPaths.meetingChunksDirectory(meeting.id)
            try writeChunks(into: chunkDirectory, seconds: 6)
            let audioURL = AppPaths.recordingsDirectory.appendingPathComponent("\(meeting.id).caf")
            let assembly = try ChunkAssembler.assemble(
                chunksDirectory: chunkDirectory, destination: audioURL)
            pending.audioPath = assembly.url.path
            pending.durationMS = assembly.durationMS
            try store.save(pending)

            // Run the deferred queues exactly as the app does on launch.
            await coordinator.transcriptionService.processQueue()
            await coordinator.summarizationService.processQueue()

            let bundle = try XCTUnwrap(store.bundle(meetingId: meeting.id))

            XCTAssertEqual(bundle.meeting.transcriptionStatus, .complete)
            XCTAssertEqual(bundle.meeting.summaryStatus, .complete)
            XCTAssertFalse(bundle.segments.isEmpty, "the transcript was produced")
            XCTAssertTrue(bundle.segments.contains { $0.channel == .me }, "You channel present")
            XCTAssertTrue(bundle.segments.contains { $0.channel == .them }, "Others channel present")

            let payload = try XCTUnwrap(bundle.summary?.payload)
            XCTAssertFalse(payload.overview.isEmpty)
            XCTAssertFalse(payload.actionItems.isEmpty)

            // FR-17: transcript-only by default, so the audio is gone once committed.
            XCTAssertNil(bundle.meeting.audioPath)
            XCTAssertFalse(FileManager.default.fileExists(atPath: assembly.url.path))

            // FR-41 / FR-42: the meeting is findable.
            XCTAssertEqual(try store.search("pricing").first?.meeting.id, meeting.id)

            // FR-43: and exports cleanly.
            let markdown = MarkdownExporter.markdown(for: bundle)
            XCTAssertTrue(markdown.contains("## Summary"))
            XCTAssertTrue(markdown.contains("## Transcript"))
        }
    }

    func testKeepRecordingsRetainsTheAudio() async throws {
        // FR-17: with Keep recordings enabled, audio is retained for playback and
        // re-transcription.
        try await TestFixtures.withTemporarySupportDirectoryAsync { _ in
            try AppPaths.createDirectories()
            let store = try MeetingStore.inMemory()
            let preferences = Preferences(store: InMemoryKeyValueStore())
            preferences.keepRecordings = true

            let engine = StubTranscriptionEngine()
            let coordinator = makeCoordinator(
                store: store, preferences: preferences, engine: engine,
                client: StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON))

            var meeting = TestFixtures.meeting()
            meeting.transcriptionStatus = .pending
            let chunkDirectory = AppPaths.meetingChunksDirectory(meeting.id)
            try writeChunks(into: chunkDirectory, seconds: 4)
            let audioURL = AppPaths.recordingsDirectory.appendingPathComponent("\(meeting.id).caf")
            let assembly = try ChunkAssembler.assemble(
                chunksDirectory: chunkDirectory, destination: audioURL)
            meeting.audioPath = assembly.url.path
            try store.save(meeting)

            await coordinator.transcriptionService.processQueue()

            XCTAssertNotNil(try store.meeting(id: meeting.id)?.audioPath)
            XCTAssertTrue(FileManager.default.fileExists(atPath: assembly.url.path))
        }
    }

    func testPerMeetingKeepOverrideBeatsTheGlobalSetting() async throws {
        try await TestFixtures.withTemporarySupportDirectoryAsync { _ in
            try AppPaths.createDirectories()
            let store = try MeetingStore.inMemory()
            let preferences = Preferences(store: InMemoryKeyValueStore())
            preferences.keepRecordings = false

            let coordinator = makeCoordinator(
                store: store, preferences: preferences, engine: StubTranscriptionEngine(),
                client: StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON))

            var meeting = TestFixtures.meeting()
            meeting.transcriptionStatus = .pending
            meeting.keepAudio = true
            let chunkDirectory = AppPaths.meetingChunksDirectory(meeting.id)
            try writeChunks(into: chunkDirectory, seconds: 4)
            let audioURL = AppPaths.recordingsDirectory.appendingPathComponent("\(meeting.id).caf")
            meeting.audioPath = try ChunkAssembler.assemble(
                chunksDirectory: chunkDirectory, destination: audioURL
            ).url.path
            try store.save(meeting)

            await coordinator.transcriptionService.processQueue()
            XCTAssertNotNil(try store.meeting(id: meeting.id)?.audioPath)
        }
    }

    func testATranscriptionFailureNeverLosesTheAudio() async throws {
        // NFR-13: pipeline isolation.
        try await TestFixtures.withTemporarySupportDirectoryAsync { _ in
            try AppPaths.createDirectories()
            let store = try MeetingStore.inMemory()
            let preferences = Preferences(store: InMemoryKeyValueStore())

            let engine = StubTranscriptionEngine()
            engine.prepareError = TranscriptionError.engineFailed("model corrupt")
            let coordinator = makeCoordinator(
                store: store, preferences: preferences, engine: engine,
                client: StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON))

            var meeting = TestFixtures.meeting()
            meeting.transcriptionStatus = .pending
            let chunkDirectory = AppPaths.meetingChunksDirectory(meeting.id)
            try writeChunks(into: chunkDirectory, seconds: 4)
            let audioURL = AppPaths.recordingsDirectory.appendingPathComponent("\(meeting.id).caf")
            meeting.audioPath = try ChunkAssembler.assemble(
                chunksDirectory: chunkDirectory, destination: audioURL
            ).url.path
            try store.save(meeting)

            await coordinator.transcriptionService.processQueue()

            let after = try XCTUnwrap(store.meeting(id: meeting.id))
            XCTAssertNotNil(after.audioPath, "audio must survive a failed transcription")
            XCTAssertTrue(FileManager.default.fileExists(atPath: after.audioPath!))
            XCTAssertNotEqual(after.transcriptionStatus, .complete)
        }
    }

    func testASummarizationFailureNeverLosesTheTranscript() async throws {
        // NFR-13 / FR-34: the meeting is fully preserved and parked for retry.
        let store = try MeetingStore.inMemory()
        let preferences = Preferences(store: InMemoryKeyValueStore())
        preferences.summarizationBaseURL = "http://localhost:11434/v1"
        preferences.summarizationModel = "llama3.1:8b"

        let client = StubChatClient { _, _, _ in throw LLMError.transport("connection refused") }
        let service = SummarizationService(
            store: store, preferences: preferences, secrets: InMemorySecretStore(), client: client)
        await service.setMaxAttempts(1)

        var meeting = TestFixtures.meeting()
        meeting.summaryStatus = .pending
        try store.save(meeting)
        try store.appendSegments(
            meetingId: meeting.id, segments: TestFixtures.segments(meetingID: meeting.id, count: 5))
        _ = try store.addNote(Note(meetingId: meeting.id, offsetMS: 0, text: "important note"))

        let succeeded = await service.summarize(meetingID: meeting.id)

        XCTAssertFalse(succeeded)
        let after = try XCTUnwrap(store.meeting(id: meeting.id))
        XCTAssertEqual(after.summaryStatus, .pending, "parked for a one-click retry")
        XCTAssertNotNil(after.summaryError)
        XCTAssertEqual(try store.segments(meetingId: meeting.id).count, 5, "transcript intact")
        XCTAssertEqual(try store.notes(meetingId: meeting.id).count, 1, "notes intact")

        // FR-34: the queued summary runs automatically once the provider is reachable.
        let workingClient = StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON)
        let recovered = SummarizationService(
            store: store, preferences: preferences, secrets: InMemorySecretStore(),
            client: workingClient)
        await recovered.processQueue()

        XCTAssertEqual(try store.meeting(id: meeting.id)?.summaryStatus, .complete)
        XCTAssertNotNil(try store.summary(meetingId: meeting.id))
    }

    func testRemoteProviderRequiresExplicitConsentBeforeAnythingIsSent() async throws {
        // FR-32: before the first send to a remote provider, consent is obtained.
        let store = try MeetingStore.inMemory()
        let preferences = Preferences(store: InMemoryKeyValueStore())
        preferences.summarizationBaseURL = "https://api.openai.com/v1"
        preferences.summarizationModel = "gpt-4o-mini"

        let client = StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON)
        let service = SummarizationService(
            store: store, preferences: preferences, secrets: InMemorySecretStore(), client: client)

        var meeting = TestFixtures.meeting()
        meeting.summaryStatus = .pending
        try store.save(meeting)
        try store.appendSegments(
            meetingId: meeting.id, segments: TestFixtures.segments(meetingID: meeting.id, count: 3))

        let firstAttempt = await service.summarize(meetingID: meeting.id)
        XCTAssertFalse(firstAttempt)
        XCTAssertEqual(client.calls.count, 0, "not one byte of meeting content may be sent")
        XCTAssertTrue(
            try XCTUnwrap(store.meeting(id: meeting.id)?.summaryError).contains("api.openai.com"))

        await service.grantConsent(host: "api.openai.com")
        let secondAttempt = await service.summarize(meetingID: meeting.id)

        XCTAssertTrue(secondAttempt)
        XCTAssertGreaterThan(client.calls.count, 0)
    }

    func testALanProviderIsGatedAndThenUnblockedByConsent() async throws {
        // The case that actually bit: a model server on the user's own network was
        // gated correctly but had no way to be approved.
        let store = try MeetingStore.inMemory()
        let preferences = Preferences(store: InMemoryKeyValueStore())
        preferences.summarizationBaseURL = "http://192.168.1.70:13305/v1"
        preferences.summarizationModel = "Qwen3.6-35B-A3B-GGUF"

        let client = StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON)
        let service = SummarizationService(
            store: store, preferences: preferences, secrets: InMemorySecretStore(), client: client)

        var meeting = TestFixtures.meeting()
        meeting.summaryStatus = .pending
        try store.save(meeting)
        try store.appendSegments(
            meetingId: meeting.id, segments: TestFixtures.segments(meetingID: meeting.id, count: 3))

        let blocked = await service.summarize(meetingID: meeting.id)
        XCTAssertFalse(blocked)
        XCTAssertEqual(client.calls.count, 0, "nothing may be sent before approval")

        await service.grantConsent(host: "192.168.1.70")
        let allowed = await service.summarize(meetingID: meeting.id)

        XCTAssertTrue(allowed)
        XCTAssertEqual(try store.meeting(id: meeting.id)?.summaryStatus, .complete)
        XCTAssertNil(try store.meeting(id: meeting.id)?.summaryError)
    }

    func testConsentCanBeRevoked() async throws {
        let store = try MeetingStore.inMemory()
        let preferences = Preferences(store: InMemoryKeyValueStore())
        preferences.summarizationBaseURL = "http://192.168.1.70:13305/v1"
        preferences.summarizationModel = "m"
        let service = SummarizationService(
            store: store, preferences: preferences, secrets: InMemorySecretStore(),
            client: StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON))

        let profile = ProviderProfile(baseURL: preferences.summarizationBaseURL, model: "m")
        await service.grantConsent(host: "192.168.1.70")
        var trusted = await service.isHostConsented(profile)
        XCTAssertTrue(trusted)

        await service.revokeConsent(host: "192.168.1.70")
        trusted = await service.isHostConsented(profile)
        XCTAssertFalse(trusted)
    }

    func testLocalProviderNeedsNoConsentStep() async throws {
        let store = try MeetingStore.inMemory()
        let preferences = Preferences(store: InMemoryKeyValueStore())
        preferences.summarizationBaseURL = "http://localhost:11434/v1"
        preferences.summarizationModel = "llama3.1:8b"

        let client = StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON)
        let service = SummarizationService(
            store: store, preferences: preferences, secrets: InMemorySecretStore(), client: client)

        var meeting = TestFixtures.meeting()
        meeting.summaryStatus = .pending
        try store.save(meeting)
        try store.appendSegments(
            meetingId: meeting.id, segments: TestFixtures.segments(meetingID: meeting.id, count: 3))

        let didSummarize = await service.summarize(meetingID: meeting.id)
        XCTAssertTrue(didSummarize)
    }

    func testWithNoProviderConfiguredNothingIsSentAnywhere() async throws {
        // FR-30: when no provider is configured the feature is disabled and no
        // summarization network traffic occurs.
        let store = try MeetingStore.inMemory()
        let preferences = Preferences(store: InMemoryKeyValueStore())
        let client = StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON)
        let service = SummarizationService(
            store: store, preferences: preferences, secrets: InMemorySecretStore(), client: client)

        var meeting = TestFixtures.meeting()
        meeting.summaryStatus = .pending
        try store.save(meeting)
        try store.appendSegments(
            meetingId: meeting.id, segments: TestFixtures.segments(meetingID: meeting.id, count: 3))

        await service.processQueue()
        _ = await service.summarize(meetingID: meeting.id)

        XCTAssertEqual(client.calls.count, 0)
        XCTAssertEqual(try store.meeting(id: meeting.id)?.summaryStatus, .notConfigured)
        XCTAssertNil(try store.summary(meetingId: meeting.id))
    }

    func testInterruptedRecordingIsRecoveredOnRelaunch() async throws {
        // NFR-12: after an unclean exit Meetingly reassembles all finalized chunks into
        // a valid meeting and queues transcription for the recovered audio.
        try await TestFixtures.withTemporarySupportDirectoryAsync { _ in
            try AppPaths.createDirectories()
            let store = try MeetingStore.inMemory()
            let preferences = Preferences(store: InMemoryKeyValueStore())
            preferences.keepRecordings = true

            let engine = StubTranscriptionEngine()
            let coordinator = makeCoordinator(
                store: store, preferences: preferences, engine: engine,
                client: StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON))

            // A crashed session: chunks on disk, no meeting row, nothing assembled.
            let meetingID = UUID().uuidString
            try writeChunks(
                into: AppPaths.meetingChunksDirectory(meetingID), seconds: 9, simulateCrash: true)

            let recovered = coordinator.recoverInterruptedRecordings()

            XCTAssertEqual(recovered.count, 1)
            XCTAssertEqual(recovered[0].meetingID, meetingID)
            XCTAssertEqual(recovered[0].chunkCount, 4, "8 of 9 seconds survived at a 2-second chunk size")
            XCTAssertEqual(
                Double(recovered[0].durationMS), 8_000, accuracy: 100,
                "NFR-11 bounds the loss to less than one chunk")

            let meeting = try XCTUnwrap(store.meeting(id: meetingID))
            XCTAssertEqual(meeting.transcriptionStatus, .pending)
            XCTAssertNotNil(meeting.audioPath)
            XCTAssertTrue(FileManager.default.fileExists(atPath: meeting.audioPath!))
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: AppPaths.meetingChunksDirectory(meetingID).path),
                "recovered chunks are cleaned up")

            await coordinator.transcriptionService.processQueue()
            XCTAssertEqual(try store.meeting(id: meetingID)?.transcriptionStatus, .complete)
            XCTAssertFalse(try store.segments(meetingId: meetingID).isEmpty)
        }
    }

    func testRecoveryOfAnEmptyChunkDirectoryIsCleanedUpQuietly() throws {
        try TestFixtures.withTemporarySupportDirectory { _ in
            try AppPaths.createDirectories()
            let store = try MeetingStore.inMemory()
            let coordinator = makeCoordinator(
                store: store, preferences: Preferences(store: InMemoryKeyValueStore()),
                engine: StubTranscriptionEngine(),
                client: StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON))

            let directory = AppPaths.meetingChunksDirectory("empty-session")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            XCTAssertTrue(coordinator.recoverInterruptedRecordings().isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        }
    }

    func testASilentChannelIsSkippedRatherThanTranscribed() async throws {
        // FR-11: a mic-only recording has nothing on the tap channel; the engine
        // must not be asked to transcribe silence.
        try await TestFixtures.withTemporarySupportDirectoryAsync { _ in
            try AppPaths.createDirectories()
            let store = try MeetingStore.inMemory()
            let engine = StubTranscriptionEngine()
            let coordinator = makeCoordinator(
                store: store, preferences: Preferences(store: InMemoryKeyValueStore()),
                engine: engine, client: StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON))

            var meeting = TestFixtures.meeting()
            meeting.transcriptionStatus = .pending
            meeting.captureMode = .micOnly
            let chunkDirectory = AppPaths.meetingChunksDirectory(meeting.id)
            try writeChunks(into: chunkDirectory, seconds: 4, leftLoud: true, rightLoud: false)
            meeting.audioPath = try ChunkAssembler.assemble(
                chunksDirectory: chunkDirectory,
                destination: AppPaths.recordingsDirectory.appendingPathComponent("\(meeting.id).caf")
            ).url.path
            try store.save(meeting)

            await coordinator.transcriptionService.processQueue()

            XCTAssertTrue(
                engine.receivedWindows.allSatisfy { $0.channel == .me },
                "the silent tap channel is skipped")
            XCTAssertTrue(try store.segments(meetingId: meeting.id).allSatisfy { $0.channel == .me })
        }
    }

    func testNotesAndHighlightsFlowIntoTheSummaryPrompt() async throws {
        // Journey B step 11: the user's "legal" note appears as an action item.
        let store = try MeetingStore.inMemory()
        let preferences = Preferences(store: InMemoryKeyValueStore())
        preferences.summarizationBaseURL = "http://localhost:11434/v1"
        preferences.summarizationModel = "llama3.1:8b"

        let client = StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON)
        let service = SummarizationService(
            store: store, preferences: preferences, secrets: InMemorySecretStore(), client: client)

        var meeting = TestFixtures.meeting()
        meeting.summaryStatus = .pending
        try store.save(meeting)
        try store.appendSegments(
            meetingId: meeting.id,
            segments: [
                Segment(
                    meetingId: meeting.id, startMS: 115_000, endMS: 122_000, channel: .them,
                    text: "So we are agreed, we ship on the fourteenth.", engine: "stub")
            ])
        _ = try store.addNote(
            Note(meetingId: meeting.id, offsetMS: 60_000, text: "check with legal on the pricing page"))
        _ = try store.addHighlight(Highlight(meetingId: meeting.id, offsetMS: 120_000))

        let didSummarize = await service.summarize(meetingID: meeting.id)
        XCTAssertTrue(didSummarize)

        let reduceMessage = try XCTUnwrap(client.calls.last?.messages.last?.content)
        XCTAssertTrue(reduceMessage.contains("check with legal on the pricing page"))
        XCTAssertTrue(
            reduceMessage.contains("we ship on the fourteenth"),
            "the highlighted moment carries its transcript excerpt")

        let payload = try XCTUnwrap(store.summary(meetingId: meeting.id)?.payload)
        XCTAssertTrue(payload.actionItems.contains { $0.task.lowercased().contains("legal") })
    }
}

extension SummarizationService {
    /// Test hook so retry behavior can be exercised without waiting out the backoff.
    func setMaxAttempts(_ value: Int) {
        maxAttempts = value
    }
}
