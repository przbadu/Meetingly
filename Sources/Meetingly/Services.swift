import AppKit
import CoreSpotlight
import EventKit
import Foundation
import MeetinglyCore
import ServiceManagement
import UserNotifications

// MARK: - Engines

enum EngineFactory {
    /// PRD 10.3: on macOS 26 and later SpeechAnalyzer is available without an
    /// app-managed download, but Parakeet stays the default because it is what the
    /// accuracy and speed targets are measured against.
    static func make(engineID: String) async -> any TranscriptionEngine {
        if engineID == TranscriptionEngineID.speechAnalyzer.rawValue, #available(macOS 26.0, *) {
            return SpeechAnalyzerEngine()
        }
        return ParakeetEngine()
    }

    static var availableEngines: [TranscriptionEngineID] {
        if #available(macOS 26.0, *) { return TranscriptionEngineID.allCases }
        return [.parakeet]
    }
}

// MARK: - Spotlight (FR-42)

/// Indexes meetings so they surface in system-wide Spotlight and deep-link back into
/// the app. The index is on-device only, and entries are removed the moment a meeting
/// is deleted or the setting is turned off.
final class SpotlightIndexer: @unchecked Sendable {
    static let domain = "com.meetingly.meetings"
    var enabled: Bool

    init(enabled: Bool) {
        self.enabled = enabled
    }

    func index(_ bundle: MeetingBundle) {
        guard enabled else { return }
        let attributes = CSSearchableItemAttributeSet(contentType: .content)
        attributes.title = bundle.meeting.title
        attributes.contentCreationDate = bundle.meeting.startedAt

        var description = ""
        if let payload = bundle.summary?.payload {
            description = payload.overview
            if !payload.keyPoints.isEmpty {
                description += "\n" + payload.keyPoints.joined(separator: "\n")
            }
        }
        if description.isEmpty {
            description = bundle.segments.prefix(20).map(\.text).joined(separator: " ")
        }
        // A transcript excerpt keeps the index useful without copying whole meetings
        // into the system index.
        attributes.contentDescription = String(description.prefix(4_000))
        attributes.keywords = bundle.notes.map(\.text)

        let item = CSSearchableItem(
            uniqueIdentifier: bundle.meeting.id,
            domainIdentifier: Self.domain,
            attributeSet: attributes)
        CSSearchableIndex.default().indexSearchableItems([item]) { error in
            if let error { Log.error(.storage, "spotlight index failed: \(error.localizedDescription)") }
        }
    }

    func remove(meetingID: String) {
        CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: [meetingID])
    }

    func removeAll() {
        CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [Self.domain])
    }
}

// MARK: - Notifications

