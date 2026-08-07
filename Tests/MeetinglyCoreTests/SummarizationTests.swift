import XCTest

@testable import MeetinglyCore

final class TokenEstimatorTests: XCTestCase {

    func testEstimateNeverUndercountsWords() {
        // The estimator must round up: undercounting causes a silently truncated summary.
        let text = String(repeating: "a b c d e ", count: 200)
        let words = text.split(separator: " ").count
        XCTAssertGreaterThanOrEqual(TokenEstimator.estimate(text), words)
    }

    func testEmptyTextIsZeroTokens() {
        XCTAssertEqual(TokenEstimator.estimate(""), 0)
    }

    func testTruncateRespectsBudgetAndBreaksOnBoundary() {
        let text = "The quick brown fox jumps over the lazy dog. " + String(repeating: "word ", count: 500)
        let truncated = TokenEstimator.truncate(text, toTokens: 50)
        XCTAssertLessThanOrEqual(TokenEstimator.estimate(truncated), 55)
        XCTAssertFalse(truncated.hasSuffix("wor"), "must not cut mid-word")
    }

    func testTruncateIsANoOpWhenAlreadyInBudget() {
        let text = "short text"
        XCTAssertEqual(TokenEstimator.truncate(text, toTokens: 1000), text)
    }

    func testAvailableForContentSubtractsOverheadAndReserve() {
        XCTAssertEqual(
            TokenEstimator.availableForContent(
                contextTokens: 4096, promptOverhead: 300, completionReserve: 900),
            2896)
    }
}

final class TranscriptChunkerTests: XCTestCase {

    func testWindowsAreSlicedByTime() {
        // PRD 10.4: the transcript is sliced into 10-minute windows.
        let segments = (0..<60).map { index in
            Segment(
                meetingId: "m", startMS: index * 60_000, endMS: index * 60_000 + 30_000,
                channel: .me, text: "line \(index)", engine: "stub")
        }
        let windows = TranscriptChunker.windows(from: segments)
        XCTAssertEqual(windows.count, 6, "60 minutes at 10-minute windows")
        XCTAssertEqual(windows[0].index, 0)
        XCTAssertTrue(windows[0].text.contains("line 0"))
        XCTAssertTrue(windows[1].text.contains("line 10"))
        XCTAssertFalse(windows[0].text.contains("line 10"))
    }

    func testWindowsHandleSparseTranscripts() {
        let segments = [
            Segment(meetingId: "m", startMS: 0, endMS: 1000, channel: .me, text: "start", engine: "s"),
            Segment(
                meetingId: "m", startMS: 45 * 60_000, endMS: 45 * 60_000 + 1000, channel: .them,
                text: "much later", engine: "s"),
        ]
        let windows = TranscriptChunker.windows(from: segments)
        XCTAssertEqual(windows.count, 2, "empty windows are not emitted")
        XCTAssertTrue(windows[1].text.contains("much later"))
    }

    func testRenderLabelsSpeakersAndTimes() {
        // FR-28: transcript lines are attributed as You or Others.
        let text = TranscriptChunker.render([
            Segment(meetingId: "m", startMS: 65_000, endMS: 67_000, channel: .me, text: "hi", engine: "s"),
            Segment(meetingId: "m", startMS: 68_000, endMS: 70_000, channel: .them, text: "hello", engine: "s"),
        ])
        XCTAssertTrue(text.contains("[01:05] You: hi"))
        XCTAssertTrue(text.contains("Others: hello"))
    }

    func testSubdivideKeepsEveryWindowInsideTheBudget() {
        // FR-35: a 4K-context model must never receive an over-long map call.
        let longText = (0..<400).map { "[00:0\($0 % 10)] You: a fairly long spoken sentence number \($0)" }
            .joined(separator: "\n")
        let window = TranscriptWindow(index: 0, startMS: 0, endMS: 600_000, text: longText)

        let parts = TranscriptChunker.subdivide(window, maxTokens: 500)

        XCTAssertGreaterThan(parts.count, 1)
        for part in parts {
            XCTAssertLessThanOrEqual(TokenEstimator.estimate(part.text), 500)
        }
        // Nothing may be silently dropped.
        let rejoined = parts.map(\.text).joined(separator: "\n")
        XCTAssertEqual(rejoined.split(separator: "\n").count, longText.split(separator: "\n").count)
    }

