import AppKit
import Combine
import CoreSpotlight
import KeyboardShortcuts
import MeetinglyCore
import SwiftUI

extension KeyboardShortcuts.Name {
    /// FR-48: user-assignable, works while any app is frontmost, and needs no
    /// Accessibility or Input Monitoring permission.
    static let toggleRecording = Self("toggleRecording", default: .init(.r, modifiers: [.command, .shift]))
    static let addHighlight = Self("addHighlight", default: .init(.h, modifiers: [.command, .shift]))
}

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: StatusItemController!
    private var cancellables: Set<AnyCancellable> = []
    private let environment = AppEnvironment.shared

    nonisolated static func main() {
        // The headless harness runs the real pipeline without ever showing UI.
        if CommandLine.arguments.contains("--calendar-probe") {
            let semaphore = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var code: Int32 = 1
            Task.detached {
                code = await CalendarProbe.run(
                    requestAccess: CommandLine.arguments.contains("--request"))
                semaphore.signal()
            }
            semaphore.wait()
            exit(code)
        }

        if let options = SelfTest.parse(Array(CommandLine.arguments.dropFirst())) {
            let semaphore = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var code: Int32 = 1
            Task.detached {
                code = await SelfTest.run(options)
                semaphore.signal()
            }
            semaphore.wait()
            exit(code)
        }

        let application = NSApplication.shared
        let delegate = MainActor.assumeIsolated { AppDelegate() }
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        _ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // FR-52: fail with a clear requirements message rather than obscurely.
        guard Permissions.meetsSystemRequirements, Permissions.isAppleSilicon else {
            presentRequirementsAlert()
            return
        }

        statusItem = StatusItemController(environment: environment)
        environment.start()

        environment.notifications.onRecordTapped = { [weak self] _ in
            Task { @MainActor in self?.environment.startRecording() }
        }
        environment.notifications.onOpenMeeting = { meetingID in
            Task { @MainActor in LibraryWindowController.shared.show(selecting: meetingID) }
        }
        environment.notifications.onJoinUpcoming = { [weak self] meetingID, openLink in
            Task { @MainActor in
                guard let self,
                    let meeting = self.environment.upcomingMeetings.first(where: { $0.id == meetingID })
                else { return }
                self.environment.armAndJoin(meeting, openLink: openLink)
            }
        }

        KeyboardShortcuts.onKeyUp(for: .toggleRecording) { [weak self] in
            Task { @MainActor in self?.environment.toggleRecording() }
        }
        KeyboardShortcuts.onKeyUp(for: .addHighlight) { [weak self] in
            Task { @MainActor in self?.environment.addHighlight() }
        }

        // FR-51: onboarding on first run.
        if !environment.preferences.hasCompletedOnboarding {
            OnboardingWindowController.shared.show()
        }

        observeSleepWake()
        UpdateService.shared.checkOnLaunch()
        Log.info(.app, "Meetingly launched")
    }

    func applicationWillTerminate(_ notification: Notification) {
        environment.shutdown()
    }

    /// FR-50: no Dock icon unless a window is open.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        LibraryWindowController.shared.show()
        return true
    }

    /// FR-42: Spotlight results deep-link into the app.
    func application(_ application: NSApplication, continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool
    {
        guard userActivity.activityType == CSSearchableItemActionType,
            let meetingID = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String
        else { return false }
        LibraryWindowController.shared.show(selecting: meetingID)
        return true
    }

    // MARK: - Sleep / wake (FR-15)

    private func observeSleepWake() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.environment.coordinator.isRecording else { return }
            // Finalize the current chunk so nothing captured before sleep is lost.
            self.environment.coordinator.pause(reason: .sleep)
            Log.info(.app, "system sleeping; capture paused")
        }
        center.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.environment.captureState == .paused else { return }
            self.promptToResumeAfterWake()
        }
    }

    private func promptToResumeAfterWake() {
        // If the meeting app still holds the mic, the meeting is still live.
        let stillActive = environment.coordinator.currentMeeting?.sourceApp.map { bundleID in
            AudioProcesses.usingInput().contains { $0.bundleID == bundleID }
        } ?? false

        if stillActive {
            let alert = NSAlert()
            alert.messageText = "Resume recording?"
            alert.informativeText =
                "Your Mac was asleep. The meeting still looks active - Meetingly can continue recording into the same meeting, and the gap will be marked on the timeline."
            alert.addButton(withTitle: "Resume")
            alert.addButton(withTitle: "Stop and process")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                try? environment.coordinator.resume()
            } else {
                environment.stopRecording(reason: "Recording ended while your Mac was asleep")
            }
        } else {
            // The meeting ended during sleep: close the recording and process it.
            environment.stopRecording(reason: "The meeting ended while your Mac was asleep")
        }
    }

    private func presentRequirementsAlert() {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Meetingly can't run on this Mac"
        alert.informativeText = Permissions.systemRequirementsMessage
        alert.addButton(withTitle: "Quit")
        alert.runModal()
        NSApp.terminate(nil)
    }
}
