import Foundation

/// One map window of the transcript (PRD 10.4: 10-minute slices).
public struct TranscriptWindow: Sendable, Equatable {
    public var index: Int
    public var startMS: Int
    public var endMS: Int
    public var text: String

    public init(index: Int, startMS: Int, endMS: Int, text: String) {
        self.index = index
        self.startMS = startMS
        self.endMS = endMS
        self.text = text
    }

    public var timeRangeLabel: String {
        "\(TimeFormat.clock(startMS)) - \(TimeFormat.clock(endMS))"
    }
}

public enum TimeFormat {
    /// mm:ss, or h:mm:ss past an hour.
    public static func clock(_ milliseconds: Int) -> String {
        let totalSeconds = max(0, milliseconds) / 1000
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    public static func duration(_ milliseconds: Int) -> String {
        let totalSeconds = max(0, milliseconds) / 1000
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        if minutes > 0 { return "\(minutes)m" }
        return "\(totalSeconds)s"
    }
}

public enum TranscriptChunker {
    public static let defaultWindowMS = 10 * 60 * 1000

    /// Slices the transcript into fixed time windows. Segments are never split, so a
    /// long utterance stays whole in whichever window it starts in.
    public static func windows(
        from segments: [Segment],
        windowMS: Int = defaultWindowMS
    ) -> [TranscriptWindow] {
        guard !segments.isEmpty, windowMS > 0 else { return [] }
        let sorted = segments.sorted { ($0.startMS, $0.id ?? 0) < ($1.startMS, $1.id ?? 0) }

        var windows: [TranscriptWindow] = []
        var current: [Segment] = []
        var windowStart = (sorted[0].startMS / windowMS) * windowMS
        var index = 0

        func flush() {
            guard !current.isEmpty else { return }
            windows.append(
                TranscriptWindow(
                    index: index,
                    startMS: current.first!.startMS,
                    endMS: current.map(\.endMS).max() ?? current.last!.endMS,
                    text: render(current)))
            index += 1
            current = []
        }

        for segment in sorted {
            while segment.startMS >= windowStart + windowMS {
                if !current.isEmpty { flush() }
                windowStart += windowMS
            }
            current.append(segment)
        }
        flush()
        return windows
    }

    /// The transcript text handed to the model: speaker-labeled and timestamped so the
    /// summary can cite moments accurately.
    public static func render(_ segments: [Segment]) -> String {
        segments
            .map { "[\(TimeFormat.clock($0.startMS))] \($0.channel.displayLabel): \($0.text)" }
            .joined(separator: "\n")
    }

    /// Splits a single window further when its text alone exceeds the token budget,
    /// so a 4K-context model never receives an over-long map call (FR-35).
    public static func subdivide(_ window: TranscriptWindow, maxTokens: Int) -> [TranscriptWindow] {
        guard maxTokens > 0, TokenEstimator.estimate(window.text) > maxTokens else { return [window] }
        let lines = window.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count > 1 else {
            return [
                TranscriptWindow(
                    index: window.index,
                    startMS: window.startMS,
                    endMS: window.endMS,
                    text: TokenEstimator.truncate(window.text, toTokens: maxTokens))
            ]
        }

        var result: [TranscriptWindow] = []
        var buffer: [String] = []
        var bufferTokens = 0

        func flush() {
            guard !buffer.isEmpty else { return }
            result.append(
                TranscriptWindow(
                    index: window.index,
                    startMS: window.startMS,
                    endMS: window.endMS,
                    text: buffer.joined(separator: "\n")))
            buffer = []
            bufferTokens = 0
        }

        for line in lines {
            let lineTokens = TokenEstimator.estimate(line)
            if bufferTokens + lineTokens > maxTokens, !buffer.isEmpty { flush() }
            if lineTokens > maxTokens {
                flush()
                result.append(
                    TranscriptWindow(
                        index: window.index,
                        startMS: window.startMS,
                        endMS: window.endMS,
                        text: TokenEstimator.truncate(line, toTokens: maxTokens)))
                continue
            }
            buffer.append(line)
            bufferTokens += lineTokens
        }
        flush()
        return result
    }
}
