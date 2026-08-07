import Foundation

/// Decides whether a process opening the microphone should raise the record prompt.
///
/// PRD Section 14 is explicit that this must be a *denylist*, never an allowlist: an
/// allowlist silently misses an unrecognized meeting client, which is a worse failure
/// than an occasional false prompt on a dismissible notification.
public struct DetectionPolicy: Sendable, Equatable {
    /// Known non-meeting microphone users (dictation, Siri, voice memos, media apps).
    ///
    /// Verified against a live `kAudioHardwarePropertyProcessObjectList` dump rather
    /// than guessed - several of these use bundle identifiers that differ from the
    /// obvious spelling (`com.apple.CoreSpeech`, not `com.apple.corespeechd`).
    public static let builtInDenylist: Set<String> = [
        // System speech, dictation, and Siri.
        "com.apple.CoreSpeech",
        "com.apple.corespeechd",
        "com.apple.SpeechRecognitionCore.speechrecognitiond",
        "com.apple.speech.recognition.AppleSpeechRecognition.SpeechRecognitionAgent",
        "com.apple.assistantd",
        "com.apple.Siri",
        "com.apple.SiriNCService",
        "com.apple.siri.embeddedspeech",
        "com.apple.dictationd",
        "com.apple.accessibility.heard",
        "com.apple.universalaccessd",
        // Recording and media apps.
        "com.apple.VoiceMemos",
        "com.apple.QuickTimePlayerX",
        "com.apple.Music",
        "com.apple.Podcasts",
        "com.apple.TV",
        "com.apple.PhotoBooth",
        "com.spotify.client",
        "com.apple.GarageBand10",
        "com.apple.logic10",
        "com.audacityteam.audacity",
        // Meetingly itself, and the other note-takers a user might run alongside it.
        "com.meetingly.app",
        "com.granola.app",
        // Push-to-talk dictation utilities, which hold the mic constantly.
        "ru.starmel.OpenSuperWhisper",
        "com.opensuperwhisper.app",
        "com.superwhisper.app",
        "com.wisprflow.app",
    ]

    /// Bundle-identifier prefixes that are never meetings. This catches the helper
    /// processes multi-process apps spawn (`com.granola.app.helper`) and Apple's
    /// speech daemons without having to enumerate every one.
    public static let denylistPrefixes: [String] = [
        "com.apple.speech",
        "com.apple.Siri",
        "com.apple.CoreSpeech",
        "com.meetingly.",
        "com.granola.",
    ]

    /// Meeting apps we can name in the prompt. Unlisted apps still prompt - this map
    /// only makes the copy nicer, it never gates detection.
    public static let knownMeetingApps: [String: String] = [
        "us.zoom.xos": "Zoom",
        "com.microsoft.teams": "Microsoft Teams",
        "com.microsoft.teams2": "Microsoft Teams",
        "com.tinyspeck.slackmacgap": "Slack",
        "com.cisco.webexmeetingsapp": "Webex",
        "com.webex.meetingmanager": "Webex",
        "com.apple.FaceTime": "FaceTime",
        "com.google.Chrome": "Chrome",
        "com.apple.Safari": "Safari",
        "org.mozilla.firefox": "Firefox",
        "com.microsoft.edgemac": "Microsoft Edge",
        "com.brave.Browser": "Brave",
        "com.hnc.Discord": "Discord",
        "com.electron.whereby": "Whereby",
        "com.around.Around": "Around",
        "com.pop.pop": "Pop",
        "com.loom.desktop": "Loom",
        "com.gotomeeting.GoToMeeting": "GoToMeeting",
        "com.bluejeansnet.BlueJeans": "BlueJeans",
        "com.ringcentral.glip": "RingCentral",
    ]

    public var globallyEnabled: Bool
    public var neverAskApps: Set<String>
    public var extraDenylist: Set<String>
    /// Bundle identifiers the user rescued from the built-in denylist.
    public var denylistExceptions: Set<String>

