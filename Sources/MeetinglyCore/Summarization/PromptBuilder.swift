import Foundation

/// Notes-aware prompting (PRD 10.4): the user's typed notes and highlights are
/// injected as high-priority context so their emphasis shapes the output.
public struct SummarizationContext: Sendable, Equatable {
    public var title: String
    public var startedAt: Date
    public var durationMS: Int
    public var attendees: [String]
    public var notes: [Note]
    public var highlights: [Highlight]
    /// Transcript lines nearest each highlight, so a flagged moment carries its content.
    public var highlightExcerpts: [String]

    public init(
        title: String,
        startedAt: Date,
        durationMS: Int,
        attendees: [String] = [],
        notes: [Note] = [],
        highlights: [Highlight] = [],
        highlightExcerpts: [String] = []
    ) {
        self.title = title
        self.startedAt = startedAt
        self.durationMS = durationMS
        self.attendees = attendees
        self.notes = notes
        self.highlights = highlights
        self.highlightExcerpts = highlightExcerpts
    }

    public static func build(from bundle: MeetingBundle) -> SummarizationContext {
        let excerpts = bundle.highlights.map { highlight -> String in
            let nearby = bundle.segments
                .filter { $0.startMS >= highlight.offsetMS - 30_000 && $0.startMS <= highlight.offsetMS + 15_000 }
                .prefix(6)
            let text = nearby.map { "\($0.channel.displayLabel): \($0.text)" }.joined(separator: " ")
            return "[\(TimeFormat.clock(highlight.offsetMS))] \(text)"
        }
        return SummarizationContext(
            title: bundle.meeting.title,
            startedAt: bundle.meeting.startedAt,
            durationMS: bundle.meeting.durationMS,
            attendees: bundle.meeting.attendeeNames,
            notes: bundle.notes,
            highlights: bundle.highlights,
            highlightExcerpts: excerpts)
    }

    var notesBlock: String {
        guard !notes.isEmpty else { return "" }
        return notes
            .map { "[\(TimeFormat.clock($0.offsetMS))] \($0.text)" }
            .joined(separator: "\n")
    }

    var highlightsBlock: String {
        guard !highlightExcerpts.isEmpty else { return "" }
        return highlightExcerpts.joined(separator: "\n")
    }
}

public enum PromptBuilder {
    public static let jsonSchemaDescription = """
        {
          "overview": "string",
          "key_points": ["string"],
          "decisions": ["string"],
          "action_items": [{ "owner": "string", "task": "string" }],
          "open_questions": ["string"]
        }
        """

    public static let mapSystemPrompt = """
        You are a meeting note-taker. You are given one time window of a meeting transcript.
        Speakers are labelled "You" (the person whose Mac recorded the meeting) and "Others".
        Extract only what is actually present in this window. Never invent facts, names, or commitments.
        Be terse and concrete. Preserve exact figures, dates, product names, and owner names as spoken.
        Reply with plain text using these headings, omitting any heading with nothing to report:
        POINTS:, DECISIONS:, ACTIONS:, QUESTIONS:
        Use one "- " bullet per item. If the window contains nothing of substance, reply exactly: (nothing)
        """

    public static let defaultReduceSystemPrompt = """
        You are a meeting note-taker producing the final record of one meeting.
        You are given the user's own notes, the moments they flagged as important, and ordered
        summaries of each window of the transcript.

        The user's notes are the spine of the summary: whatever they wrote down is what mattered
        to them. Expand each note into a complete, accurate item using the transcript summaries as
        the source of substance. Every note and every flagged moment must be represented somewhere
        in the output.

        Rules:
        - Never invent facts, decisions, owners, or commitments that are not supported by the input.
        - Attribute action items to a named owner when the input names one; otherwise use "You" for
          things the user committed to and "Unassigned" when nobody is identified.
        - Write in plain prose. No preamble, no meta-commentary, no markdown headings inside values.
        - Reply with a single JSON object and nothing else, matching exactly this schema:
        \(jsonSchemaDescription)
        - Every field must be present. Use an empty array when a section has nothing.
        """

    public static func mapUserPrompt(window: TranscriptWindow, meetingTitle: String) -> String {
        """
        Meeting: \(meetingTitle)
        Window: \(window.timeRangeLabel)

        Transcript:
        \(window.text)
        """
    }

    /// The reduce call. `template` is the user-customizable system prompt (FR-37).
    public static func reduceMessages(
        context: SummarizationContext,
        windowSummaries: [String],
        template: String? = nil
    ) -> [ChatMessage] {
        var user = "Meeting: \(context.title)\n"
        user += "Date: \(Self.dateFormatter.string(from: context.startedAt))\n"
        user += "Duration: \(TimeFormat.duration(context.durationMS))\n"
        if !context.attendees.isEmpty {
            user += "Attendees: \(context.attendees.joined(separator: ", "))\n"
        }

        let notes = context.notesBlock
        if notes.isEmpty {
            user += "\nThe user typed no notes during this meeting. Summarize the meeting on its own terms.\n"
        } else {
            user += "\n=== THE USER'S OWN NOTES (highest priority - every one of these must be reflected) ===\n"
            user += notes + "\n"
        }

        let highlights = context.highlightsBlock
        if !highlights.isEmpty {
            user += "\n=== MOMENTS THE USER FLAGGED AS IMPORTANT ===\n"
            user += highlights + "\n"
        }

        user += "\n=== TRANSCRIPT SUMMARIES, IN ORDER ===\n"
        for (index, summary) in windowSummaries.enumerated() {
            user += "\n--- Part \(index + 1) of \(windowSummaries.count) ---\n\(summary)\n"
        }
        user += "\nProduce the JSON object now."

        return [
            ChatMessage(role: "system", content: template ?? defaultReduceSystemPrompt),
            ChatMessage(role: "user", content: user),
        ]
    }

    /// When a retry is needed because the model did not return parseable JSON,
    /// this nudges it harder without changing the content.
    public static func jsonRepairMessages(previous: String) -> [ChatMessage] {
        [
            ChatMessage(
                role: "system",
                content: """
                    You convert text into a strict JSON object. Reply with the JSON object only -
                    no explanation, no code fence, no trailing text. Schema:
                    \(jsonSchemaDescription)
                    """),
            ChatMessage(role: "user", content: previous),
        ]
    }

    static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE, MMM d, yyyy 'at' h:mm a"
        return formatter
    }()

    /// Estimated system-prompt overhead used when sizing map windows.
    public static var mapOverheadTokens: Int { TokenEstimator.estimate(mapSystemPrompt) + 64 }
}
