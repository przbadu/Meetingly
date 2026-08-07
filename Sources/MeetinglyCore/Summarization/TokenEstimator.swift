import Foundation

/// A deliberately conservative token estimator. PRD 10.4 requires checking every
/// request before it is sent; over-estimating costs a slightly smaller window,
/// under-estimating costs a silently truncated summary, so this rounds up.
public enum TokenEstimator {
    /// Empirically ~3.6 characters per token for English prose across common BPE
    /// tokenizers; 3.0 gives headroom for punctuation-heavy transcripts.
    public static let charactersPerToken = 3.0

    public static func estimate(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let characterEstimate = Int(ceil(Double(text.count) / charactersPerToken))
        // Whitespace-delimited words are a floor: no tokenizer emits fewer tokens than words.
        let wordEstimate = text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).count
        return max(characterEstimate, wordEstimate)
    }

    public static func estimate(_ messages: [ChatMessage]) -> Int {
        // ~4 tokens of per-message role/formatting overhead, as OpenAI documents.
        messages.reduce(0) { $0 + estimate($1.content) + 4 }
    }

    /// Tokens available for content once the prompt scaffolding and the reserved
    /// completion budget are subtracted.
    public static func availableForContent(
        contextTokens: Int,
        promptOverhead: Int,
        completionReserve: Int
    ) -> Int {
        contextTokens - promptOverhead - completionReserve
    }

    /// Splits text on sentence-ish boundaries so a shrunken window never cuts mid-word.
    public static func truncate(_ text: String, toTokens limit: Int) -> String {
        guard limit > 0 else { return "" }
        guard estimate(text) > limit else { return text }
        let characterLimit = Int(Double(limit) * charactersPerToken)
        guard characterLimit < text.count else { return text }
        let clipped = String(text.prefix(characterLimit))
        if let lastBreak = clipped.lastIndex(where: { $0 == "\n" || $0 == "." || $0 == " " }) {
            return String(clipped[..<lastBreak])
        }
        return clipped
    }
}
