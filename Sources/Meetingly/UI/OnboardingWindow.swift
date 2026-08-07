import AppKit
import MeetinglyCore
import SwiftUI

/// FR-51: first-run onboarding - the privacy statement, the three permissions each with
/// a plain-language rationale before the system prompt, model download, and optional
/// summarization setup. Every step can be skipped, and skipped items surface later as
/// actionable in-app prompts.
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    static let shared = OnboardingWindowController()

    private var window: NSWindow?

    var isVisible: Bool { window?.isVisible ?? false }

    func show() {
        if let window {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 560),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false)
        window.title = "Welcome to Meetingly"
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(
            rootView: OnboardingView(onFinish: { [weak self] in self?.finish() })
                .environmentObject(AppEnvironment.shared))
        self.window = window

        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func finish() {
        AppEnvironment.shared.preferences.hasCompletedOnboarding = true
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        guard !LibraryWindowController.shared.isShowing, !SettingsWindowController.shared.isVisible
        else { return }
        NSApp.setActivationPolicy(.accessory)
    }
}

struct OnboardingView: View {
    let onFinish: () -> Void
    @EnvironmentObject private var environment: AppEnvironment
    @State private var step: Step = .welcome
    /// Mirrors the stored preference. `Preferences` is a plain store rather than an
    /// observable object, so a Binding straight into it would update the value without
    /// ever re-rendering - the checkbox would look dead and Continue would stay disabled.
    @State private var consentAcknowledged = false

    enum Step: Int, CaseIterable {
        case welcome, disclosure, microphone, systemAudio, notifications, model, summarization, done

        var title: String {
            switch self {
            case .welcome: return "Nothing leaves your Mac"
            case .disclosure: return "Before you record"
            case .microphone: return "Microphone"
            case .systemAudio: return "System Audio Recording"
            case .notifications: return "Notifications"
            case .model: return "Transcription model"
            case .summarization: return "Summarization"
            case .done: return "You're ready"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            progressBar
            Divider()

            ScrollView {
                content
                    .padding(28)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()
            footer
        }
        .frame(width: 620, height: 560)
        .onAppear {
            consentAcknowledged = environment.preferences.hasAcknowledgedConsentDisclosure
        }
    }

    private var progressBar: some View {
        HStack(spacing: 6) {
            ForEach(Step.allCases, id: \.rawValue) { candidate in
                Capsule()
                    .fill(candidate.rawValue <= step.rawValue ? Color.accentColor : Color.secondary.opacity(0.22))
                    .frame(height: 3)
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(step.title)
                .font(.system(size: 24, weight: .semibold))

            switch step {
            case .welcome: welcomeBody
            case .disclosure: disclosureBody
            case .microphone: permissionBody(.microphone, status: environment.capability.microphone)
            case .systemAudio: permissionBody(.systemAudio, status: environment.capability.systemAudio)
            case .notifications: notificationsBody
            case .model: modelBody
            case .summarization: summarizationBody
            case .done: doneBody
            }
        }
    }

    // MARK: - Steps

    private var welcomeBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(
                "Meetingly records your meetings, transcribes them on this Mac, and turns your own rough notes into a complete record."
            )
            .font(.system(size: 15))

            VStack(alignment: .leading, spacing: 10) {
                bullet("waveform", "Recordings, transcripts, and notes stay in a folder on this Mac.")
                bullet("network.slash", "Nothing is sent anywhere unless you later configure a summarization provider yourself.")
                bullet("person.crop.circle.badge.xmark", "No bot joins your calls, and no account is ever required.")
                bullet("eye.slash", "No telemetry, no analytics, no crash reporting.")
            }
            .padding(.vertical, 4)

            Text(
                "Meetingly works with any app that plays meeting audio - Zoom, Teams, Meet in a browser, Slack huddles, FaceTime, or something it has never heard of."
            )
            .foregroundStyle(.secondary)
        }
    }

    private var disclosureBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(
                "Recording and consent laws differ by location. Some places need only your consent; others need everyone's."
            )
            .font(.system(size: 15))

            BannerView(
                text:
                    "Because Meetingly captures audio at the system level, the meeting platform will not show its usual \"this call is being recorded\" indicator to other participants. Obtaining any consent that applies to you is your responsibility, not the app's.",
                kind: .warning)

            VStack(alignment: .leading, spacing: 10) {
                bullet("hand.tap", "Recording never starts by itself. You click Record every time.")
                bullet("record.circle", "While recording, the menu bar shows an unmistakable indicator with a timer.")
                bullet("text.bubble", "Settings can prepare a short notice to paste into the meeting chat.")
            }

