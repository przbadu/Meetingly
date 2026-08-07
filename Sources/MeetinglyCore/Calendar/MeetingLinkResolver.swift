import Foundation

/// Where a conferencing link was found, which decides both precedence and how much the
/// interface should trust it.
public enum LinkSource: String, Sendable, Equatable, Codable, CaseIterable {
    /// Supplied by a calendar provider from a structured conferencing field. Nothing
    /// produces this yet; it is the rank an authoritative source would occupy.
    case providerStructured
    /// Pasted by the user for a recurring series, which beats anything inferred.
    case userSupplied
    /// EKEvent.url, the closest thing EventKit has to a structured field.
    case eventURL
    /// Scraped out of the location field, where Zoom and Teams links commonly sit.
    case location
    /// Scraped out of the event body, which is where invite boilerplate lands.
    case notes

    /// Lower sorts first. Precedence is deliberate rather than incidental: a link the
    /// user pasted must never be overridden by one guessed out of an event body.
    var rank: Int {
        switch self {
        case .providerStructured: return 0
        case .userSupplied: return 1
        case .eventURL: return 2
        case .location: return 3
        case .notes: return 4
        }
    }

    /// Whether the interface should present this as a confident Join action.
    public var isHighConfidence: Bool {
        switch self {
        case .providerStructured, .userSupplied, .eventURL: return true
        case .location, .notes: return false
        }
    }
}

public enum ConferencePlatform: String, Sendable, Equatable, Codable, CaseIterable {
    case googleMeet
    case zoom
    case microsoftTeams
    case webex
    case whereby
    case other

    public var displayName: String {
        switch self {
        case .googleMeet: return "Google Meet"
        case .zoom: return "Zoom"
        case .microsoftTeams: return "Microsoft Teams"
        case .webex: return "Webex"
        case .whereby: return "Whereby"
        case .other: return "the meeting"
        }
    }
}

public struct ConferenceLink: Sendable, Equatable, Codable {
    public var url: URL
    public var platform: ConferencePlatform
    public var source: LinkSource

    public init(url: URL, platform: ConferencePlatform, source: LinkSource) {
        self.url = url
        self.platform = platform
        self.source = source
    }
}

/// Finds the join link for a calendar event.
///
/// EventKit exposes no conferencing API - `EKEvent` has no join-URL property - so the
/// link has to be recovered from whichever human-facing field the inviting platform
/// happened to write it into. That varies by platform and by how the invite was
/// created, so this checks all of them in a defined order rather than betting on one.
///
/// It is a pure function over strings with no I/O, which is what makes the behaviour
/// testable without a calendar, a network, or a permission prompt.
public enum MeetingLinkResolver {

    public static func resolve(
        url: URL? = nil,
        location: String? = nil,
        notes: String? = nil,
        userSupplied: URL? = nil
    ) -> ConferenceLink? {
        var candidates: [ConferenceLink] = []

        if let userSupplied, let platform = platform(for: userSupplied) {
            candidates.append(
                ConferenceLink(url: userSupplied, platform: platform, source: .userSupplied))
        }
        if let url, let platform = platform(for: url) {
            candidates.append(ConferenceLink(url: url, platform: platform, source: .eventURL))
        }
        if let location, let found = firstConferenceURL(in: location) {
            candidates.append(
                ConferenceLink(url: found.0, platform: found.1, source: .location))
        }
        if let notes, let found = firstConferenceURL(in: notes) {
            candidates.append(ConferenceLink(url: found.0, platform: found.1, source: .notes))
        }

        return candidates.min { $0.source.rank < $1.source.rank }
    }

    /// Classifies a URL by host. Matching is on host components rather than substrings,
    /// so a link merely mentioning "zoom.us" inside another domain is not misread.
    public static func platform(for url: URL) -> ConferencePlatform? {
        guard let host = url.host?.lowercased() else { return nil }
        let path = url.path.lowercased()

        if host == "meet.google.com" { return .googleMeet }
        if host == "zoom.us" || host.hasSuffix(".zoom.us") {
            // Zoom hosts also serve marketing and account pages; only a join path is a
            // meeting. /j/ and /w/ and /my/ are the join forms.
            guard path.hasPrefix("/j/") || path.hasPrefix("/w/") || path.hasPrefix("/my/")
                    || path.hasPrefix("/s/")
            else { return nil }
            return .zoom
        }
        if host == "teams.microsoft.com" || host.hasSuffix(".teams.microsoft.com") {
            guard path.contains("/l/meetup-join") || path.contains("/meet/") else { return nil }
            return .microsoftTeams
        }
        if host == "teams.live.com" { return .microsoftTeams }
        if host == "webex.com" || host.hasSuffix(".webex.com") {
            guard path.contains("/meet") || path.contains("/j.php") || path.contains("/join")
            else { return nil }
            return .webex
        }
        if host == "whereby.com" || host.hasSuffix(".whereby.com") { return .whereby }
        return nil
    }

    /// Scans free text for the first recognizable conferencing URL.
    ///
    /// `NSDataDetector` is used rather than a regular expression because invite bodies
    /// wrap, contain punctuation adjacent to links, and are sometimes HTML.
    static func firstConferenceURL(in text: String) -> (URL, ConferencePlatform)? {
        guard !text.isEmpty else { return nil }
        guard
            let detector = try? NSDataDetector(
                types: NSTextCheckingResult.CheckingType.link.rawValue)
        else { return nil }

        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        for match in detector.matches(in: text, options: [], range: range) {
            guard let url = match.url, let platform = platform(for: url) else { continue }
            return (url, platform)
        }
        return nil
    }

    /// True when the text mentions a conferencing service but no usable link could be
    /// extracted, which is the case worth telling the user about: the meeting clearly
    /// is a video call, but Meetingly cannot open it.
    public static func mentionsConferencingWithoutLink(location: String?, notes: String?) -> Bool {
        let haystack = [location, notes].compactMap { $0 }.joined(separator: " ").lowercased()
        guard !haystack.isEmpty else { return false }
        let mentions = ["google meet", "zoom", "microsoft teams", "webex", "video call"]
        guard mentions.contains(where: { haystack.contains($0) }) else { return false }
        return resolve(location: location, notes: notes) == nil
    }
}