    func testClockFormatting() {
        XCTAssertEqual(TimeFormat.clock(0), "00:00")
        XCTAssertEqual(TimeFormat.clock(65_000), "01:05")
        XCTAssertEqual(TimeFormat.clock(3_725_000), "1:02:05")
        XCTAssertEqual(TimeFormat.duration(2_820_000), "47m")
        XCTAssertEqual(TimeFormat.duration(5_400_000), "1h 30m")
    }
}

final class SummaryJSONParserTests: XCTestCase {

    func testParsesCleanJSON() {
        let payload = SummaryJSONParser.parse(TestFixtures.sampleSummaryJSON)
        XCTAssertEqual(payload?.decisions, ["Ship the pricing page on the 14th"])
        XCTAssertEqual(payload?.actionItems.count, 2)
        XCTAssertEqual(payload?.actionItems.first?.owner, "You")
    }

    func testParsesJSONWrappedInACodeFence() {
        // Local models routinely fence their output even when asked not to.
        let raw = "Sure! Here you go:\n```json\n\(TestFixtures.sampleSummaryJSON)\n```\nHope that helps."
        let payload = SummaryJSONParser.parse(raw)
        XCTAssertEqual(payload?.overview.isEmpty, false)
        XCTAssertEqual(payload?.keyPoints.count, 2)
    }

    func testParsesJSONSurroundedByProse() {
        let raw = "Here is the summary object \(TestFixtures.sampleSummaryJSON) — let me know if you need changes."
        XCTAssertNotNil(SummaryJSONParser.parse(raw))
    }

    func testToleratesLooseShapes() {
        // Alternate key spellings and action items as plain strings still parse.
        let raw = """
            {
              "summary": "We shipped it.",
              "keyPoints": "Only one point",
              "decisions": [],
              "actions": ["Email the customer"],
              "questions": ["When is the retro?"]
            }
            """
        let payload = try? XCTUnwrap(SummaryJSONParser.parse(raw))
        XCTAssertEqual(payload?.overview, "We shipped it.")
        XCTAssertEqual(payload?.keyPoints, ["Only one point"])
        XCTAssertEqual(payload?.actionItems.first?.task, "Email the customer")
        XCTAssertEqual(payload?.actionItems.first?.owner, "Unassigned")
    }

    func testReturnsNilForNonJSON() {
        XCTAssertNil(SummaryJSONParser.parse("I'm sorry, I can't help with that."))
        XCTAssertNil(SummaryJSONParser.parse(""))
    }

    func testHandlesBracesInsideStrings() {
        let raw = #"{"overview": "He said {this} out loud", "key_points": [], "decisions": [], "action_items": [], "open_questions": []}"#
        XCTAssertEqual(SummaryJSONParser.parse(raw)?.overview, "He said {this} out loud")
    }
}

final class MapReduceSummarizerTests: XCTestCase {

    private func profile(context: Int = 4096) -> ProviderProfile {
        ProviderProfile(baseURL: "http://localhost:11434/v1", model: "test", contextTokens: context)
    }

    private func context(notes: [String] = [], highlights: [Int] = []) -> SummarizationContext {
        SummarizationContext(
            title: "Pricing sync",
            startedAt: Date(timeIntervalSince1970: 1_754_560_000),
            durationMS: 47 * 60_000,
            notes: notes.enumerated().map {
                Note(meetingId: "m", offsetMS: $0.offset * 60_000, text: $0.element)
            },
            highlights: highlights.map { Highlight(meetingId: "m", offsetMS: $0) },
            highlightExcerpts: highlights.map { "[\(TimeFormat.clock($0))] Others: we decided to ship" })
    }

