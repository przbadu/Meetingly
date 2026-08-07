import Combine
import Foundation
import MeetinglyCore
import SwiftUI

/// The single object the whole UI observes. It owns the coordinator, mirrors its
/// callbacks onto the main actor as published state, and holds the app-wide services.
@MainActor
final class AppEnvironment: ObservableObject {
    static let shared = AppEnvironment()

    let store: MeetingStore
    let preferences: Preferences
    let secrets: SecretStore
    let coordinator: RecordingCoordinator
    let spotlight: SpotlightIndexer
    let notifications: NotificationCenterService
    let detector: MeetingDetector
    let calendar: CalendarService
    let calendarProvider: EventKitCalendarProvider
    let calendarAwareness: CalendarAwarenessService

    // MARK: - Published state

    @Published private(set) var captureState: CaptureState = .idle
    @Published private(set) var activeMeeting: Meeting?
    @Published private(set) var elapsedMS: Int = 0
    @Published private(set) var inputLevel: Float = 0
    @Published private(set) var liveSegments: [Segment] = []
    @Published private(set) var provisional: [Channel: String] = [:]
    @Published private(set) var warnings: [String] = []
    @Published var statusMessage: String?
    @Published var errorMessage: String?

    @Published private(set) var meetings: [Meeting] = []
    @Published private(set) var modelState: ModelState = .unknown
    @Published private(set) var modelProgress: Double = 0
    @Published private(set) var summarizingMeetingID: String?
    @Published private(set) var summaryProgress: SummarizationProgress?

    /// A detected meeting the user has not answered yet (FR-2, FR-3).
    @Published var pendingDetection: PendingDetection?
    /// A provider awaiting the FR-32 consent sheet. Nothing has been sent when this
    /// is set - the request is blocked until the user decides.
    @Published var pendingConsent: PendingConsent?

    struct PendingConsent: Identifiable, Equatable {
        let id = UUID()
        var host: String
        var meetingID: String
        var reachability: ProviderProfile.Reachability
        var model: String
        var segmentCount: Int
        var noteCount: Int
        var highlightCount: Int
    }

    @Published var capability: CaptureCapability = CaptureCapability(
        microphone: .notDetermined, systemAudio: .notDetermined)

    /// The upcoming calendar meetings shown in the menu bar (FR-60).
    @Published private(set) var upcomingMeetings: [UpcomingMeeting] = []
    /// The meeting the user armed, if any. Capture still waits for a real process to
    /// open the microphone; the arm only records intent (FR-64).
    @Published private(set) var arm: MeetingArm?
    @Published private(set) var calendarIsStale = false

    enum ModelState: Equatable {
        case unknown
        case missing
        case downloading
        case ready
    }

    struct PendingDetection: Identifiable, Equatable {
        let id = UUID()
        var bundleID: String
        var appName: String
        var processObjectID: UInt32
        var detectedAt: Date
    }

    // MARK: - Init

    private var promptTimeoutTask: Task<Void, Never>?
    private var maintenanceTimer: Timer?
    private var noteRowID: Int64?

    private init() {
        try? AppPaths.createDirectories()

        let preferences = Preferences(store: UserDefaults.standard)
        self.preferences = preferences
        self.secrets = KeychainSecretStore.shared

        let store: MeetingStore
        do {
            store = try MeetingStore(url: AppPaths.databaseURL)
        } catch {
            // A corrupt database must not brick the app: fall back to a fresh file and
            // keep the old one aside for the user.
            Log.error(.storage, "database open failed: \(error)")
            let backup = AppPaths.supportDirectory
                .appendingPathComponent("meetingly-corrupt-\(Int(Date().timeIntervalSince1970)).sqlite")
            try? FileManager.default.moveItem(at: AppPaths.databaseURL, to: backup)
            store = try! MeetingStore(url: AppPaths.databaseURL)
        }
        self.store = store

        self.spotlight = SpotlightIndexer(enabled: preferences.spotlightIndexingEnabled)
        self.notifications = NotificationCenterService()
        self.calendar = CalendarService()
        let provider = EventKitCalendarProvider()
        self.calendarProvider = provider
        self.calendarAwareness = CalendarAwarenessService(
            provider: provider, filter: UpcomingMeetingFilter(preferences: preferences))

        let engineProvider: @Sendable () async throws -> any TranscriptionEngine = {
            await EngineFactory.make(engineID: preferences.transcriptionEngineID)
        }

        self.coordinator = RecordingCoordinator(
            store: store,
            preferences: preferences,
            secrets: KeychainSecretStore.shared,
            engineProvider: engineProvider)

        self.detector = MeetingDetector(
            policy: DetectionPolicy(preferences: preferences),
            debounceSeconds: preferences.detectionDebounceSeconds,
            graceSeconds: preferences.endGracePeriodSeconds)

        wireUp()
    }

