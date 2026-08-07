import Foundation

/// Local models routinely wrap JSON in prose or a code fence even when asked not to.
/// This recovers the payload before giving up and paying for a repair round-trip.
public enum SummaryJSONParser {
    public static func parse(_ raw: String) -> SummaryPayload? {
        for candidate in candidates(in: raw) {
            if let payload = decode(candidate) { return payload }
        }
        return nil
    }

    static func candidates(in raw: String) -> [String] {
        var results: [String] = []
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { results.append(trimmed) }

        // ```json ... ``` fences
        if let fenced = extractFenced(trimmed) { results.append(fenced) }

        // The outermost balanced {...} span
        if let balanced = extractBalancedObject(trimmed) { results.append(balanced) }

        return results
    }

    static func extractFenced(_ text: String) -> String? {
        guard let start = text.range(of: "```") else { return nil }
        let afterOpen = text[start.upperBound...]
        // Skip an optional language tag on the fence line.
        let bodyStart: String.Index
        if let newline = afterOpen.firstIndex(of: "\n") {
            bodyStart = afterOpen.index(after: newline)
        } else {
            bodyStart = afterOpen.startIndex
        }
        let body = text[bodyStart...]
        guard let close = body.range(of: "```") else { return String(body) }
        return String(body[..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func extractBalancedObject(_ text: String) -> String? {
        guard let start = text.firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var index = start
        while index < text.endIndex {
            let character = text[index]
            if escaped {
                escaped = false
            } else if character == "\\" && inString {
                escaped = true
            } else if character == "\"" {
                inString.toggle()
            } else if !inString {
                if character == "{" { depth += 1 }
                if character == "}" {
                    depth -= 1
                    if depth == 0 {
                        return String(text[start...index])
                    }
                }
            }
            index = text.index(after: index)
        }
        return nil
    }

    static func decode(_ candidate: String) -> SummaryPayload? {
        guard let data = candidate.data(using: .utf8) else { return nil }
        if let payload = try? JSONDecoder().decode(SummaryPayload.self, from: data), !payload.isEmpty {
            return payload
        }
        // Tolerate loose shapes: strings where arrays are expected, action items as
        // plain strings, alternate key spellings.
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return lenientPayload(from: root)
    }

    static func lenientPayload(from root: [String: Any]) -> SummaryPayload? {
        func stringArray(_ keys: [String]) -> [String] {
            for key in keys {
                if let array = root[key] as? [String] { return array.filter { !$0.isEmpty } }
                if let array = root[key] as? [Any] {
                    let mapped = array.compactMap { element -> String? in
                        if let string = element as? String { return string }
                        if let dict = element as? [String: Any] {
                            return dict["text"] as? String ?? dict["item"] as? String
                        }
                        return nil
                    }
                    if !mapped.isEmpty { return mapped }
                }
                if let single = root[key] as? String, !single.isEmpty { return [single] }
            }
            return []
        }

        let overview = (root["overview"] as? String) ?? (root["summary"] as? String) ?? ""
        var actionItems: [SummaryPayload.ActionItem] = []
        for key in ["action_items", "actionItems", "actions"] {
            guard let raw = root[key] else { continue }
            if let dicts = raw as? [[String: Any]] {
                actionItems = dicts.compactMap { dict in
                    guard let task = dict["task"] as? String ?? dict["item"] as? String
                            ?? dict["description"] as? String
                    else { return nil }
                    let owner = dict["owner"] as? String ?? dict["assignee"] as? String ?? "Unassigned"
                    return SummaryPayload.ActionItem(owner: owner, task: task)
                }
            } else if let strings = raw as? [String] {
                actionItems = strings.map { SummaryPayload.ActionItem(owner: "Unassigned", task: $0) }
            }
            if !actionItems.isEmpty { break }
        }

        let payload = SummaryPayload(
            overview: overview,
            keyPoints: stringArray(["key_points", "keyPoints", "points"]),
            decisions: stringArray(["decisions"]),
            actionItems: actionItems,
            openQuestions: stringArray(["open_questions", "openQuestions", "questions"]))
        return payload.isEmpty ? nil : payload
    }
}
