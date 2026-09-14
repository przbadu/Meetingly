import Foundation

/// A user's decision to capture a specific calendar meeting, made before the call has
/// started.
///
/// The arm is the whole point of the design. A calendar event cannot itself start a
/// recording, because the calendar knows when a meeting is scheduled and nothing about
/// whether it is actually happening. So the click records intent, and capture still
/// waits for a real process to open the microphone. Nothing is recorded in between.
public struct MeetingArm: Sendable, Equatable {
    public var meeting: UpcomingMeeting
    public var armedAt: Date
    /// Before this, the arm is a stated intention but does not adopt microphone
    /// activity. Arming an hour early must not mean an hour in which any unrelated
    /// call is silently captured.
    public var activeFrom: Date
    /// After this, the arm stops adopting microphone activity on its own and downgrades
    /// to an offer in the menu. Without an upper bound an arm left running all day
    /// would silently adopt an unrelated call hours later.
    public var expiresAt: Date

    /// How far ahead of the scheduled start an early arm begins listening.
    public static let leadIn: TimeInterval = 15 * 60
    /// How long past the scheduled start an arm keeps listening.
    public static let tail: TimeInterval = 10 * 60

    public init(meeting: UpcomingMeeting, armedAt: Date, activeFrom: Date, expiresAt: Date) {
        self.meeting = meeting
        self.armedAt = armedAt
        self.activeFrom = activeFrom
        self.expiresAt = expiresAt
    }

    /// The window in which the arm may adopt microphone activity without asking again.
    ///
    /// Bounded on both sides of the scheduled start. Arming at the last minute makes the
    /// arm active at once; arming well ahead of time defers it to shortly before the
    /// meeting, so the intervening calls are not swept up.
    public static func window(for meeting: UpcomingMeeting, armedAt: Date) -> (Date, Date) {
        let active = max(armedAt, meeting.startsAt.addingTimeInterval(-leadIn))
        let expires = max(meeting.startsAt.addingTimeInterval(tail), active.addingTimeInterval(tail))
        return (active, expires)
    }

    public static func make(meeting: UpcomingMeeting, armedAt: Date = Date()) -> MeetingArm {
        let (active, expires) = window(for: meeting, armedAt: armedAt)
        return MeetingArm(
            meeting: meeting, armedAt: armedAt, activeFrom: active, expiresAt: expires)
    }

    /// Whether the arm may adopt microphone activity right now.
    public func isLive(at now: Date = Date()) -> Bool {
        now >= activeFrom && now <= expiresAt
    }

    /// Whether the arm still stands as a stated intention, which is what the menu shows.
    /// An arm can be pending - stated, but not yet listening.
    public func isPending(at now: Date = Date()) -> Bool {
        now < activeFrom
    }
}

/// What the app should do the moment a user arms a meeting.
///
/// Resolving this synchronously matters: if the user is already in the call when they
/// click, waiting for the next detection event would mean waiting up to a full poll
/// interval while the meeting runs unrecorded.
public enum ArmOutcome: Sendable, Equatable {
    /// A meeting app already holds the microphone, so recording can start immediately
    /// against that process.
    case startNow(bundleID: String, processObjectID: UInt32)
    /// Nothing is using the microphone yet. The arm waits for detection to fire.
    case waitForMicrophone
    /// Neither capture permission is available, so arming would achieve nothing.
    case cannotRecord
}

/// The pure decision behind arming, separated from CoreAudio and from AppEnvironment so
/// the rules can be tested without a microphone or a calendar.
public enum ArmResolver {
    /// `inputUsers` is the live set of processes holding the microphone.
    ///
    /// The denylist still applies: arming expresses intent to record *a meeting*, not
    /// intent to record Siri or a dictation utility that happens to hold the mic. But
    /// the global detection switch does not, because the user has just asked for this
    /// explicitly and suppressing unsolicited prompts is not a reason to ignore a
    /// direct instruction.
    public static func resolve(
        inputUsers: [AudioProcessInfo],
        policy: DetectionPolicy,
        canRecord: Bool
    ) -> ArmOutcome {
        guard canRecord else { return .cannotRecord }

        var promptPolicy = policy
        promptPolicy.globallyEnabled = true

        let candidate = inputUsers.first {
            promptPolicy.decide(bundleID: $0.bundleID).shouldPrompt
        }
        guard let candidate else { return .waitForMicrophone }
        return .startNow(bundleID: candidate.bundleID, processObjectID: candidate.id)
    }