    private func wireUp() {
        let spotlight = self.spotlight
        store.onMeetingChanged = { bundle in spotlight.index(bundle) }
        store.onMeetingDeleted = { id in spotlight.remove(meetingID: id) }

        coordinator.onStateChange = { [weak self] state, meeting in
            Task { @MainActor in
                self?.captureState = state
                self?.activeMeeting = meeting
                if state == .idle {
                    self?.elapsedMS = 0
                    self?.inputLevel = 0
                    self?.liveSegments = []
                    self?.provisional = [:]
                    self?.warnings = []
                    self?.noteRowID = nil
                }
            }
        }
        coordinator.onElapsed = { [weak self] elapsed in
            Task { @MainActor in self?.elapsedMS = elapsed }
        }
        coordinator.onLevel = { [weak self] level in
            Task { @MainActor in self?.inputLevel = level }
        }
        coordinator.onLiveTranscript = { [weak self] committed, provisional in
            Task { @MainActor in
                self?.liveSegments.append(contentsOf: committed)
                self?.provisional = provisional
            }
        }
        coordinator.onWarning = { [weak self] warning in
            Task { @MainActor in
                guard let self, !self.warnings.contains(warning) else { return }
                self.warnings.append(warning)
            }
        }
        coordinator.onError = { [weak self] message in
            Task { @MainActor in self?.errorMessage = message }
        }
        coordinator.onMeetingReady = { [weak self] meetingID in
            Task { @MainActor in
                guard let self else { return }
                self.refreshMeetings()
                let title = (try? self.store.meeting(id: meetingID))??.title ?? "Meeting"
                self.notifications.postTranscriptReady(meetingID: meetingID, title: title)
            }
        }

        detector.onEvent = { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }

        preferences.onChange = { [weak self] key in
            Task { @MainActor in self?.preferencesChanged(key) }
        }

        Task {
            await coordinator.summarizationService.setHandlers(
                onCompleted: { [weak self] meetingID in
                    Task { @MainActor in
                        guard let self else { return }
                        self.summarizingMeetingID = nil
                        self.summaryProgress = nil
                        self.refreshMeetings()
                        let title = (try? self.store.meeting(id: meetingID))?.title ?? "Meeting"
                        self.notifications.postSummaryReady(meetingID: meetingID, title: title)
                    }
                },
                onFailed: { [weak self] _, message in
                    Task { @MainActor in
                        self?.summarizingMeetingID = nil
                        self?.summaryProgress = nil
                        self?.statusMessage = message
                        self?.refreshMeetings()
                    }
                },
                onProgress: { [weak self] meetingID, progress in
                    Task { @MainActor in
                        self?.summarizingMeetingID = meetingID
                        self?.summaryProgress = progress
                    }
                },
                onConsentRequired: { [weak self] meetingID, host in
                    Task { @MainActor in self?.presentConsent(meetingID: meetingID, host: host) }
                })
            await coordinator.transcriptionService.setHandlers(
                onTranscribed: { [weak self] _ in
                    Task { @MainActor in self?.refreshMeetings() }
                },
                onFailed: { [weak self] _, message in
                    Task { @MainActor in
                        self?.statusMessage = "Transcription failed: \(message)"
                        self?.refreshMeetings()
                    }
                })
        }
    }