    func testProducesAllFiveSections() async throws {
        // FR-33: overview, key points, decisions, action items, and open questions.
        let client = StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON)
        let summarizer = MapReduceSummarizer(client: client)

        let result = try await summarizer.summarize(
            segments: TestFixtures.segments(meetingID: "m", count: 20),
            context: context(),
            profile: profile())

        XCTAssertFalse(result.payload.overview.isEmpty)
        XCTAssertFalse(result.payload.keyPoints.isEmpty)
        XCTAssertFalse(result.payload.decisions.isEmpty)
        XCTAssertFalse(result.payload.actionItems.isEmpty)
        XCTAssertFalse(result.payload.openQuestions.isEmpty)
    }

    func testMapReduceIsUsedRegardlessOfTranscriptLength() async throws {
        // FR-35: the pipeline never branches on provider capability or length.
        let client = StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON)
        let summarizer = MapReduceSummarizer(client: client)

        _ = try await summarizer.summarize(
            segments: TestFixtures.segments(meetingID: "m", count: 2),
            context: context(),
            profile: profile(context: 200_000))

        XCTAssertGreaterThanOrEqual(client.mapCallCount, 1, "even a tiny transcript is mapped")
        XCTAssertEqual(client.reduceCallCount, 1)
    }

    func testNotesAndHighlightsReachTheReducePrompt() async throws {
        // PRD 10.4 / FR-33: the user's notes and highlights shape the summary.
        let client = StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON)
        let summarizer = MapReduceSummarizer(client: client)

        _ = try await summarizer.summarize(
            segments: TestFixtures.segments(meetingID: "m", count: 4),
            context: context(notes: ["check with legal on the pricing page"], highlights: [120_000]),
            profile: profile())

        let reduceCall = try XCTUnwrap(client.calls.last)
        let userMessage = try XCTUnwrap(reduceCall.messages.last).content
        XCTAssertTrue(userMessage.contains("check with legal on the pricing page"))
        XCTAssertTrue(userMessage.contains("MOMENTS THE USER FLAGGED"))
        XCTAssertTrue(userMessage.contains("02:00"))
    }

    func testThreeHourMeetingAgainstFourKContextCompletesWithoutSilentTruncation() async throws {
        // FR-35 stress case, verbatim from the PRD.
        let segments = (0..<2160).map { index in
            Segment(
                meetingId: "m",
                startMS: index * 5_000,
                endMS: index * 5_000 + 4_500,
                channel: index % 2 == 0 ? .me : .them,
                text:
                    "This is a realistic length of spoken sentence for a meeting transcript, number \(index).",
                engine: "stub")
        }

        let client = StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON)
        let summarizer = MapReduceSummarizer(client: client)
        let smallContext = profile(context: 4096)

        let result = try await summarizer.summarize(
            segments: segments, context: context(), profile: smallContext)

        XCTAssertFalse(result.payload.overview.isEmpty)
        XCTAssertFalse(result.payload.keyPoints.isEmpty)
        XCTAssertFalse(result.payload.decisions.isEmpty)
        XCTAssertFalse(result.payload.actionItems.isEmpty)
        XCTAssertFalse(result.payload.openQuestions.isEmpty)
        XCTAssertGreaterThan(result.windowCount, 18, "3 hours must produce many windows")

        // Every call the summarizer made must have fit inside the 4K context.
        for call in client.calls {
            XCTAssertLessThanOrEqual(
                TokenEstimator.estimate(call.messages), 4096,
                "a request exceeded the configured context")
        }
    }

    func testWindowsAreSubdividedWhenAWindowExceedsContext() async throws {
        let dense = (0..<120).map { index in
            Segment(
                meetingId: "m", startMS: index * 4_000, endMS: index * 4_000 + 3_500,
                channel: .me,
                text: String(repeating: "long spoken sentence ", count: 12) + "\(index)",
                engine: "stub")
        }
        let client = StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON)
        let summarizer = MapReduceSummarizer(client: client)

        let result = try await summarizer.summarize(
            segments: dense, context: context(), profile: profile(context: 2048))

        XCTAssertTrue(result.didShrinkWindows, "the caller must be able to surface a visible notice")
    }

    func testRetriesWithARepairPromptWhenTheModelIgnoresJSONMode() async throws {
        // PRD 10.4: prompt-enforced with a parse-and-retry fallback.
        let json = TestFixtures.sampleSummaryJSON
        var sawRepair = false
        let client = StubChatClient { index, messages, requestJSON in
            guard requestJSON else { return "POINTS:\n- a point" }
            if index < 100, messages.first?.content.contains("You convert text into") == true {
                sawRepair = true
                return json
            }
            return "I'm afraid I can't produce JSON."
        }
        let summarizer = MapReduceSummarizer(client: client)

        let result = try await summarizer.summarize(
            segments: TestFixtures.segments(meetingID: "m", count: 3),
            context: context(),
            profile: profile())

        XCTAssertTrue(sawRepair)
        XCTAssertFalse(result.payload.overview.isEmpty)
    }

    func testThrowsWhenTheModelNeverReturnsJSON() async {
        let client = StubChatClient { _, _, requestJSON in
            requestJSON ? "still not JSON" : "POINTS:\n- a point"
        }
        let summarizer = MapReduceSummarizer(client: client)

        do {
            _ = try await summarizer.summarize(
                segments: TestFixtures.segments(meetingID: "m", count: 2),
                context: context(),
                profile: profile())
            XCTFail("expected a decoding error")
        } catch let error as LLMError {
            guard case .decoding = error else {
                return XCTFail("expected .decoding, got \(error)")
            }
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testNotesOnlyMeetingStillSummarizes() async throws {
        // A mic-denied or transcript-free meeting must not dead-end: notes are the spine.
        let client = StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON)
        let summarizer = MapReduceSummarizer(client: client)

        let result = try await summarizer.summarize(
            segments: [],
            context: context(notes: ["decided to postpone the launch"]),
            profile: profile())

        XCTAssertEqual(client.mapCallCount, 0)
        XCTAssertEqual(client.reduceCallCount, 1)
        XCTAssertFalse(result.payload.overview.isEmpty)
    }

    func testProgressReachesDone() async throws {
        let client = StubChatClient(reduceJSON: TestFixtures.sampleSummaryJSON)
        let summarizer = MapReduceSummarizer(client: client)
        let box = ProgressBox()

        _ = try await summarizer.summarize(
            segments: TestFixtures.segments(meetingID: "m", count: 30),
            context: context(),
            profile: profile(),
            progress: { box.append($0) })

        XCTAssertEqual(box.values.last, .done)
        XCTAssertTrue(box.values.contains { if case .mapping = $0 { return true } else { return false } })
        XCTAssertTrue(box.values.contains(.reducing))
    }
}

