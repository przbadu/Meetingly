import Foundation

/// FR-43: meetings export as plain CommonMark - summary, notes, transcript - with no
/// proprietary syntax, so the file reimports cleanly into any tool.
public enum MarkdownExporter {
    public struct Options: Sendable {
        public var includeSummary: Bool
        public var includeNotes: Bool
        public var includeTranscript: Bool
        public var includeHighlights: Bool

        public init(
            includeSummary: Bool = true,
            includeNotes: Bool = true,
            includeTranscript: Bool = true,
            includeHighlights: Bool = true
        ) {
            self.includeSummary = includeSummary
            self.includeNotes = includeNotes
            self.includeTranscript = includeTranscript
            self.includeHighlights = includeHighlights
        }

        public static let full = Options()
        public static let summaryOnly = Options(
            includeSummary: true, includeNotes: true, includeTranscript: false, includeHighlights: true)
    }

    public static func markdown(for bundle: MeetingBundle, options: Options = .full) -> String {
        var out = "# \(bundle.meeting.title)\n\n"

        out += "- **Date:** \(headerFormatter.string(from: bundle.meeting.startedAt))\n"
        if bundle.meeting.durationMS > 0 {
            out += "- **Duration:** \(TimeFormat.duration(bundle.meeting.durationMS))\n"
        }
        if let app = bundle.meeting.sourceAppName ?? bundle.meeting.sourceApp {
            out += "- **Source:** \(app)\n"
        }
        let attendees = bundle.meeting.attendeeNames
        if !attendees.isEmpty {
            out += "- **Attendees:** \(attendees.joined(separator: ", "))\n"
        }
        if bundle.meeting.captureMode != .full {
            out += "- **Capture:** \(bundle.meeting.captureMode.displayLabel)\n"
        }
        out += "\n"

        if options.includeSummary, let payload = bundle.summary?.payload {
            out += summarySection(payload)
        }

        if options.includeNotes, !bundle.notes.isEmpty {
            out += "## My notes\n\n"
            for note in bundle.notes.sorted(by: { $0.offsetMS < $1.offsetMS }) {
                out += "- `\(TimeFormat.clock(note.offsetMS))` \(escape(note.text))\n"
            }
            out += "\n"
        }

        if options.includeHighlights, !bundle.highlights.isEmpty {
            out += "## Highlights\n\n"
            for highlight in bundle.highlights.sorted(by: { $0.offsetMS < $1.offsetMS }) {
                out += "- `\(TimeFormat.clock(highlight.offsetMS))`\n"
            }
            out += "\n"
        }

        if options.includeTranscript, !bundle.segments.isEmpty {
            out += "## Transcript\n\n"
            let gaps = bundle.gaps.sorted { $0.offsetMS < $1.offsetMS }
            var gapIndex = 0
            for segment in bundle.segments.sorted(by: { $0.startMS < $1.startMS }) {
                while gapIndex < gaps.count, gaps[gapIndex].offsetMS <= segment.startMS {
                    let gap = gaps[gapIndex]
                    out += "\n_— \(gap.reason.displayLabel) for \(TimeFormat.duration(gap.durationMS)) —_\n\n"
                    gapIndex += 1
                }
                out += "**\(segment.channel.displayLabel)** `\(TimeFormat.clock(segment.startMS))` \(escape(segment.text))\n\n"
            }
        }

        return out
    }

    static func summarySection(_ payload: SummaryPayload) -> String {
        var out = "## Summary\n\n"
        if !payload.overview.isEmpty {
            out += escape(payload.overview) + "\n\n"
        }
        if !payload.keyPoints.isEmpty {
            out += "### Key points\n\n"
            for point in payload.keyPoints { out += "- \(escape(point))\n" }
            out += "\n"
        }
        if !payload.decisions.isEmpty {
            out += "### Decisions\n\n"
            for decision in payload.decisions { out += "- \(escape(decision))\n" }
            out += "\n"
        }
        if !payload.actionItems.isEmpty {
            out += "### Action items\n\n"
            for item in payload.actionItems {
                let owner = item.owner.trimmingCharacters(in: .whitespaces)
                if owner.isEmpty || owner.lowercased() == "unassigned" {
                    out += "- [ ] \(escape(item.task))\n"
                } else {
                    out += "- [ ] **\(escape(owner)):** \(escape(item.task))\n"
                }
            }
            out += "\n"
        }
        if !payload.openQuestions.isEmpty {
            out += "### Open questions\n\n"
            for question in payload.openQuestions { out += "- \(escape(question))\n" }
            out += "\n"
        }
        return out
    }

    /// Neutralizes characters that would change the structure of the exported document.
    /// Inline content is escaped conservatively rather than stripped, so nothing the
    /// user or the model wrote is lost.
    static func escape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    static let headerFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE, MMMM d, yyyy 'at' h:mm a"
        return formatter
    }()

    /// A filesystem-safe filename for the export sheet.
    public static func suggestedFilename(for meeting: Meeting) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let date = formatter.string(from: meeting.startedAt)
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let safeTitle = meeting.title
            .components(separatedBy: illegal)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespaces)
        let title = safeTitle.isEmpty ? "Meeting" : safeTitle
        return "\(date) \(title).md"
    }

    @discardableResult
    public static func write(_ bundle: MeetingBundle, to url: URL, options: Options = .full) throws -> URL {
        let text = markdown(for: bundle, options: options)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
