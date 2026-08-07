import AVFoundation
import CoreAudio
import Foundation

/// Meetingly's permission posture is minimal by design (PRD Section 11): two permissions
/// for the core job, two optional ones for convenience, and nothing else. The app never
/// requests Screen Recording, Accessibility, Input Monitoring, Contacts, Location, or
/// Full Disk Access.
public enum PermissionKind: String, CaseIterable, Sendable {
    case microphone
    case systemAudio
    case notifications
    case calendar

    public var title: String {
        switch self {
        case .microphone: return "Microphone"
        case .systemAudio: return "System Audio Recording"
        case .notifications: return "Notifications"
        case .calendar: return "Calendars"
        }
    }

    public var isCore: Bool {
        switch self {
        case .microphone, .systemAudio: return true
        case .notifications, .calendar: return false
        }
    }

    /// The plain-language rationale shown immediately before the system prompt (FR-51).
    public var rationale: String {
        switch self {
        case .microphone:
            return "Meetingly records your side of the conversation from your microphone. Your voice becomes the \"You\" channel of the transcript, and the audio never leaves this Mac."
        case .systemAudio:
            return "To hear the other participants, Meetingly captures the audio the meeting app is playing. It taps only that one app - not your whole system - so music and notification sounds stay out of your recordings. This is why Meetingly needs no bot in the call and no Screen Recording access."
        case .notifications:
            return "Meetingly posts a notification when it notices a meeting starting, so you can start recording with one click, and another when a summary is ready. You can always start recording from the menu bar instead."
        case .calendar:
            return "With calendar access, Meetingly shows your upcoming meetings, lets you start one with a single click, and titles the recording after the event. It reads events only on this Mac and adds no network request of its own - if you have a Google or Exchange account in System Settings, macOS is already syncing it either way. To find a join link it also reads the event's URL, location, and notes; those are used to extract the link and are never stored, logged, indexed, or sent to a summarization provider."
        }
    }

    /// What the app does when the permission is denied (PRD 11.1) - a product
    /// requirement, not an error state.
    public var degradation: String {
        switch self {
        case .microphone:
            return "Meetingly still records the other participants, but your own voice will be missing from the transcript."
        case .systemAudio:
            return "Meetingly still records your microphone, but the other participants will be missing and You/Others attribution is unavailable."
        case .notifications:
            return "Meetingly won't nudge you when a meeting starts. The menu bar still shows everything, and recording still works."
        case .calendar:
            return "There is no upcoming list and no one-click start. Detection still works, and meetings are titled from the app and time instead, like \"Zoom - Aug 7, 10:02\"."
        }
    }

    /// The System Settings pane the recovery button deep-links to.
    public var settingsURL: URL? {
        switch self {
        case .microphone:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        case .systemAudio:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")
        case .notifications:
            return URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
        case .calendar:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")
        }
    }
}

public enum PermissionStatus: String, Sendable, Equatable {
    case notDetermined
    case granted
    case denied
    case unknown
}

public enum Permissions {
    public static func microphoneStatus() -> PermissionStatus {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        case .notDetermined: return .notDetermined
        @unknown default: return .unknown
        }
    }

    public static func requestMicrophone() async -> PermissionStatus {
        if microphoneStatus() != .notDetermined { return microphoneStatus() }
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        return granted ? .granted : .denied
    }

    /// There is no query API for the audio-capture consent behind process taps, so the
    /// status is probed by attempting to create a tap and immediately destroying it.
    /// The first probe is what surfaces the system prompt.
    public static func systemAudioStatus() -> PermissionStatus {
        var tapID = AudioObjectID(kAudioObjectUnknown)
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.muteBehavior = .unmuted
        description.isPrivate = true
        description.name = "Meetingly Permission Probe"

        let status = AudioHardwareCreateProcessTap(description, &tapID)
        if status == noErr, tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            return .granted
        }
        return .denied
    }

    /// Triggers the one-time system prompt for the audio-capture consent.
    @discardableResult
    public static func requestSystemAudio() -> PermissionStatus {
        systemAudioStatus()
    }

    /// True when the OS is new enough for the process-tap APIs and their consent flow (FR-52).
    public static var meetsSystemRequirements: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 14, minorVersion: 4, patchVersion: 0))
    }

    public static var isAppleSilicon: Bool {
        #if arch(arm64)
            return true
        #else
            return false
        #endif
    }

    public static var systemRequirementsMessage: String {
        "Meetingly needs macOS 14.4 or later on an Apple Silicon Mac. The system-audio capture it relies on isn't available on this configuration."
    }
}

/// A snapshot of what the app can currently do, which drives the degraded-mode banners.
public struct CaptureCapability: Sendable, Equatable {
    public var microphone: PermissionStatus
    public var systemAudio: PermissionStatus

    public init(microphone: PermissionStatus, systemAudio: PermissionStatus) {
        self.microphone = microphone
        self.systemAudio = systemAudio
    }

    public static func current() -> CaptureCapability {
        CaptureCapability(
            microphone: Permissions.microphoneStatus(),
            systemAudio: Permissions.systemAudioStatus())
    }

    public var canRecord: Bool {
        microphone == .granted || systemAudio == .granted
    }

    public var mode: CaptureMode {
        switch (microphone == .granted, systemAudio == .granted) {
        case (true, true): return .full
        case (true, false): return .micOnly
        case (false, true): return .systemOnly
        case (false, false): return .none
        }
    }

    /// The banner text for a degraded session, or nil when everything is available.
    public var banner: String? {
        switch mode {
        case .full: return nil
        case .micOnly:
            return "Your side is being recorded, but the other participants aren't - System Audio Recording is off."
        case .systemOnly:
            return "The other participants are being recorded, but your side isn't - Microphone access is off."
        case .none:
            return "Meetingly can't record: both Microphone and System Audio Recording are off."
        }
    }
}