final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SummarizationProgress] = []
    func append(_ value: SummarizationProgress) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }
    var values: [SummarizationProgress] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

final class ProviderProfileTests: XCTestCase {

    func testLocalHostsNeedNoConsent() {
        // FR-32 applies only to non-localhost providers.
        XCTAssertTrue(ProviderProfile(baseURL: "http://localhost:11434/v1", model: "m").isLocal)
        XCTAssertTrue(ProviderProfile(baseURL: "http://127.0.0.1:1234/v1", model: "m").isLocal)
        XCTAssertFalse(ProviderProfile(baseURL: "https://api.openai.com/v1", model: "m").isLocal)
    }

    func testAddressesAreClassifiedByWhereTheyActuallyLive() {
        // A model server on the user's LAN is neither "this Mac" nor a cloud vendor,
        // and the consent copy has to be able to say which it is.
        func reach(_ url: String) -> ProviderProfile.Reachability {
            ProviderProfile(baseURL: url, model: "m").reachability
        }

        XCTAssertEqual(reach("http://localhost:11434/v1"), .loopback)
        XCTAssertEqual(reach("http://127.0.0.1:1234/v1"), .loopback)

        // RFC 1918 ranges - a second Mac or a home server running the model.
        XCTAssertEqual(reach("http://192.168.1.70:13305/v1"), .privateNetwork)
        XCTAssertEqual(reach("http://10.0.0.5:8080/v1"), .privateNetwork)
        XCTAssertEqual(reach("http://172.16.4.2:8080/v1"), .privateNetwork)
        XCTAssertEqual(reach("http://172.31.255.1:8080/v1"), .privateNetwork)
        XCTAssertEqual(reach("http://studio.local:1234/v1"), .privateNetwork)

        // Just outside the private ranges, so these are ordinary internet hosts.
        XCTAssertEqual(reach("http://172.15.0.1:8080/v1"), .internet)
        XCTAssertEqual(reach("http://172.32.0.1:8080/v1"), .internet)
        XCTAssertEqual(reach("http://11.0.0.1:8080/v1"), .internet)
        XCTAssertEqual(reach("https://api.openai.com/v1"), .internet)
    }

