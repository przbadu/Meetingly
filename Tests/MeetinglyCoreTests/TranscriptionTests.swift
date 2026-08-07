import XCTest

@testable import MeetinglyCore

final class TranscriptStabilizerTests: XCTestCase {

    private func words(_ text: String, startMS: Int = 0, stepMS: Int = 400) -> [TimedWord] {
        text.split(separator: " ").enumerated().map { index, word in
            TimedWord(
                text: String(word),
                startMS: startMS + index * stepMS,
                endMS: startMS + index * stepMS + stepMS - 50)
        }
    }

    func testNothingIsCommittedFromASinglePass() {
        // PRD 10.3: text is committed only once successive passes agree.
        let stabilizer = TranscriptStabilizer()
        let result = stabilizer.ingest(words("we should ship on friday"))

        XCTAssertTrue(result.newlyCommitted.isEmpty)
        XCTAssertEqual(result.provisional.map(\.text), ["we", "should", "ship", "on", "friday"])
    }

    func testAgreementBetweenTwoPassesCommitsThePrefix() {
        let stabilizer = TranscriptStabilizer()
        _ = stabilizer.ingest(words("we should ship on friday"))
        // The next pass sees the same opening and some new audio.
        let result = stabilizer.ingest(words("we should ship on tuesday instead"))

        XCTAssertEqual(result.newlyCommitted.map(\.text), ["we", "should", "ship", "on"])
        XCTAssertEqual(result.provisional.map(\.text), ["tuesday", "instead"])
        XCTAssertEqual(stabilizer.committed.map(\.text), ["we", "should", "ship", "on"])
    }

    func testCommittedTextIsNeverEmittedTwice() {
        let stabilizer = TranscriptStabilizer()
        _ = stabilizer.ingest(words("hello there friend"))
        _ = stabilizer.ingest(words("hello there friend how are you"))
        let third = stabilizer.ingest(words("hello there friend how are you doing"))

        XCTAssertFalse(third.newlyCommitted.contains { $0.text == "hello" })
        let allCommitted = stabilizer.committed.map(\.text)
        XCTAssertEqual(Set(allCommitted).count, allCommitted.count, "no duplicates in the transcript")
    }

    func testComparisonIgnoresCaseAndPunctuation() {
        // The decoder re-punctuates between passes; that must not break agreement.
        let stabilizer = TranscriptStabilizer()
        _ = stabilizer.ingest(words("check with legal"))
        let result = stabilizer.ingest(words("Check with legal, then ship"))

        XCTAssertEqual(result.newlyCommitted.count, 3)
    }

    func testFinalizeTailCommitsWhatIsStillProvisional() {
        // End of meeting: there is no further pass to agree with.
        let stabilizer = TranscriptStabilizer()
        _ = stabilizer.ingest(words("we agreed to"))
        _ = stabilizer.ingest(words("we agreed to postpone"))
        XCTAssertEqual(stabilizer.provisional.map(\.text), ["postpone"])

        let tail = stabilizer.finalizeTail()
        XCTAssertEqual(tail.map(\.text), ["postpone"])
        XCTAssertEqual(
            stabilizer.committed.map(\.text), ["we", "agreed", "to", "postpone"])
        XCTAssertTrue(stabilizer.provisional.isEmpty)
    }

    func testRealisticRollingSequenceProducesTheWholeUtterance() {
        // Simulates the rolling window: each pass sees a bit more of the same sentence.
        let stabilizer = TranscriptStabilizer()
        let sentence = "we need to check with legal on the pricing page before we launch"
        let allWords = sentence.split(separator: " ").map(String.init)

        for prefixLength in stride(from: 3, through: allWords.count, by: 2) {
            let text = allWords.prefix(prefixLength).joined(separator: " ")
            _ = stabilizer.ingest(words(text))
        }
        stabilizer.finalizeTail()

        XCTAssertEqual(stabilizer.committed.map(\.text).joined(separator: " "), sentence)
    }

    func testAWordThatChangesBetweenPassesIsNotCommittedEarly() {
        // The whole point of agreement: a misheard tail must be correctable.
        let stabilizer = TranscriptStabilizer()
        _ = stabilizer.ingest(words("send it to metingly"))
        let second = stabilizer.ingest(words("send it to Meetingly today"))

        XCTAssertEqual(second.newlyCommitted.map(\.text), ["send", "it", "to"])
        XCTAssertFalse(stabilizer.committed.contains { $0.text.lowercased() == "metingly" })
    }
}

final class SegmentBuilderTests: XCTestCase {