/// FR-2, FR-33: the record prompt and the summary-ready alert. Everything here is
/// optional - denying notifications costs no functionality (PRD 11.1).
final class NotificationCenterService: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    enum Action {
        static let record = "MEETINGLY_RECORD"
        static let dismiss = "MEETINGLY_DISMISS"
        static let category = "MEETINGLY_DETECTED"
        /// The pre-meeting offer, which is a different decision from the mid-call one:
        /// it can open the call as well as record it.
        static let joinAndRecord = "MEETINGLY_JOIN_RECORD"
        static let recordOnly = "MEETINGLY_RECORD_ONLY"
        static let upcomingCategory = "MEETINGLY_UPCOMING"
    }

    /// Called when the user accepts a pre-meeting offer. The bool is whether they also
    /// want the conferencing link opened.
    var onJoinUpcoming: ((String, Bool) -> Void)?

    /// Set by the app delegate so notification taps reach the UI.
    var onRecordTapped: ((String) -> Void)?
    var onOpenMeeting: ((String) -> Void)?

    private var isAuthorized = false

    override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
        registerCategories()
        refreshAuthorization()
    }

    private func registerCategories() {
        let record = UNNotificationAction(
            identifier: Action.record, title: "Record", options: [.foreground])
        let dismiss = UNNotificationAction(
            identifier: Action.dismiss, title: "Dismiss", options: [])
        let category = UNNotificationCategory(
            identifier: Action.category,
            actions: [record, dismiss],
            intentIdentifiers: [],
            options: [])

        let joinAndRecord = UNNotificationAction(
            identifier: Action.joinAndRecord, title: "Join and Record", options: [.foreground])
        let recordOnly = UNNotificationAction(
            identifier: Action.recordOnly, title: "Record only", options: [.foreground])
        let upcoming = UNNotificationCategory(
            identifier: Action.upcomingCategory,
            actions: [joinAndRecord, recordOnly, dismiss],
            intentIdentifiers: [],
            options: [])

        UNUserNotificationCenter.current().setNotificationCategories([category, upcoming])
    }

    func refreshAuthorization() {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            self?.isAuthorized = settings.authorizationStatus == .authorized
        }
    }

    @discardableResult
    func requestAuthorization() async -> Bool {
        let granted =
            (try? await UNUserNotificationCenter.current().requestAuthorization(options: [
                .alert, .sound,
            ])) ?? false
        isAuthorized = granted
        return granted
    }

    private func post(
        identifier: String, title: String, body: String, category: String? = nil,
        userInfo: [String: Any] = [:]
    ) {
        guard isAuthorized else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.userInfo = userInfo
        if let category { content.categoryIdentifier = category }
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    func postMeetingDetected(appName: String, detectionID: String) {
        post(
            identifier: "detected-\(detectionID)",
            title: "Meeting detected in \(appName)",
            body: "Record it?",
            category: Action.category,
            userInfo: ["detectionID": detectionID])
    }

    func withdrawMeetingDetected(detectionID: String) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(
            withIdentifiers: ["detected-\(detectionID)"])
    }

    func postSummaryReady(meetingID: String, title: String) {
        post(
            identifier: "summary-\(meetingID)",
            title: "Summary ready",
            body: title,
            userInfo: ["meetingID": meetingID])
    }

    func postTranscriptReady(meetingID: String, title: String) {
        post(
            identifier: "transcript-\(meetingID)",
            title: "Meeting saved",
            body: title,
            userInfo: ["meetingID": meetingID])
    }

    /// FR-65: the offer that arrives before the microphone goes live.
    func postMeetingStartingSoon(title: String, relative: String, meetingID: String, canJoin: Bool) {
        post(
            identifier: "upcoming-\(meetingID)",
            title: "\(title) starts \(relative.lowercased())",
            body: canJoin ? "Join and record it?" : "Record it?",
            category: Action.upcomingCategory,
            userInfo: ["upcomingMeetingID": meetingID, "canJoin": canJoin])
    }

    func withdrawUpcoming(meetingID: String) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(
            withIdentifiers: ["upcoming-\(meetingID)"])
    }

    func postRecordingStopped(reason: String) {
        post(identifier: "stopped-\(UUID().uuidString)", title: "Recording stopped", body: reason)
    }

    func postRecovered(count: Int) {
        post(
            identifier: "recovered-\(UUID().uuidString)",
            title: "Recovered \(count) recording\(count == 1 ? "" : "s")",
            body: "Meetingly reassembled audio that was interrupted last time.")
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let info = response.notification.request.content.userInfo
        switch response.actionIdentifier {
        case Action.record:
            if let detectionID = info["detectionID"] as? String { onRecordTapped?(detectionID) }
        case Action.joinAndRecord:
            if let id = info["upcomingMeetingID"] as? String { onJoinUpcoming?(id, true) }
        case Action.recordOnly:
            if let id = info["upcomingMeetingID"] as? String { onJoinUpcoming?(id, false) }
        case Action.dismiss:
            break
        default:
            if let meetingID = info["meetingID"] as? String { onOpenMeeting?(meetingID) }
            if let detectionID = info["detectionID"] as? String { onRecordTapped?(detectionID) }
            if let id = info["upcomingMeetingID"] as? String {
                onJoinUpcoming?(id, info["canJoin"] as? Bool ?? false)
            }
        }
    }
}

// MARK: - Calendar (FR-8)

/// EventKit is metadata only, and fully optional (PRD 10.2). Calendar data never leaves
/// the device and never gates recording.
final class CalendarService: @unchecked Sendable {
    struct Match: Sendable, Equatable {
        var title: String
        var identifier: String
        var attendees: [String]
    }

    private let store = EKEventStore()

    var authorizationStatus: EKAuthorizationStatus {
        EKEventStore.authorizationStatus(for: .event)
    }

    var isAuthorized: Bool {
        authorizationStatus == .fullAccess
    }

    @discardableResult
    func requestAccess() async -> Bool {
        (try? await store.requestFullAccessToEvents()) ?? false
    }

    /// The calendar event overlapping now, used to title the meeting.
    func currentEvent(at date: Date = Date()) -> Match? {
        guard isAuthorized else { return nil }
        let predicate = store.predicateForEvents(
            withStart: date.addingTimeInterval(-15 * 60),
            end: date.addingTimeInterval(15 * 60),
            calendars: nil)
        let events = store.events(matching: predicate)
            .filter { !$0.isAllDay }
            .filter { $0.startDate <= date.addingTimeInterval(10 * 60) && $0.endDate >= date }
            .sorted { abs($0.startDate.timeIntervalSince(date)) < abs($1.startDate.timeIntervalSince(date)) }

        guard let event = events.first, let title = event.title, !title.isEmpty else { return nil }
        let attendees = (event.attendees ?? []).compactMap { $0.name }
        return Match(
            title: title,
            identifier: event.eventIdentifier ?? "",
            attendees: attendees)
    }
}

// MARK: - Login item (FR-47)

enum LoginItem {
    static func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            } else {
                if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            }
        } catch {
            Log.error(.app, "login item change failed: \(error.localizedDescription)")
        }
    }

    /// The toggle state stays in sync with System Settings > Login Items.
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }
}

// MARK: - System Settings deep links

enum SystemSettings {
    static func open(_ kind: PermissionKind) {
        guard let url = kind.settingsURL else { return }
        NSWorkspace.shared.open(url)
    }

    static func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