    func testEverythingThatIsNotThisMacRequiresConsent() {
        // FR-32: content genuinely leaves the machine for a LAN host too, so the gate
        // applies - but only loopback is exempt.
        XCTAssertFalse(ProviderProfile(baseURL: "http://localhost:11434/v1", model: "m").requiresConsent)
        XCTAssertTrue(ProviderProfile(baseURL: "http://192.168.1.70:13305/v1", model: "m").requiresConsent)
        XCTAssertTrue(ProviderProfile(baseURL: "https://api.openai.com/v1", model: "m").requiresConsent)
    }

    func testAnUnparseableEndpointIsTreatedAsRemote() {
        // Failing closed matters here: an unrecognized URL must not skip the gate.
        let profile = ProviderProfile(baseURL: "not a url", model: "m")
        XCTAssertEqual(profile.reachability, .internet)
        XCTAssertTrue(profile.requiresConsent)
    }

    func testTrailingSlashIsNormalized() {
        let profile = ProviderProfile(baseURL: "http://localhost:11434/v1/", model: "m")
        XCTAssertEqual(
            profile.endpoint("/chat/completions")?.absoluteString,
            "http://localhost:11434/v1/chat/completions")
    }

    func testPresetsCoverTheDocumentedProviders() {
        XCTAssertEqual(ProviderPreset.ollama.baseURL, "http://localhost:11434/v1")
        XCTAssertEqual(ProviderPreset.lmStudio.baseURL, "http://localhost:1234/v1")
        XCTAssertTrue(ProviderPreset.openAI.requiresAPIKey)
        XCTAssertFalse(ProviderPreset.ollama.requiresAPIKey)
    }

    func testErrorsAreActionable() {
        XCTAssertTrue(LLMError.http(404, "").errorDescription!.contains("/v1"))
        XCTAssertTrue(LLMError.http(401, "").errorDescription!.contains("API key"))
        XCTAssertTrue(LLMError.http(500, "").isRetryable)
        XCTAssertTrue(LLMError.http(429, "").isRetryable)
        XCTAssertFalse(LLMError.http(400, "").isRetryable)
        XCTAssertTrue(LLMError.transport("timeout").isRetryable)
    }

    func testExtractContentHandlesCommonResponseShapes() throws {
        let standard = Data(#"{"choices":[{"message":{"content":"hello"}}]}"#.utf8)
        XCTAssertEqual(try OpenAICompatibleClient.extractContent(from: standard), "hello")

        let parts = Data(#"{"choices":[{"message":{"content":[{"text":"a"},{"text":"b"}]}}]}"#.utf8)
        XCTAssertEqual(try OpenAICompatibleClient.extractContent(from: parts), "ab")

        let legacy = Data(#"{"choices":[{"text":"legacy"}]}"#.utf8)
        XCTAssertEqual(try OpenAICompatibleClient.extractContent(from: legacy), "legacy")

        let errorBody = Data(#"{"error":{"message":"model not found"}}"#.utf8)
        XCTAssertThrowsError(try OpenAICompatibleClient.extractContent(from: errorBody))
    }
}
