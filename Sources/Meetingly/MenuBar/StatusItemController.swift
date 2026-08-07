import AppKit
import Combine
import KeyboardShortcuts
import MeetinglyCore
import SwiftUI

/// FR-13, FR-50: Meetingly lives in an `NSStatusItem`. The icon reflects state
/// unmistakably, and while recording it shows an elapsed timer so the user can never be
/// recording without a persistent on-screen signal (Section 12).
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let environment: AppEnvironment
    private var cancellables: Set<AnyCancellable> = []
    private var blinkTimer: Timer?
    private var blinkOn = true

    init(environment: AppEnvironment) {
        self.environment = environment
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        statusItem.button?.imagePosition = .imageLeading
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        environment.$captureState
            .combineLatest(environment.$elapsedMS, environment.$pendingDetection)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _ in self?.refresh() }
            .store(in: &cancellables)

        environment.$upcomingMeetings
            .combineLatest(environment.$arm)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in self?.refresh() }
            .store(in: &cancellables)

        refresh()
    }

    // MARK: - Appearance

    private func refresh() {
        guard let button = statusItem.button else { return }

        switch environment.captureState {
        case .recording:
            button.image = symbol("record.circle.fill", accessibility: "Recording")
            button.contentTintColor = .systemRed
            button.title = " \(TimeFormat.clock(environment.elapsedMS))"
            startBlinking()
        case .paused:
            button.image = symbol("pause.circle.fill", accessibility: "Recording paused")
            button.contentTintColor = .systemOrange
            button.title = " \(TimeFormat.clock(environment.elapsedMS))"
            stopBlinking()
        case .starting, .stopping:
            button.image = symbol("circle.dotted", accessibility: "Starting")
            button.contentTintColor = nil
            button.title = ""
            stopBlinking()
        case .idle:
            if environment.summarizingMeetingID != nil {
                button.image = symbol("sparkles", accessibility: "Summarizing")
                button.contentTintColor = .controlAccentColor
            } else if environment.pendingDetection != nil {
                button.image = symbol("dot.radiowaves.left.and.right", accessibility: "Meeting detected")
                button.contentTintColor = .controlAccentColor
            } else {
                button.image = symbol("waveform", accessibility: "Meetingly")
                button.contentTintColor = nil
            }
            button.title = ""
            stopBlinking()
        }
    }

    private func symbol(_ name: String, accessibility: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: accessibility)
        image?.isTemplate = environment.captureState != .recording
        return image
    }

    /// A slow pulse while recording. The icon never disappears entirely - the recording
    /// state must remain visible at all times.
    private func startBlinking() {
        guard blinkTimer == nil else { return }
        blinkTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let button = self.statusItem.button else { return }
                self.blinkOn.toggle()
                button.contentTintColor = self.blinkOn ? .systemRed : .systemRed.withAlphaComponent(0.55)
            }
        }
    }

    private func stopBlinking() {
        blinkTimer?.invalidate()
        blinkTimer = nil
        blinkOn = true
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        environment.refreshCapability()

        if let detection = environment.pendingDetection {
            // FR-3: the menu bar keeps offering the recording for the rest of the meeting.
            let header = NSMenuItem(
                title: "\(detection.appName) is using your microphone", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(
                item("Record this meeting", #selector(startFromDetection), key: "r"))
            menu.addItem(item("Dismiss", #selector(dismissDetection), key: ""))
            menu.addItem(.separator())
        }

        switch environment.captureState {
        case .recording, .paused:
            let meeting = environment.activeMeeting
            let header = NSMenuItem(
                title: meeting?.title ?? "Recording", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            let elapsed = NSMenuItem(
                title:
                    "\(environment.captureState == .paused ? "Paused" : "Recording") · \(TimeFormat.clock(environment.elapsedMS))",
                action: nil, keyEquivalent: "")
            elapsed.isEnabled = false
            menu.addItem(elapsed)

            for warning in environment.warnings {
                let item = NSMenuItem(title: "⚠︎ \(warning)", action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
            menu.addItem(.separator())

            menu.addItem(item("Stop Recording", #selector(stopRecording), key: "s"))
            menu.addItem(
                item(
                    environment.captureState == .paused ? "Resume" : "Pause",
                    #selector(togglePause), key: "p"))
            menu.addItem(item("Add Highlight", #selector(addHighlight), key: "h"))
            menu.addItem(item("Show Notes Panel", #selector(showPanel), key: "n"))
            menu.addItem(.separator())
            menu.addItem(item("Discard Recording…", #selector(discardRecording), key: ""))

        case .idle, .starting, .stopping:
            let start = item("Start Recording", #selector(startRecording), key: "r")
            start.isEnabled = environment.canRecord && environment.captureState == .idle
            menu.addItem(start)

            if !environment.preferences.hasAcknowledgedConsentDisclosure {
                let notice = NSMenuItem(
                    title: "Finish setup to enable recording", action: #selector(openOnboarding),
                    keyEquivalent: "")
                notice.target = self
                menu.addItem(notice)
            } else if let banner = environment.capability.banner {
                let notice = NSMenuItem(title: "⚠︎ \(banner)", action: nil, keyEquivalent: "")
                notice.isEnabled = false
                menu.addItem(notice)
                menu.addItem(item("Open Privacy Settings…", #selector(openPrivacySettings), key: ""))
            }
        }

        if environment.modelState == .missing {
            menu.addItem(.separator())
            let notice = NSMenuItem(
                title: "Transcription model not downloaded", action: nil, keyEquivalent: "")
            notice.isEnabled = false
            menu.addItem(notice)
            menu.addItem(item("Download Model…", #selector(openSettings), key: ""))
        } else if environment.modelState == .downloading {
            let notice = NSMenuItem(
                title: "Downloading model… \(Int(environment.modelProgress * 100))%", action: nil,
                keyEquivalent: "")
            notice.isEnabled = false
            menu.addItem(notice)
        }

        if let summarizing = environment.summarizingMeetingID, let progress = environment.summaryProgress {
            _ = summarizing
            let notice = NSMenuItem(title: progress.label, action: nil, keyEquivalent: "")
            notice.isEnabled = false
            menu.addItem(notice)
        }

        addUpcomingSection(to: menu)

        menu.addItem(.separator())
        menu.addItem(item("Meeting Library…", #selector(openLibrary), key: "l"))

        // Recent meetings for one-click access.
        let recent = environment.meetings.prefix(5)
        if !recent.isEmpty {
            let submenu = NSMenu()
            for meeting in recent {
                let entry = NSMenuItem(
                    title: meeting.title, action: #selector(openRecent(_:)), keyEquivalent: "")
                entry.target = self
                entry.representedObject = meeting.id
                submenu.addItem(entry)
            }
            let recentItem = NSMenuItem(title: "Recent Meetings", action: nil, keyEquivalent: "")
            menu.addItem(recentItem)
            menu.setSubmenu(submenu, for: recentItem)
        }

        menu.addItem(item("Settings…", #selector(openSettings), key: ","))
        if UpdateService.shared.isConfigured {
            menu.addItem(item("Check for Updates…", #selector(checkForUpdates), key: ""))
        }
        menu.addItem(.separator())
        menu.addItem(item("Quit Meetingly", #selector(quit), key: "q"))
    }

    /// FR-60: a short list of what is coming up, so the app is something you open on
    /// purpose rather than only something that interrupts.
    private func addUpcomingSection(to menu: NSMenu) {
        guard environment.preferences.calendarEnabled else { return }

        menu.addItem(.separator())

        // A pending arm is still an arm: it is shown, and cancellable, even though it
        // is not yet listening for the microphone.
        if let arm = environment.arm, arm.isLive() || arm.isPending() {
            let header = NSMenuItem(
                title: "Armed: \(arm.meeting.title)", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            let waiting = NSMenuItem(
                title: arm.isPending()
                    ? "Starts recording from \(arm.meeting.relativeLabel())"
                    : "Recording starts when the call does",
                action: nil, keyEquivalent: "")
            waiting.isEnabled = false
            menu.addItem(waiting)
            menu.addItem(item("Cancel", #selector(cancelArm), key: ""))
            return
        }

        let meetings = environment.upcomingMeetings
        let header = NSMenuItem(
            title: environment.calendarIsStale ? "Upcoming (may be out of date)" : "Upcoming",
            action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        guard !meetings.isEmpty else {
            let empty = NSMenuItem(
                title: environment.calendarProvider.authorizationStatus == .fullAccess
                    ? "Nothing scheduled"
                    : "Calendar access is off",
                action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            if environment.calendarProvider.authorizationStatus != .fullAccess {
                menu.addItem(item("Turn on calendar…", #selector(openCalendarSettings), key: ""))
            }
            return
        }

        for meeting in meetings.prefix(5) {
            let entry = NSMenuItem(
                title: "\(meeting.title) · \(meeting.relativeLabel())",
                action: #selector(armMeeting(_:)),
                keyEquivalent: "")
            entry.target = self
            entry.representedObject = meeting.id

            // The submenu carries the two distinct intents: join the call and record
            // it, or record without opening anything - which is what the user wants
            // when they are already in the meeting.
            let submenu = NSMenu()
            let joinTitle = meeting.link == nil ? "Open Invite and Record" : "Join and Record"
            let join = NSMenuItem(title: joinTitle, action: #selector(armMeeting(_:)), keyEquivalent: "")
            join.target = self
            join.representedObject = meeting.id
            submenu.addItem(join)

            let recordOnly = NSMenuItem(
                title: "Record only", action: #selector(armMeetingWithoutJoining(_:)), keyEquivalent: "")
            recordOnly.target = self
            recordOnly.representedObject = meeting.id
            submenu.addItem(recordOnly)

            if meeting.link != nil {
                let openOnly = NSMenuItem(
                    title: "Open without recording", action: #selector(openMeetingLink(_:)),
                    keyEquivalent: "")
                openOnly.target = self
                openOnly.representedObject = meeting.id
                submenu.addItem(openOnly)
            }

            if let link = meeting.link, !link.source.isHighConfidence {
                submenu.addItem(.separator())
                let note = NSMenuItem(
                    title: "Link found in the invite text", action: nil, keyEquivalent: "")
                note.isEnabled = false
                submenu.addItem(note)
            } else if meeting.link == nil, meeting.looksLikeCallWithoutLink {
                submenu.addItem(.separator())
                let note = NSMenuItem(
                    title: "No join link found in this invite", action: nil, keyEquivalent: "")
                note.isEnabled = false
                submenu.addItem(note)
            }

            menu.addItem(entry)
            menu.setSubmenu(submenu, for: entry)
        }
    }

    private func item(_ title: String, _ action: Selector, key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    // MARK: - Actions

    @objc private func startRecording() { environment.startRecording() }
    @objc private func startFromDetection() {
        environment.startRecording(from: environment.pendingDetection)
    }
    @objc private func dismissDetection() { environment.dismissDetection() }
    @objc private func stopRecording() { environment.stopRecording() }
    @objc private func togglePause() { environment.togglePauseResume() }
    @objc private func addHighlight() { environment.addHighlight() }
    @objc private func showPanel() { NotesPanelController.shared.show() }
    @objc private func openLibrary() { LibraryWindowController.shared.show() }
    @objc private func openSettings() { SettingsWindowController.shared.show() }
    @objc private func openOnboarding() { OnboardingWindowController.shared.show() }
    @objc private func armMeeting(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
            let meeting = environment.upcomingMeetings.first(where: { $0.id == id })
        else { return }
        environment.armAndJoin(meeting, openLink: true)
    }

    @objc private func armMeetingWithoutJoining(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
            let meeting = environment.upcomingMeetings.first(where: { $0.id == id })
        else { return }
        environment.armAndJoin(meeting, openLink: false)
    }

    @objc private func openMeetingLink(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
            let meeting = environment.upcomingMeetings.first(where: { $0.id == id })
        else { return }
        environment.joinWithoutRecording(meeting)
    }

    @objc private func cancelArm() { environment.cancelArm() }
    @objc private func openCalendarSettings() {
        SettingsWindowController.shared.show(tab: .detection)
    }

    @objc private func checkForUpdates() {
        Task { await UpdateService.shared.check(userInitiated: true) }
    }
    @objc private func openPrivacySettings() {
        SystemSettings.open(
            environment.capability.microphone == .granted ? .systemAudio : .microphone)
    }
    @objc private func openRecent(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        LibraryWindowController.shared.show(selecting: id)
    }

    @objc private func discardRecording() {
        let alert = NSAlert()
        alert.messageText = "Discard this recording?"
        alert.informativeText =
            "The audio, transcript, and notes for this meeting will be deleted permanently and no library entry will be created."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Keep Recording")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            environment.discardRecording()
        }
    }

    @objc private func quit() {
        if environment.coordinator.isRecording {
            let alert = NSAlert()
            alert.messageText = "A recording is in progress"
            alert.informativeText =
                "Quitting will stop the recording and process the meeting."
            alert.addButton(withTitle: "Stop and Quit")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        NSApp.terminate(nil)
    }
}
