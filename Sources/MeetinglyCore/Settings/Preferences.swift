import Foundation

/// A tiny key/value abstraction so preferences are testable without touching the
/// real user defaults domain.
public protocol KeyValueStore: AnyObject {
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
    func removeObject(forKey key: String)
}

extension UserDefaults: KeyValueStore {}

public final class InMemoryKeyValueStore: KeyValueStore {
    private var storage: [String: Any] = [:]
    public init() {}
    public func object(forKey key: String) -> Any? { storage[key] }
    public func set(_ value: Any?, forKey key: String) {
        if let value { storage[key] = value } else { storage.removeValue(forKey: key) }
    }
    public func removeObject(forKey key: String) { storage.removeValue(forKey: key) }
}

/// Every user-configurable behavior in the PRD is reachable from here (FR-45).
public final class Preferences: @unchecked Sendable {
    public static let shared = Preferences(store: UserDefaults.standard)

    private let store: KeyValueStore
    private let lock = NSLock()

    /// Fires whenever any preference changes, so live UI and running services can react
    /// without an app restart (FR-45).
    public var onChange: ((String) -> Void)?

    public init(store: KeyValueStore) {
        self.store = store
    }

    private func value<T>(_ key: String, _ fallback: T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return (store.object(forKey: key) as? T) ?? fallback
    }

    private func setValue(_ key: String, _ newValue: Any?) {
        lock.lock()
        store.set(newValue, forKey: key)
        lock.unlock()
        onChange?(key)
    }

    // MARK: - General

    public var launchAtLogin: Bool {
        get { value(Keys.launchAtLogin, false) }
        set { setValue(Keys.launchAtLogin, newValue) }
    }

    public var hasCompletedOnboarding: Bool {
        get { value(Keys.hasCompletedOnboarding, false) }
        set { setValue(Keys.hasCompletedOnboarding, newValue) }
    }

    /// FR-51 / Section 12: the recording-consent disclosure must be acknowledged once
    /// before the Record action is enabled.
    public var hasAcknowledgedConsentDisclosure: Bool {
        get { value(Keys.consentAcknowledged, false) }
        set { setValue(Keys.consentAcknowledged, newValue) }
    }

    /// Section 12: optional courtesy notice copied to the clipboard when recording starts.
    public var courtesyNoticeEnabled: Bool {
        get { value(Keys.courtesyNoticeEnabled, false) }
        set { setValue(Keys.courtesyNoticeEnabled, newValue) }
    }

    public static let defaultCourtesyNotice =
        "Heads up - I'm using a local note-taking tool to record and transcribe this call."

    public var courtesyNoticeText: String {
        get { value(Keys.courtesyNoticeText, Preferences.defaultCourtesyNotice) }
        set { setValue(Keys.courtesyNoticeText, newValue) }
    }

    // MARK: - Detection (FR-5)

    public var detectionEnabled: Bool {
        get { value(Keys.detectionEnabled, true) }
        set { setValue(Keys.detectionEnabled, newValue) }
    }

    /// Bundle identifiers the user never wants prompts for.
    public var neverAskApps: [String] {
        get { value(Keys.neverAskApps, []) }
        set { setValue(Keys.neverAskApps, newValue) }
    }

    /// User additions to the built-in non-meeting denylist.
    public var extraDenylistApps: [String] {
        get { value(Keys.extraDenylist, []) }
        set { setValue(Keys.extraDenylist, newValue) }
    }

    /// Bundle identifiers the user explicitly rescued from the built-in denylist.
    public var denylistExceptions: [String] {
        get { value(Keys.denylistExceptions, []) }
        set { setValue(Keys.denylistExceptions, newValue) }
    }

    /// FR-6: seconds the mic may stay released before the meeting is considered over.
    public var endGracePeriodSeconds: Double {
        get { value(Keys.endGrace, 30.0) }
        set { setValue(Keys.endGrace, newValue) }
    }

    /// FR-1: sustained mic use before a meeting is declared, filtering transient blips.
    public var detectionDebounceSeconds: Double {
        get { value(Keys.detectionDebounce, 2.0) }
        set { setValue(Keys.detectionDebounce, newValue) }
    }

    /// FR-8 in v1 titled meetings from the calendar. v2 widens this to the upcoming
    /// list and the Join action, so the key is read under a clearer name while the
    /// stored key stays put - renaming it would silently reset the preference for
    /// anyone who had already enabled it.
    public var calendarEnabled: Bool {
        get { value(Keys.calendarTitling, false) }
        set { setValue(Keys.calendarTitling, newValue) }
    }

    /// Kept as the v1 spelling so existing call sites and tests read unchanged.
    public var calendarTitlingEnabled: Bool {
        get { calendarEnabled }
        set { calendarEnabled = newValue }
    }

    /// How far ahead the upcoming list looks, in hours.
    public var calendarLookAheadHours: Int {
        get { value(Keys.calendarLookAhead, 12) }
        set { setValue(Keys.calendarLookAhead, newValue) }
    }

    /// Calendars the user does not want meetings from, by title.
    public var excludedCalendarTitles: [String] {
        get { value(Keys.excludedCalendars, []) }
        set { setValue(Keys.excludedCalendars, newValue) }
    }

    /// Whether a notification is posted shortly before a calendar meeting starts.
    public var preMeetingPromptEnabled: Bool {
        get { value(Keys.preMeetingPrompt, true) }
        set { setValue(Keys.preMeetingPrompt, newValue) }
    }

    /// Solo blocks with no conferencing link are focus time for most people, but some
    /// users do record them.
    public var hideSoloCalendarEvents: Bool {
        get { value(Keys.hideSoloEvents, true) }
        set { setValue(Keys.hideSoloEvents, newValue) }
    }

