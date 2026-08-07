import Foundation

public enum SummarizationProgress: Sendable, Equatable {
    case preparing
    case mapping(completed: Int, total: Int)
    case reducing
    case done

    public var fractionComplete: Double {
        switch self {
        case .preparing: return 0.02
        case .mapping(let completed, let total):
            guard total > 0 else { return 0.5 }
            return 0.05 + 0.75 * (Double(completed) / Double(total))
        case .reducing: return 0.85
        case .done: return 1.0
        }
    }

    public var label: String {
        switch self {
        case .preparing: return "Preparing transcript…"
        case .mapping(let completed, let total): return "Summarizing part \(min(completed + 1, total)) of \(total)…"
        case .reducing: return "Assembling summary…"
        case .done: return "Done"
        }
    }
}

/// The map-reduce pipeline of PRD 10.4, used for every summary regardless of transcript
/// length or provider context size (FR-35). The pipeline never branches on provider capability.
public struct MapReduceSummarizer: Sendable {
    private let client: any ChatCompleting

    /// Tokens held back for the model's own reply.
    public var completionReserve: Int = 900
    public var windowMS: Int = TranscriptChunker.defaultWindowMS

    public init(client: any ChatCompleting) {
        self.client = client
    }

    public struct Result: Sendable, Equatable {
        public var payload: SummaryPayload
        public var windowCount: Int
        /// True when a window had to be shrunk to fit the configured context, which the
        /// UI surfaces rather than truncating silently (PRD 10.4).
        public var didShrinkWindows: Bool

        public init(payload: SummaryPayload, windowCount: Int, didShrinkWindows: Bool) {
            self.payload = payload
            self.windowCount = windowCount
            self.didShrinkWindows = didShrinkWindows
        }
    }

    public func summarize(
        segments: [Segment],
        context: SummarizationContext,
        profile: ProviderProfile,
        promptTemplate: String? = nil,
        progress: (@Sendable (SummarizationProgress) -> Void)? = nil
    ) async throws -> Result {
        progress?(.preparing)

        // Budget for one map call: context minus the system prompt minus the reply reserve.
        let mapBudget = max(
            256,
            TokenEstimator.availableForContent(
                contextTokens: profile.contextTokens,
                promptOverhead: PromptBuilder.mapOverheadTokens + 48,
                completionReserve: min(completionReserve, profile.contextTokens / 3)))

        var windows = TranscriptChunker.windows(from: segments, windowMS: windowMS)
        var didShrink = false
        if !windows.isEmpty {
            var expanded: [TranscriptWindow] = []
            for window in windows {
                let parts = TranscriptChunker.subdivide(window, maxTokens: mapBudget)
                if parts.count > 1 { didShrink = true }
                expanded.append(contentsOf: parts)
            }
            windows = expanded
        }

        // A meeting with no transcript still gets a summary from the user's notes alone -
        // notes are the spine, and a mic-permission-denied meeting must not dead-end.
        var windowSummaries: [String] = []
        if windows.isEmpty {
            progress?(.mapping(completed: 0, total: 0))
        } else {
            progress?(.mapping(completed: 0, total: windows.count))
            for (index, window) in windows.enumerated() {
                try Task.checkCancellation()
                let messages = [
                    ChatMessage(role: "system", content: PromptBuilder.mapSystemPrompt),
                    ChatMessage(
                        role: "user",
                        content: PromptBuilder.mapUserPrompt(window: window, meetingTitle: context.title)),
                ]
                let response = try await client.complete(
                    messages: messages, profile: profile, requestJSON: false)
                let cleaned = response.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty, cleaned.lowercased() != "(nothing)" {
                    windowSummaries.append("[\(window.timeRangeLabel)]\n\(cleaned)")
                }
                progress?(.mapping(completed: index + 1, total: windows.count))
            }
        }

        progress?(.reducing)
        let payload = try await reduce(
            context: context,
            windowSummaries: windowSummaries,
            profile: profile,
            promptTemplate: promptTemplate)
        progress?(.done)

        return Result(payload: payload, windowCount: windows.count, didShrinkWindows: didShrink)
    }

    /// The reduce pass. If the merged window summaries themselves exceed the context,
    /// they are folded pairwise until they fit rather than truncated (FR-35's stress case:
    /// a 3-hour meeting against a 4K-context model).
    private func reduce(
        context: SummarizationContext,
        windowSummaries: [String],
        profile: ProviderProfile,
        promptTemplate: String?
    ) async throws -> SummaryPayload {
        var summaries = windowSummaries
        let reduceBudget = max(
            256,
            TokenEstimator.availableForContent(
                contextTokens: profile.contextTokens,
                promptOverhead: TokenEstimator.estimate(
                    promptTemplate ?? PromptBuilder.defaultReduceSystemPrompt) + 256,
                completionReserve: min(completionReserve, profile.contextTokens / 3)))

        var foldPasses = 0
        while foldPasses < 6 {
            let messages = PromptBuilder.reduceMessages(
                context: context, windowSummaries: summaries, template: promptTemplate)
            if TokenEstimator.estimate(messages) <= profile.contextTokens - completionReserve / 2 {
                break
            }
            guard summaries.count > 1 else {
                // A single oversized block: shrink it to fit, which is visible to the
                // caller through didShrinkWindows.
                summaries = [TokenEstimator.truncate(summaries[0], toTokens: reduceBudget)]
                break
            }
            summaries = try await foldOnce(summaries, profile: profile)
            foldPasses += 1
        }

        let messages = PromptBuilder.reduceMessages(
            context: context, windowSummaries: summaries, template: promptTemplate)
        let estimated = TokenEstimator.estimate(messages)
        if estimated > profile.contextTokens {
            throw LLMError.contextTooSmall(needed: estimated, available: profile.contextTokens)
        }

        let raw = try await client.complete(messages: messages, profile: profile, requestJSON: true)
        if let payload = SummaryJSONParser.parse(raw) { return payload }

        // Parse-and-retry fallback for servers that ignore response_format (PRD 10.4).
        let repaired = try await client.complete(
            messages: PromptBuilder.jsonRepairMessages(previous: raw),
            profile: profile,
            requestJSON: true)
        if let payload = SummaryJSONParser.parse(repaired) { return payload }

        throw LLMError.decoding("the model did not return a JSON summary after a repair attempt")
    }

    /// Merges adjacent window summaries into denser ones so the reduce input shrinks
    /// geometrically instead of being clipped.
    private func foldOnce(_ summaries: [String], profile: ProviderProfile) async throws -> [String] {
        var folded: [String] = []
        var index = 0
        while index < summaries.count {
            try Task.checkCancellation()
            let pair = Array(summaries[index..<min(index + 2, summaries.count)])
            index += 2
            if pair.count == 1 {
                folded.append(pair[0])
                continue
            }
            let messages = [
                ChatMessage(
                    role: "system",
                    content: """
                        Merge these consecutive summaries of one meeting into a single, shorter summary.
                        Keep every decision, action item, owner, figure, and open question. Drop repetition
                        and filler. Same headings: POINTS:, DECISIONS:, ACTIONS:, QUESTIONS:
                        """),
                ChatMessage(role: "user", content: pair.joined(separator: "\n\n")),
            ]
            let merged = try await client.complete(messages: messages, profile: profile, requestJSON: false)
            folded.append(merged.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return folded
    }
}