            Toggle(
                "I understand that obtaining any required consent is my responsibility",
                isOn: $consentAcknowledged
            )
            .toggleStyle(.checkbox)
            .padding(.top, 6)
            .onChange(of: consentAcknowledged) { _, newValue in
                environment.preferences.hasAcknowledgedConsentDisclosure = newValue
            }
        }
    }

    private func permissionBody(_ kind: PermissionKind, status: PermissionStatus) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(kind.rationale)
                .font(.system(size: 14))
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                switch status {
                case .granted:
                    Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case .denied:
                    Label("Not allowed", systemImage: "xmark.circle.fill").foregroundStyle(.orange)
                case .notDetermined, .unknown:
                    Button("Allow \(kind.title)…") { request(kind) }
                        .buttonStyle(.borderedProminent)
                }

                if status == .denied {
                    Button("Open System Settings") { SystemSettings.open(kind) }
                    Button("Check again") { environment.refreshCapability() }
                }
            }

            if status == .denied {
                BannerView(text: kind.degradation, kind: .info)
                Text(
                    "If the system prompt was declined, macOS won't ask again - grant it in System Settings › Privacy & Security › \(kind.title). Recording starts working immediately, with no need to relaunch Meetingly."
                )
                .settingsCaption()
            } else if status == .notDetermined {
                Text("You can skip this. \(kind.degradation)")
                    .settingsCaption()
            }
        }
    }

    private var notificationsBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(PermissionKind.notifications.rationale)
                .font(.system(size: 14))
                .fixedSize(horizontal: false, vertical: true)
            Button("Allow Notifications…") {
                Task { await environment.notifications.requestAuthorization() }
            }
            .buttonStyle(.borderedProminent)
            Text("You can skip this. \(PermissionKind.notifications.degradation)")
                .settingsCaption()
        }
    }

    private var modelBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(
                "Meetingly transcribes on this Mac using Parakeet, an on-device speech model that runs faster than real time on Apple Silicon."
            )
            .font(.system(size: 14))

            switch environment.modelState {
            case .ready:
                Label("Model downloaded and ready", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .downloading:
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: environment.modelProgress)
                    Text("Downloading… \(Int(environment.modelProgress * 100))%")
                        .settingsCaption()
                    Text("You can keep going - the download continues in the background and survives a restart.")
                        .settingsCaption()
                }
            case .missing, .unknown:
                VStack(alignment: .leading, spacing: 10) {
                    Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 4) {
                        GridRow {
                            Text("Download size").settingsCaption()
                            Text("~600 MB").settingsCaption()
                        }
                        GridRow {
                            Text("Memory while transcribing").settingsCaption()
                            Text("~1.4 GB").settingsCaption()
                        }
                        GridRow {
                            Text("Languages").settingsCaption()
                            Text("English").settingsCaption()
                        }
                    }
                    Button("Download model") { environment.downloadModel() }
                        .buttonStyle(.borderedProminent)
                    Text("You can skip this. Meetingly still records, and anything captured before the model arrives is transcribed automatically once it does.")
                        .settingsCaption()
                }
            }
        }
    }

    private var summarizationBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(
                "Summaries are optional and use whatever model you point Meetingly at - a local runtime like Ollama or LM Studio, or your own API key. Meetingly never proxies your content through a server of its own."
            )
            .font(.system(size: 14))
            .fixedSize(horizontal: false, vertical: true)

            SummarizationSetupInline()

            Text("You can skip this. Meetingly is fully functional without summarization - you still get recordings, transcripts, and your notes.")
                .settingsCaption()
        }
    }

    private var doneBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Meetingly is now in your menu bar, waiting for your first meeting.")
                .font(.system(size: 15))

            VStack(alignment: .leading, spacing: 10) {
                bullet("dot.radiowaves.left.and.right", "Join a call and Meetingly will offer to record it.")
                bullet("square.and.pencil", "Type rough notes in the floating panel - they become the spine of the summary.")
                bullet("star", "Press the highlight button when something matters.")
                bullet("magnifyingglass", "Find any meeting later from the library or Spotlight.")
            }

            if let banner = environment.capability.banner {
                BannerView(text: banner, kind: .warning)
            }

            MicTestView()
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            if step != .welcome {
                Button("Back") { advance(-1) }
            }
            Spacer()
            if canSkip {
                Button("Skip") { advance(1) }
            }
            Button(step == .done ? "Get started" : "Continue") {
                if step == .done { onFinish() } else { advance(1) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(step == .disclosure && !consentAcknowledged)
        }
        .padding(20)
    }

    private var canSkip: Bool {
        switch step {
        case .microphone, .systemAudio, .notifications, .model, .summarization: return true
        default: return false
        }
    }

    private func advance(_ delta: Int) {
        let next = step.rawValue + delta
        guard let target = Step(rawValue: max(0, min(Step.allCases.count - 1, next))) else { return }
        step = target
        environment.refreshCapability()
        environment.refreshModelState()
    }

    private func request(_ kind: PermissionKind) {
        switch kind {
        case .microphone:
            Task { await environment.requestMicrophone() }
        case .systemAudio:
            environment.requestSystemAudio()
        case .notifications:
            Task { await environment.notifications.requestAuthorization() }
        case .calendar:
            Task { _ = await environment.calendar.requestAccess() }
        }
    }

    private func bullet(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .frame(width: 18)
                .foregroundStyle(.secondary)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The one-click local-provider setup used in onboarding (FR-31).
struct SummarizationSetupInline: View {
    @EnvironmentObject private var environment: AppEnvironment
    @State private var detected: [(ProviderPreset, [String])] = []
    @State private var isSearching = true
    @State private var chosenModel = ""
    @State private var configured: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if isSearching {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking for a local model runtime…").settingsCaption()
                }
            } else if let first = detected.first {
                Label("\(first.0.displayName) found at \(first.0.baseURL)", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                if first.1.isEmpty {
                    Text("No models are installed there yet. Install \(ProviderPreset.recommendedLocalModel) - \(ProviderPreset.recommendedLocalModelDescription)")
                        .settingsCaption()
                } else {
                    Picker("Model", selection: $chosenModel) {
                        ForEach(first.1, id: \.self) { Text($0).tag($0) }
                    }
                    Button("Use \(first.0.displayName)") {
                        environment.preferences.summarizationBaseURL = first.0.baseURL
                        environment.preferences.summarizationModel = chosenModel
                        configured = chosenModel
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                Text("No local runtime found on the usual ports. You can set one up any time in Settings › Summarization, including a remote OpenAI-compatible endpoint with your own key.")
                    .settingsCaption()
                Button("Open Settings › Summarization") {
                    SettingsWindowController.shared.show(tab: .summarization)
                }
            }

            if let configured {
                Label("Configured: \(configured)", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.green)
            }
        }
        .task {
            configured = environment.preferences.isSummarizationConfigured
                ? environment.preferences.summarizationModel : nil
            await detect()
        }
    }

    private func detect() async {
        var found: [(ProviderPreset, [String])] = []
        for candidate in [ProviderPreset.ollama, .lmStudio, .llamaCPP] {
            let profile = ProviderProfile(baseURL: candidate.baseURL, model: "")
            let result = await environment.coordinator.summarizationService.testConnection(
                profile: profile)
            if case .success(let models) = result {
                found.append((candidate, models))
            }
        }
        await MainActor.run {
            detected = found
            chosenModel = found.first?.1.first ?? ""
            isSearching = false
        }
    }
}

/// Journey A step 9: a 10-second mic test to confirm audio levels.
struct MicTestView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @State private var recorder: MicrophoneRecorder?
    @State private var level: Float = 0
    @State private var isTesting = false
    @State private var peak: Float = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Button(isTesting ? "Stop test" : "Test my microphone") { toggle() }
                    .disabled(environment.capability.microphone != .granted)
                LevelMeter(level: level)
                    .frame(width: 70, height: 14)
                if isTesting {
                    Text(peak > 0.05 ? "Sounds good" : "Say something…")
                        .settingsCaption()
                }
            }
            if environment.capability.microphone != .granted {
                Text("Microphone access is off, so there is nothing to test.")
                    .settingsCaption()
            }
        }
        .onDisappear { stop() }
    }

    private func toggle() {
        if isTesting {
            stop()
        } else {
            let recorder = MicrophoneRecorder()
            recorder.onLevel = { value in
                Task { @MainActor in
                    level = value
                    peak = max(peak, value)
                }
            }
            try? recorder.start()
            self.recorder = recorder
            isTesting = true
            peak = 0
            // Ten seconds, then stop itself.
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                if isTesting { stop() }
            }
        }
    }

    private func stop() {
        recorder?.teardown()
        recorder = nil
        isTesting = false
        level = 0
    }
}