    public var hideDeclinedCalendarEvents: Bool {
        get { value(Keys.hideDeclined, true) }
        set { setValue(Keys.hideDeclined, newValue) }
    }

    // MARK: - Transcription

    public var transcriptionEngineID: String {
        get { value(Keys.engineID, TranscriptionEngineID.parakeet.rawValue) }
        set { setValue(Keys.engineID, newValue) }
    }

    /// FR-26: nil means auto-detect.
    public var forcedLanguage: String? {
        get { value(Keys.forcedLanguage, nil as String?) }
        set { setValue(Keys.forcedLanguage, newValue) }
    }

    public var liveTranscriptionEnabled: Bool {
        get { value(Keys.liveTranscription, true) }
        set { setValue(Keys.liveTranscription, newValue) }
    }

    // MARK: - Summarization

    public var summarizationBaseURL: String {
        get { value(Keys.summaryBaseURL, "") }
        set { setValue(Keys.summaryBaseURL, newValue) }
    }

    public var summarizationModel: String {
        get { value(Keys.summaryModel, "") }
        set { setValue(Keys.summaryModel, newValue) }
    }

    /// PRD 10.4: configurable per provider profile, default 4096.
    public var summarizationContextTokens: Int {
        get { value(Keys.summaryContext, 4096) }
        set { setValue(Keys.summaryContext, newValue) }
    }

    /// FR-32: hosts the user has consented to send meeting content to.
    public var consentedRemoteHosts: [String] {
        get { value(Keys.consentedHosts, []) }
        set { setValue(Keys.consentedHosts, newValue) }
    }

    /// FR-37: nil uses the stock template.
    public var customPromptTemplate: String? {
        get { value(Keys.promptTemplate, nil as String?) }
        set { setValue(Keys.promptTemplate, newValue) }
    }

    public var isSummarizationConfigured: Bool {
        !summarizationBaseURL.trimmingCharacters(in: .whitespaces).isEmpty
            && !summarizationModel.trimmingCharacters(in: .whitespaces).isEmpty
    }

    // MARK: - Storage & privacy

    /// FR-17: transcript-only by default.
    public var keepRecordings: Bool {
        get { value(Keys.keepRecordings, false) }
        set { setValue(Keys.keepRecordings, newValue) }
    }

    /// FR-46: days after which kept audio is auto-deleted. 0 = never.
    public var audioRetentionDays: Int {
        get { value(Keys.retentionDays, 0) }
        set { setValue(Keys.retentionDays, newValue) }
    }

    public var spotlightIndexingEnabled: Bool {
        get { value(Keys.spotlight, true) }
        set { setValue(Keys.spotlight, newValue) }
    }

    /// FR-49: off by default and, in v1, never turned on by the app itself.
    public var diagnosticsEnabled: Bool {
        get { value(Keys.diagnostics, false) }
        set { setValue(Keys.diagnostics, newValue) }
    }

    /// FR-54: update checks can be disabled.
    public var automaticUpdateChecks: Bool {
        get { value(Keys.autoUpdate, true) }
        set { setValue(Keys.autoUpdate, newValue) }
    }

    public var lastUpdateCheck: Date? {
        get { value(Keys.lastUpdateCheck, nil as Date?) }
        set { setValue(Keys.lastUpdateCheck, newValue) }
    }

    // MARK: - Notes panel

    public var notesPanelFrame: String? {
        get { value(Keys.panelFrame, nil as String?) }
        set { setValue(Keys.panelFrame, newValue) }
    }

    public var notesPanelCollapsed: Bool {
        get { value(Keys.panelCollapsed, false) }
        set { setValue(Keys.panelCollapsed, newValue) }
    }

    public enum Keys {
        public static let launchAtLogin = "general.launchAtLogin"
        public static let hasCompletedOnboarding = "general.onboarded"
        public static let consentAcknowledged = "general.consentAcknowledged"
        public static let courtesyNoticeEnabled = "general.courtesyNoticeEnabled"
        public static let courtesyNoticeText = "general.courtesyNoticeText"
        public static let detectionEnabled = "detection.enabled"
        public static let neverAskApps = "detection.neverAsk"
        public static let extraDenylist = "detection.extraDenylist"
        public static let denylistExceptions = "detection.denylistExceptions"
        public static let endGrace = "detection.endGraceSeconds"
        public static let detectionDebounce = "detection.debounceSeconds"
        public static let calendarTitling = "detection.calendarTitling"
        public static let calendarLookAhead = "calendar.lookAheadHours"
        public static let excludedCalendars = "calendar.excludedTitles"
        public static let preMeetingPrompt = "calendar.preMeetingPrompt"
        public static let hideSoloEvents = "calendar.hideSoloEvents"
        public static let hideDeclined = "calendar.hideDeclined"
        public static let engineID = "transcription.engine"
        public static let forcedLanguage = "transcription.language"
        public static let liveTranscription = "transcription.live"
        public static let summaryBaseURL = "summarization.baseURL"
        public static let summaryModel = "summarization.model"
        public static let summaryContext = "summarization.contextTokens"
        public static let consentedHosts = "summarization.consentedHosts"
        public static let promptTemplate = "summarization.promptTemplate"
        public static let keepRecordings = "storage.keepRecordings"
        public static let retentionDays = "storage.retentionDays"
        public static let spotlight = "storage.spotlight"
        public static let diagnostics = "privacy.diagnostics"
        public static let autoUpdate = "update.automatic"
        public static let lastUpdateCheck = "update.lastCheck"
        public static let panelFrame = "panel.frame"
        public static let panelCollapsed = "panel.collapsed"
    }
}