    // MARK: - Lifecycle

    func start() {
        refreshMeetings()
        refreshCapability()

        let recovered = coordinator.recoverInterruptedRecordings()
        if !recovered.isEmpty {
            statusMessage =
                "Recovered \(recovered.count) interrupted recording\(recovered.count == 1 ? "" : "s")."
            notifications.postRecovered(count: recovered.count)
        }

        coordinator.drainQueues()
        coordinator.runMaintenance()
        refreshModelState()

        if preferences.detectionEnabled { detector.start() }

        if preferences.calendarEnabled { startCalendarAwareness() }

        // FR-46: a daily maintenance pass for the retention policy.
        maintenanceTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.coordinator.runMaintenance() }
        }

        if preferences.spotlightIndexingEnabled {
            Task.detached(priority: .utility) { [store, spotlight] in
                for meeting in (try? store.allMeetings()) ?? [] {
                    if let bundle = try? store.bundle(meetingId: meeting.id) { spotlight.index(bundle) }
                }
            }
        }
    }

    func shutdown() {
        detector.stop()
        Task { await calendarAwareness.stop() }
        maintenanceTimer?.invalidate()
        if coordinator.isRecording { try? coordinator.stopRecording() }
    }

    // MARK: - Detection handling

    private func handle(_ event: DetectionEvent) {
        // FR-66: a live arm adopts the microphone activity it was waiting for rather
        // than letting a second prompt appear for a meeting the user already chose.
        switch event {
        case .meetingStarted(let bundleID, _, let processObjectID),
            .meetingSwitched(_, let bundleID, _, let processObjectID):
            if !coordinator.isRecording,
                ArmResolver.shouldAdopt(
                    arm: arm, bundleID: bundleID, policy: DetectionPolicy(preferences: preferences))
            {
                startArmedRecording(bundleID: bundleID, processObjectID: processObjectID)
                return
            }
        case .meetingEnded:
            break
        }

        switch event {
        case .meetingStarted(let bundleID, let appName, let processObjectID):
            guard !coordinator.isRecording else {
                // FR-7: one recording at a time; the prompt still appears so the user can
                // choose, but starting it requires stopping the current recording.
                presentPrompt(bundleID: bundleID, appName: appName, processObjectID: processObjectID)
                return
            }
            presentPrompt(bundleID: bundleID, appName: appName, processObjectID: processObjectID)

        case .meetingEnded(let bundleID):
            guard coordinator.isRecording,
                coordinator.currentMeeting?.sourceApp == bundleID
            else {
                if pendingDetection?.bundleID == bundleID { pendingDetection = nil }
                return
            }
            stopRecording(reason: "\(DetectionPolicy.displayName(for: bundleID)) ended")

        case .meetingSwitched(let from, let to, let appName, let processObjectID):
            if coordinator.isRecording, coordinator.currentMeeting?.sourceApp == from {
                stopRecording(reason: "\(DetectionPolicy.displayName(for: from)) ended")
            }
            // The event already carries the new app's bundle identifier. Deriving it
            // back from the display name instead loses it entirely for unrecognized
            // apps and picks arbitrarily when two identifiers share a name, which then
            // breaks both tap targeting and the meeting's recorded source app.
            presentPrompt(bundleID: to, appName: appName, processObjectID: processObjectID)
        }
    }

    private func presentPrompt(bundleID: String, appName: String, processObjectID: UInt32) {
        let detection = PendingDetection(
            bundleID: bundleID, appName: appName, processObjectID: processObjectID,
            detectedAt: Date())
        pendingDetection = detection
        notifications.postMeetingDetected(appName: appName, detectionID: detection.id.uuidString)

        // FR-3: the prompt auto-dismisses after 60 seconds; the menu bar keeps offering it.
        promptTimeoutTask?.cancel()
        promptTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.pendingDetection?.id == detection.id else { return }
                self.notifications.withdrawMeetingDetected(detectionID: detection.id.uuidString)
            }
        }
    }

    func dismissDetection() {
        // FR-2: Dismiss records nothing and creates no meeting entry.
        if let id = pendingDetection?.id.uuidString {
            notifications.withdrawMeetingDetected(detectionID: id)
        }
        pendingDetection = nil
        promptTimeoutTask?.cancel()
    }

    // MARK: - Recording control

    /// Section 12: the consent disclosure must be acknowledged before recording is possible.
    var canRecord: Bool {
        preferences.hasAcknowledgedConsentDisclosure && capability.canRecord
    }

    func startRecording(from detection: PendingDetection? = nil) {
        let detection = detection ?? pendingDetection
        dismissDetection()

        guard canRecord else {
            errorMessage =
                preferences.hasAcknowledgedConsentDisclosure
                ? "Meetingly can't record: neither Microphone nor System Audio Recording is available."
                : "Please finish setup first - Meetingly needs you to acknowledge the recording disclosure."
            return
        }

        if coordinator.isRecording { try? coordinator.stopRecording() }

        // FR-12: warn on low disk before starting rather than failing mid-meeting.
        if DiskSpace.availableBytes() < DiskSpace.recordingWarningThreshold {
            statusMessage = "Low disk space - Meetingly will stop recording if the disk fills up."
        }

        let target: CaptureTarget
        if let detection {
            target = CaptureTarget(
                processObjectID: detection.processObjectID,
                bundleID: detection.bundleID,
                appName: detection.appName)
            detector.adopt(bundleID: detection.bundleID)
        } else {
            // FR-4: manual start with no detection taps whatever is playing audio.
            let candidate = AudioProcesses.usingInput().first {
                DetectionPolicy(preferences: preferences).decide(bundleID: $0.bundleID).shouldPrompt
            }
            if let candidate {
                target = CaptureTarget(
                    processObjectID: candidate.id,
                    bundleID: candidate.bundleID,
                    appName: DetectionPolicy.displayName(for: candidate.bundleID))
                detector.adopt(bundleID: candidate.bundleID)
            } else {
                target = CaptureTarget.system
            }
        }

        // FR-8: title from the calendar when the user enabled it.
        var title: String?
        var eventID: String?
        var attendees: [String] = []
        if preferences.calendarTitlingEnabled, let match = calendar.currentEvent() {
            title = match.title
            eventID = match.identifier
            attendees = match.attendees
        }

        do {
            let meeting = try coordinator.startRecording(
                .init(target: target, title: title, calendarEventID: eventID, attendees: attendees))
            activeMeeting = meeting
            captureState = .recording
            warnings = coordinator.currentWarnings
            NotesPanelController.shared.show()

            // Section 12: the optional courtesy notice, one keystroke from the meeting chat.
            if preferences.courtesyNoticeEnabled {
                Clipboard.copy(preferences.courtesyNoticeText)
                statusMessage = "Recording notice copied - paste it into the meeting chat."
            }
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "Recording could not start."
        }
    }

    func stopRecording(reason: String? = nil) {
        guard coordinator.isRecording else { return }
        _ = try? coordinator.stopRecording()
        captureState = .idle
        NotesPanelController.shared.hide()
        if let reason {
            statusMessage = "\(reason) - recording stopped."
            notifications.postRecordingStopped(reason: reason)
        }
        refreshMeetings()
    }

    func togglePauseResume() {
        switch captureState {
        case .recording: coordinator.pause()
        case .paused: try? coordinator.resume()
        default: break
        }
    }

    func discardRecording() {
        coordinator.discardRecording()
        NotesPanelController.shared.hide()
        refreshMeetings()
    }

    func toggleRecording() {
        if coordinator.isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    // MARK: - Notes & highlights

    func saveLiveNote(_ text: String) {
        guard coordinator.isRecording else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        noteRowID = try? coordinator.upsertLiveNote(id: noteRowID, text: trimmed)
    }

    /// A blank line in the notes field starts a new timestamped note.
    func commitNoteAnchor() {
        noteRowID = nil
    }

    func addHighlight() {
        guard let highlight = try? coordinator.addHighlight(), highlight != nil else { return }
        statusMessage = "Highlighted \(TimeFormat.clock(elapsedMS))"
    }

    // MARK: - Library

    func refreshMeetings() {
        meetings = (try? store.allMeetings()) ?? []
    }

    func deleteMeeting(_ id: String) {
        try? store.deleteMeeting(id: id)
        refreshMeetings()
    }

    func retrySummary(_ meetingID: String) {
        Task {
            _ = await coordinator.summarizationService.summarize(meetingID: meetingID)
            await MainActor.run { self.refreshMeetings() }
        }
    }

    func regenerateSummary(_ meetingID: String) {
        retrySummary(meetingID)
    }

    func retranscribe(_ meetingID: String) {
        Task {
            try? store.updateMeeting(id: meetingID) { $0.transcriptionStatus = .pending }
            await coordinator.transcriptionService.processQueue()
            if preferences.isSummarizationConfigured {
                _ = await coordinator.summarizationService.summarize(meetingID: meetingID)
            }
            await MainActor.run { self.refreshMeetings() }
        }
    }

    /// Builds the sheet's contents from the meeting that is actually blocked, so the
    /// counts shown are the ones that would be transmitted.
    private func presentConsent(meetingID: String, host: String) {
        let bundle = try? store.bundle(meetingId: meetingID)
        let profile = ProviderProfile(
            baseURL: preferences.summarizationBaseURL, model: preferences.summarizationModel)
        pendingConsent = PendingConsent(
            host: host,
            meetingID: meetingID,
            reachability: profile.reachability,
            model: preferences.summarizationModel,
            segmentCount: bundle?.segments.count ?? 0,
            noteCount: bundle?.notes.count ?? 0,
            highlightCount: bundle?.highlights.count ?? 0)
    }

    func grantConsentAndSummarize() {
        guard let pending = pendingConsent else { return }
        pendingConsent = nil
        Task {
            await coordinator.summarizationService.grantConsent(host: pending.host)
            _ = await coordinator.summarizationService.summarize(meetingID: pending.meetingID)
            await MainActor.run { self.refreshMeetings() }
        }
    }

    func declineConsent() {
        // FR-32: declining aborts the send and leaves the meeting unsummarized.
        pendingConsent = nil
    }

    /// Lets Settings approve the configured endpoint up front, so the first meeting
    /// is not the moment the user discovers the gate.
    func trustConfiguredEndpoint() {
        let profile = ProviderProfile(
            baseURL: preferences.summarizationBaseURL, model: preferences.summarizationModel)
        guard let host = profile.host else { return }
        Task {
            await coordinator.summarizationService.grantConsent(host: host)
            await MainActor.run { self.objectWillChange.send() }
            coordinator.drainQueues()
        }
    }

    func isConfiguredEndpointTrusted() -> Bool {
        let profile = ProviderProfile(
            baseURL: preferences.summarizationBaseURL, model: preferences.summarizationModel)
        guard profile.requiresConsent else { return true }
        guard let host = profile.host else { return false }
        return preferences.consentedRemoteHosts.contains(host)
    }

    // MARK: - Model management

    func refreshModelState() {
        let engineID = preferences.transcriptionEngineID
        Task {
            let engine = await EngineFactory.make(engineID: engineID)
            let available = await engine.isAvailable
            await MainActor.run { self.modelState = available ? .ready : .missing }
        }
    }

    func downloadModel() {
        guard modelState != .downloading else { return }
        modelState = .downloading
        modelProgress = 0
        Task {
            do {
                try await ParakeetModelInstaller().download(progress: { fraction in
                    Task { @MainActor in self.modelProgress = fraction }
                })
                await MainActor.run {
                    self.modelState = .ready
                    self.modelProgress = 1
                    self.statusMessage = "Transcription model ready."
                }
                // FR-25: queued meetings transcribe automatically once the model lands.
                coordinator.drainQueues()
            } catch {
                await MainActor.run {
                    self.modelState = .missing
                    self.errorMessage =
                        (error as? LocalizedError)?.errorDescription ?? "The model download failed."
                }
            }
        }
    }

    func deleteModel() {
        try? ParakeetModelInstaller().delete()
        refreshModelState()
    }

    var modelBytesOnDisk: Int64 { ParakeetModelInstaller().installedBytes }

    // MARK: - Permissions

    func refreshCapability() {
        capability = CaptureCapability.current()
    }

    func requestMicrophone() async {
        _ = await Permissions.requestMicrophone()
        refreshCapability()
    }

    func requestSystemAudio() {
        _ = Permissions.requestSystemAudio()
        refreshCapability()
    }

    // MARK: - Preference reactions

    private func preferencesChanged(_ key: String) {
        // `Preferences` is a plain store, so views that read it directly have no reason
        // to re-render on their own. Republishing here keeps every such view honest -
        // without it a control bound straight to a preference updates the stored value
        // but looks dead on screen.
        objectWillChange.send()

        switch key {
        case Preferences.Keys.detectionEnabled,
            Preferences.Keys.neverAskApps,
            Preferences.Keys.extraDenylist,
            Preferences.Keys.denylistExceptions,
            Preferences.Keys.endGrace,
            Preferences.Keys.detectionDebounce:
            if preferences.detectionEnabled {
                detector.updatePolicy(
                    DetectionPolicy(preferences: preferences),
                    debounceSeconds: preferences.detectionDebounceSeconds,
                    graceSeconds: preferences.endGracePeriodSeconds)
                detector.start()
            } else {
                detector.stop()
            }
        case Preferences.Keys.calendarTitling:
            if preferences.calendarEnabled {
                Task {
                    if await !calendarProvider.isAuthorized {
                        _ = await calendarProvider.requestAccess()
                    }
                    await MainActor.run { self.startCalendarAwareness() }
                }
            } else {
                stopCalendarAwareness()
            }
        case Preferences.Keys.calendarLookAhead,
            Preferences.Keys.excludedCalendars,
            Preferences.Keys.hideSoloEvents,
            Preferences.Keys.hideDeclined:
            Task {
                await calendarAwareness.updateFilter(UpcomingMeetingFilter(preferences: preferences))
                await calendarAwareness.refresh()
            }
        case Preferences.Keys.spotlight:
            spotlight.enabled = preferences.spotlightIndexingEnabled
            if preferences.spotlightIndexingEnabled {
                Task.detached(priority: .utility) { [store, spotlight] in
                    for meeting in (try? store.allMeetings()) ?? [] {
                        if let bundle = try? store.bundle(meetingId: meeting.id) { spotlight.index(bundle) }
                    }
                }
            } else {
                spotlight.removeAll()
            }
        case Preferences.Keys.engineID:
            refreshModelState()
        case Preferences.Keys.launchAtLogin:
            LoginItem.setEnabled(preferences.launchAtLogin)
        case Preferences.Keys.summaryBaseURL, Preferences.Keys.summaryModel:
            coordinator.drainQueues()
        default:
            break
        }
    }
}