    func testSentenceEndClosesASegment() {
        let words = [
            TimedWord(text: "We", startMS: 0, endMS: 200),
            TimedWord(text: "shipped", startMS: 250, endMS: 600),
            TimedWord(text: "it.", startMS: 650, endMS: 900),
            TimedWord(text: "Next", startMS: 950, endMS: 1200),
        ]
        let (segments, remainder) = SegmentBuilder.build(words: words, channel: .me)

        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].text, "We shipped it.")
        XCTAssertEqual(segments[0].startMS, 0)
        XCTAssertEqual(segments[0].endMS, 900)
        XCTAssertEqual(segments[0].channel, .me)
        XCTAssertEqual(remainder.map(\.text), ["Next"])
    }

    func testALongPauseBreaksASegment() {
        let words = [
            TimedWord(text: "one", startMS: 0, endMS: 300),
            TimedWord(text: "two", startMS: 5_000, endMS: 5_300),
        ]
        let segments = SegmentBuilder.drain(words: words, channel: .them)
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments.map(\.channel), [.them, .them])
    }

    func testAMonologueIsBrokenIntoReadableLines() {
        let words = (0..<100).map {
            TimedWord(text: "word\($0)", startMS: $0 * 200, endMS: $0 * 200 + 150)
        }
        let segments = SegmentBuilder.drain(words: words, channel: .me)
        XCTAssertGreaterThan(segments.count, 1)
        for segment in segments {
            XCTAssertLessThanOrEqual(
                segment.text.split(separator: " ").count, SegmentBuilder.maxWordsPerSegment)
        }
    }

    func testDrainLosesNothing() {
        let words = (0..<17).map {
            TimedWord(text: "w\($0)", startMS: $0 * 100, endMS: $0 * 100 + 80)
        }
        let segments = SegmentBuilder.drain(words: words, channel: .me)
        let rejoined = segments.map(\.text).joined(separator: " ")
        XCTAssertEqual(rejoined.split(separator: " ").count, 17)
    }

    func testCarryOverIsPrepended() {
        let carry = [TimedWord(text: "unfinished", startMS: 0, endMS: 200)]
        let (segments, _) = SegmentBuilder.build(
            words: [TimedWord(text: "sentence.", startMS: 250, endMS: 500)],
            channel: .me,
            carryOver: carry)
        XCTAssertEqual(segments.first?.text, "unfinished sentence.")
    }
}

final class RollingTranscriberTests: XCTestCase {

    func testLiveTranscriptionCommitsSegmentsForBothChannels() async {
        // FR-28: the two channels are transcribed independently, so You/Others
        // attribution comes free from the capture topology.
        let engine = StubTranscriptionEngine()
        engine.textByChannel = [.me: "hello from me", .them: "hello from them"]
        let transcriber = RollingTranscriber(
            engine: engine, engineID: engine.id, activeChannels: [.me, .them],
            windowSeconds: 4, intervalSeconds: 60)

        let samples = TestFixtures.tone(seconds: 3)
        await transcriber.append(samples, channel: .me, atFrame: 0)
        await transcriber.append(samples, channel: .them, atFrame: 0)

        // Two passes so agreement can commit; the stub returns the same text each time.
        await transcriber.runPass()
        await transcriber.append(TestFixtures.tone(seconds: 1), channel: .me, atFrame: 48_000)
        await transcriber.append(TestFixtures.tone(seconds: 1), channel: .them, atFrame: 48_000)
        await transcriber.runPass()

        let final = await transcriber.finish()
        let allText = final.map(\.text).joined(separator: " ")

        XCTAssertTrue(final.contains { $0.channel == .me }, "the mic channel produced segments")
        XCTAssertTrue(final.contains { $0.channel == .them }, "the tap channel produced segments")
        XCTAssertTrue(allText.contains("me") || allText.contains("them"))
    }

    func testOnlyActiveChannelsAreTranscribed() async {
        // FR-10: with the microphone denied, only the tap channel is processed.
        let engine = StubTranscriptionEngine()
        let transcriber = RollingTranscriber(
            engine: engine, engineID: engine.id, activeChannels: [.them],
            windowSeconds: 4, intervalSeconds: 60)

        await transcriber.append(TestFixtures.tone(seconds: 3), channel: .me, atFrame: 0)
        await transcriber.append(TestFixtures.tone(seconds: 3), channel: .them, atFrame: 0)
        await transcriber.runPass()

        XCTAssertTrue(
            engine.receivedWindows.allSatisfy { $0.channel == .them },
            "the muted channel must never reach the engine")
    }

    func testTooLittleAudioDoesNotTriggerAPass() async {
        let engine = StubTranscriptionEngine()
        let transcriber = RollingTranscriber(
            engine: engine, engineID: engine.id, activeChannels: [.me],
            windowSeconds: 4, intervalSeconds: 60)

        await transcriber.append(TestFixtures.tone(seconds: 0.2), channel: .me, atFrame: 0)
        await transcriber.runPass()

        XCTAssertTrue(engine.receivedWindows.isEmpty, "sub-second windows are skipped")
    }

    func testWindowsAreBoundedSoMemoryStaysFlat() async {
        // NFR-14: a 4-hour meeting must not grow the rolling buffer without bound.
        let engine = StubTranscriptionEngine()
        let transcriber = RollingTranscriber(
            engine: engine, engineID: engine.id, activeChannels: [.me],
            windowSeconds: 5, intervalSeconds: 60)

        var frame = 0
        for _ in 0..<40 {
            await transcriber.append(TestFixtures.tone(seconds: 2), channel: .me, atFrame: frame)
            frame += 32_000
            await transcriber.runPass()
        }

        let longest = engine.receivedWindows.map(\.samples.count).max() ?? 0
        XCTAssertLessThanOrEqual(
            longest, Int(5 * 16_000) + 16_000,
            "the window never exceeds the configured length regardless of meeting duration")
    }

    func testWindowTimestampsTrackTheMeetingTimeline() async {
        let engine = StubTranscriptionEngine()
        let transcriber = RollingTranscriber(
            engine: engine, engineID: engine.id, activeChannels: [.me],
            windowSeconds: 30, intervalSeconds: 60)

        await transcriber.append(TestFixtures.tone(seconds: 2), channel: .me, atFrame: 160_000)
        await transcriber.runPass()

        let window = try! XCTUnwrap(engine.receivedWindows.first)
        XCTAssertEqual(window.startMS, 10_000, "16 kHz frame 160000 is ten seconds in")
    }
}