    public init(
        globallyEnabled: Bool = true,
        neverAskApps: Set<String> = [],
        extraDenylist: Set<String> = [],
        denylistExceptions: Set<String> = []
    ) {
        self.globallyEnabled = globallyEnabled
        self.neverAskApps = neverAskApps
        self.extraDenylist = extraDenylist
        self.denylistExceptions = denylistExceptions
    }

    public init(preferences: Preferences) {
        self.init(
            globallyEnabled: preferences.detectionEnabled,
            neverAskApps: Set(preferences.neverAskApps),
            extraDenylist: Set(preferences.extraDenylistApps),
            denylistExceptions: Set(preferences.denylistExceptions))
    }

    public enum Decision: Sendable, Equatable {
        case prompt(appName: String)
        case ignoreDenylisted
        case ignoreUserPreference
        case ignoreDetectionOff

        public var shouldPrompt: Bool {
            if case .prompt = self { return true }
            return false
        }
    }

    public func decide(bundleID: String) -> Decision {
        guard globallyEnabled else { return .ignoreDetectionOff }
        if neverAskApps.contains(bundleID) { return .ignoreUserPreference }
        if extraDenylist.contains(bundleID) { return .ignoreDenylisted }
        guard !denylistExceptions.contains(bundleID) else {
            return .prompt(appName: Self.displayName(for: bundleID))
        }
        if Self.builtInDenylist.contains(bundleID) { return .ignoreDenylisted }
        if Self.denylistPrefixes.contains(where: { bundleID.hasPrefix($0) }) {
            return .ignoreDenylisted
        }
        return .prompt(appName: Self.displayName(for: bundleID))
    }

    /// A readable app name for the prompt.
    ///
    /// Multi-process apps hold the microphone from a helper process, so the raw bundle
    /// identifier is often something like `com.google.Chrome.helper`. Matching the
    /// longest known prefix turns that back into "Chrome" instead of "Helper".
    public static func displayName(for bundleID: String) -> String {
        if let known = knownMeetingApps[bundleID] { return known }

        let prefixMatch = knownMeetingApps
            .filter { bundleID.hasPrefix($0.key + ".") }
            .max { $0.key.count < $1.key.count }
        if let prefixMatch { return prefixMatch.value }

        // Strip the helper suffixes that would otherwise become the display name.
        var components = bundleID.split(separator: ".").map(String.init)
        let noise: Set<String> = ["helper", "app", "ServiceExtension", "Helper", "renderer", "gpu"]
        while components.count > 1, noise.contains(components[components.count - 1]) {
            components.removeLast()
        }
        guard let last = components.last, !last.isEmpty else { return bundleID }
        return last.prefix(1).uppercased() + last.dropFirst()
    }

    /// The bundle identifiers whose audio should be tapped for a meeting in `bundleID`.
    ///
    /// Browsers and Electron apps play meeting audio from a helper process that is not
    /// the one holding the microphone, so tapping only the detected process can capture
    /// silence. Tapping every process sharing the app's bundle prefix covers all of
    /// them while still excluding every other app on the system.
    public static func relatedBundleIDs(for bundleID: String, among candidates: [String]) -> [String] {
        let root = rootBundleID(bundleID)
        return candidates.filter { $0 == bundleID || rootBundleID($0) == root }
    }

    static func rootBundleID(_ bundleID: String) -> String {
        var components = bundleID.split(separator: ".").map(String.init)
        let noise: Set<String> = ["helper", "app", "ServiceExtension", "Helper", "renderer", "gpu"]
        while components.count > 2, noise.contains(components[components.count - 1]) {
            components.removeLast()
        }
        return components.joined(separator: ".")
    }

    /// The default meeting title when no calendar event matches (PRD 10.5 example:
    /// "Zoom - Aug 7, 10:02").
    public static func defaultTitle(bundleID: String?, date: Date) -> String {
        let formatter = DateFormatter()
        // A fixed 24-hour format keeps auto-generated titles stable and sortable
        // regardless of locale. Titles are editable (FR-39) if the user prefers otherwise.
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM d, H:mm"
        let stamp = formatter.string(from: date)
        guard let bundleID else { return "Meeting - \(stamp)" }
        return "\(displayName(for: bundleID)) - \(stamp)"
    }
}