enum Clipboard {
    static func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

import AppKit

// MARK: - Calendar awareness (v2)

extension AppEnvironment {

    func startCalendarAwareness() {
        Task {
            await calendarAwareness.setHandlers(
                onChange: { [weak self] meetings in
                    Task { @MainActor in
                        guard let self else { return }
                        self.upcomingMeetings = meetings
                        self.calendarIsStale = await self.calendarAwareness.isStale()
                    }
                },
                onImminent: { [weak self] meeting in
                    Task { @MainActor in self?.announceImminent(meeting) }
                })
            await calendarAwareness.updateFilter(UpcomingMeetingFilter(preferences: preferences))
            await calendarAwareness.start()
        }
    }

    func stopCalendarAwareness() {
        Task {
            await calendarAwareness.stop()
            await MainActor.run { self.upcomingMeetings = [] }
        }
    }

    func refreshCalendar() {
        Task { await calendarAwareness.refresh() }
    }

    /// FR-65: the pre-meeting offer, which arrives while the user still has attention
    /// to spare rather than during the first ten seconds of the call.
    private func announceImminent(_ meeting: UpcomingMeeting) {
        guard preferences.preMeetingPromptEnabled, canRecord, !coordinator.isRecording else { return }
        guard arm?.meeting.id != meeting.id else { return }
        notifications.postMeetingStartingSoon(
            title: meeting.title,
            relative: meeting.relativeLabel(),
            meetingID: meeting.id,
            canJoin: meeting.link != nil)
    }

