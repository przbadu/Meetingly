import Foundation

public struct TimedWord: Sendable, Equatable {
    public var text: String
    public var startMS: Int
    public var endMS: Int

    public init(text: String, startMS: Int, endMS: Int) {
        self.text = text
        self.startMS = startMS
        self.endMS = endMS
    }

    /// Comparison key for agreement between passes: case- and punctuation-insensitive,
    /// so "legal." and "Legal" count as the same word.
    public var normalized: String {
        text.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    }
}

/// Stabilizes overlapping rolling-window transcriptions by agreement between successive
/// passes (PRD 10.3): text that repeats across passes is committed as final and written
/// to storage, while the tail stays provisional and renders in a lighter style.
///
/// The stabilizer is pure state - no audio, no engine, no I/O - so its behavior is
/// exercised directly in tests.
public final class TranscriptStabilizer {
    /// Words committed so far, in timeline order.
    public private(set) var committed: [TimedWord] = []
    /// The current provisional tail, shown but not yet stored.
    public private(set) var provisional: [TimedWord] = []

    /// Words from the previous pass that were not committed, awaiting agreement.
    private var previousTail: [TimedWord] = []

    /// A word must be seen in this many consecutive passes before it is committed.
    /// Two is the minimum that means "agreement" and keeps latency inside NFR-6.
    public let agreementPasses: Int

    public init(agreementPasses: Int = 2) {
        self.agreementPasses = max(2, agreementPasses)
    }

    public var committedEndMS: Int { committed.last?.endMS ?? 0 }

    public struct Ingestion: Sendable, Equatable {
        /// Words newly promoted to final by this pass.
        public var newlyCommitted: [TimedWord]
        /// The full provisional tail after this pass.
        public var provisional: [TimedWord]
    }

    /// Feeds one pass of the rolling window. `words` must carry absolute meeting-timeline
    /// timestamps and cover a window that overlaps the previous pass.
    @discardableResult
    public func ingest(_ words: [TimedWord]) -> Ingestion {
        // Anything ending at or before the committed frontier is already final.
        let frontier = committedEndMS
        let fresh = words.filter { $0.endMS > frontier && !$0.normalized.isEmpty }

        let agreedCount = longestCommonPrefix(previousTail, fresh)
        let newlyCommitted = Array(fresh.prefix(agreedCount))

        if !newlyCommitted.isEmpty {
            committed.append(contentsOf: newlyCommitted)
        }
        previousTail = Array(fresh.dropFirst(agreedCount))
        provisional = previousTail

        return Ingestion(newlyCommitted: newlyCommitted, provisional: provisional)
    }

    /// End of meeting: whatever remains provisional is committed as-is, since there
    /// will be no further pass to agree with.
    @discardableResult
    public func finalizeTail() -> [TimedWord] {
        let tail = previousTail
        committed.append(contentsOf: tail)
        previousTail = []
        provisional = []
        return tail
    }

    public func reset() {
        committed = []
        provisional = []
        previousTail = []
    }

    private func longestCommonPrefix(_ lhs: [TimedWord], _ rhs: [TimedWord]) -> Int {
        var count = 0
        while count < lhs.count && count < rhs.count {
            guard lhs[count].normalized == rhs[count].normalized else { break }
            count += 1
        }
        return count
    }
}

/// Groups committed words into storable segments at natural boundaries, so the
/// transcript reads as utterances rather than a word stream.
public enum SegmentBuilder {
    /// A pause longer than this ends a segment.
    public static let pauseBreakMS = 800
    /// Hard cap so a monologue still breaks into readable lines.
    public static let maxWordsPerSegment = 40

    public static func build(
        words: [TimedWord],
        channel: Channel,
        carryOver: [TimedWord] = []
    ) -> (segments: [TranscriptSegment], remainder: [TimedWord]) {
        var all = carryOver + words
        guard !all.isEmpty else { return ([], []) }

        var segments: [TranscriptSegment] = []
        var current: [TimedWord] = []

        func flush() {
            guard !current.isEmpty else { return }
            segments.append(
                TranscriptSegment(
                    startMS: current.first!.startMS,
                    endMS: current.last!.endMS,
                    channel: channel,
                    text: current.map(\.text).joined(separator: " "),
                    isFinal: true))
            current = []
        }

        for word in all {
            if let last = current.last, word.startMS - last.endMS >= pauseBreakMS {
                flush()
            }
            current.append(word)
            let endsSentence = word.text.hasSuffix(".") || word.text.hasSuffix("?") || word.text.hasSuffix("!")
            if endsSentence || current.count >= maxWordsPerSegment {
                flush()
            }
        }

        // Words that did not reach a boundary are carried to the next call, unless the
        // caller drains them at end of meeting.
        let remainder = current
        all = []
        return (segments, remainder)
    }

    /// End-of-meeting drain: everything becomes a segment.
    public static func drain(words: [TimedWord], channel: Channel) -> [TranscriptSegment] {
        guard !words.isEmpty else { return [] }
        var (segments, remainder) = build(words: words, channel: channel)
        if !remainder.isEmpty {
            segments.append(
                TranscriptSegment(
                    startMS: remainder.first!.startMS,
                    endMS: remainder.last!.endMS,
                    channel: channel,
                    text: remainder.map(\.text).joined(separator: " "),
                    isFinal: true))
        }
        return segments
    }
}