    /// Whether a detection event that arrives later should be adopted by a live arm
    /// rather than raising a second prompt.
    ///
    /// This is what stops the calendar path and the microphone path from both asking
    /// about the same meeting.
    public static func shouldAdopt(
        arm: MeetingArm?,
        bundleID: String,
        policy: DetectionPolicy,
        now: Date = Date()
    ) -> Bool {
        guard let arm, arm.isLive(at: now) else { return false }
        var promptPolicy = policy
        promptPolicy.globallyEnabled = true
        return promptPolicy.decide(bundleID: bundleID).shouldPrompt
    }
}

/// Keeps the upcoming list current and decides when it is stale enough to say so.
///
/// Refresh is deliberately cheap and periodic rather than push-based. macOS Calendar's
/// own sync latency dominates anything this could do, so a tighter loop would burn
/// battery to display the same rows.
public actor CalendarAwarenessService {
    private let provider: any CalendarProvider
    private var filter: UpcomingMeetingFilter
    private var cached: [UpcomingMeeting] = []
    private var lastRefresh: Date?
    private var refreshTask: Task<Void, Never>?

    /// How long the list may go without a refresh before the interface says so rather
    /// than presenting stale rows as current.
    public let stalenessThreshold: TimeInterval = 10 * 60

    public var onChange: (@Sendable ([UpcomingMeeting]) -> Void)?
    /// Raised once when a meeting first becomes imminent, so the app can offer to
    /// record it before the microphone goes live.
    public var onImminent: (@Sendable (UpcomingMeeting) -> Void)?

    private var announced: Set<String> = []

    public init(provider: any CalendarProvider, filter: UpcomingMeetingFilter = .init()) {
        self.provider = provider
        self.filter = filter
    }

    public func setHandlers(
        onChange: (@Sendable ([UpcomingMeeting]) -> Void)? = nil,
        onImminent: (@Sendable (UpcomingMeeting) -> Void)? = nil
    ) {
        if let onChange { self.onChange = onChange }
        if let onImminent { self.onImminent = onImminent }
    }

    public func updateFilter(_ newFilter: UpcomingMeetingFilter) {
        filter = newFilter
    }

    public func meetings() -> [UpcomingMeeting] { cached }

    public func isStale(at now: Date = Date()) -> Bool {
        guard let lastRefresh else { return true }
        return now.timeIntervalSince(lastRefresh) > stalenessThreshold
    }

    public func lastRefreshedAt() -> Date? { lastRefresh }

    @discardableResult
    public func refresh(now: Date = Date()) async -> [UpcomingMeeting] {
        guard await provider.isAuthorized else {
            cached = []
            onChange?([])
            return []
        }
        do {
            let raw = try await provider.events(
                from: now.addingTimeInterval(-filter.lookBehindSeconds),
                to: now.addingTimeInterval(filter.lookAheadSeconds))
            let shown = filter.apply(to: raw, now: now)
            let changed = shown != cached
            cached = shown
            lastRefresh = now
            if changed { onChange?(shown) }
            announceImminent(now: now)
            return shown
        } catch {
            Log.error(.detection, "calendar refresh failed: \(error.localizedDescription)")
            return cached
        }
    }

    /// Fires `onImminent` once per meeting, so a repeating refresh does not re-prompt
    /// for something the user already dismissed.
    private func announceImminent(now: Date) {
        for meeting in cached where meeting.isImminent(at: now) {
            guard !announced.contains(meeting.id) else { continue }
            announced.insert(meeting.id)
            onImminent?(meeting)
        }
        // Forget meetings that have fallen out of the window so a recurring event can
        // announce again tomorrow.
        let live = Set(cached.map(\.id))
        announced.formIntersection(live)
    }

    public func markAnnounced(_ meetingID: String) {
        announced.insert(meetingID)
    }

    public func start(interval: TimeInterval = 60) {
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
    }

    public func stop() {
        refreshTask?.cancel()
        refreshTask = nil
    }
}

extension UpcomingMeetingFilter {
    /// Builds the filter from user preferences, so the rules live in one place and the
    /// settings pane is the only thing that has to know about defaults.
    public init(preferences: Preferences) {
        self.init(
            lookAheadSeconds: TimeInterval(preferences.calendarLookAheadHours) * 3600,
            lookBehindSeconds: 15 * 60,
            excludedCalendarTitles: Set(preferences.excludedCalendarTitles),
            maximumDurationSeconds: 8 * 3600,
            hideDeclined: preferences.hideDeclinedCalendarEvents,
            hideSoloEvents: preferences.hideSoloCalendarEvents)
    }
}