    // MARK: - Arming

    /// FR-64: one deliberate action that opens the call and arms the capture.
    ///
    /// Arming never starts a recording on its own. If a meeting app already holds the
    /// microphone the capture starts immediately against that process; otherwise the
    /// arm waits, and nothing at all is captured until a real process opens the mic.
    func armAndJoin(_ meeting: UpcomingMeeting, openLink: Bool) {
        guard canRecord else {
            errorMessage =
                preferences.hasAcknowledgedConsentDisclosure
                ? "Meetingly can't record: neither Microphone nor System Audio Recording is available."
                : "Please finish setup first - Meetingly needs you to acknowledge the recording disclosure."
            return
        }

        if openLink, let link = meeting.link {
            NSWorkspace.shared.open(link.url)
        } else if openLink {
            // No conferencing link resolved, so the honest fallback is the invite
            // itself rather than pretending there is something to join.
            if let url = CalendarDeepLink.openEvent(identifier: meeting.id) {
                NSWorkspace.shared.open(url)
            }
        }

        let newArm = MeetingArm.make(meeting: meeting)
        arm = newArm
        Task { await calendarAwareness.markAnnounced(meeting.id) }

        // Resolve synchronously: if the user is already in the call, waiting for the
        // next detection tick would leave the meeting unrecorded meanwhile.
        let outcome = ArmResolver.resolve(
            inputUsers: AudioProcesses.usingInput(),
            policy: DetectionPolicy(preferences: preferences),
            canRecord: canRecord)

        switch outcome {
        case .startNow(let bundleID, let processObjectID):
            startArmedRecording(bundleID: bundleID, processObjectID: processObjectID)
        case .waitForMicrophone:
            statusMessage =
                newArm.isPending()
                ? "Armed \"\(meeting.title)\". Meetingly starts watching shortly before it begins."
                : "Armed \"\(meeting.title)\". Recording starts when the call does."
        case .cannotRecord:
            arm = nil
            errorMessage = "Meetingly can't record right now."
        }
    }

    func cancelArm() {
        arm = nil
        statusMessage = nil
    }

    /// Starts a recording that a calendar arm is responsible for, so the meeting is
    /// titled and attributed from the calendar rather than from the app bundle.
    func startArmedRecording(bundleID: String, processObjectID: UInt32) {
        guard let armed = arm else { return }
        dismissDetection()

        let target = CaptureTarget(
            processObjectID: processObjectID,
            bundleID: bundleID,
            appName: DetectionPolicy.displayName(for: bundleID))
        detector.adopt(bundleID: bundleID)

        do {
            let meeting = try coordinator.startRecording(
                .init(
                    target: target,
                    title: armed.meeting.title,
                    calendarEventID: armed.meeting.id,
                    attendees: armed.meeting.attendeeNames))
            activeMeeting = meeting
            captureState = .recording
            warnings = coordinator.currentWarnings
            NotesPanelController.shared.show()
            if preferences.courtesyNoticeEnabled {
                Clipboard.copy(preferences.courtesyNoticeText)
            }
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "Recording could not start."
        }
        arm = nil
    }

    /// Opens a meeting's conferencing link without recording, for the case where the
    /// user wants to join but not capture.
    func joinWithoutRecording(_ meeting: UpcomingMeeting) {
        if let link = meeting.link {
            NSWorkspace.shared.open(link.url)
        } else if let url = CalendarDeepLink.openEvent(identifier: meeting.id) {
            NSWorkspace.shared.open(url)
        }
    }
}
