import AppKit
import KeyboardShortcuts
import MeetinglyCore
import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general, detection, models, summarization, storage

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .detection: return "Detection"
        case .models: return "Models"
        case .summarization: return "Summarization"
        case .storage: return "Storage & Privacy"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .detection: return "dot.radiowaves.left.and.right"
        case .models: return "waveform.circle"
        case .summarization: return "sparkles"
        case .storage: return "internaldrive"
        }
    }
}

/// FR-45: a native Settings window organized into the five documented panes. Every
/// user-configurable behavior in the PRD is reachable here and applies without a restart.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()

    private var window: NSWindow?
    private let model = SettingsModel()

    var isVisible: Bool { window?.isVisible ?? false }

    func show(tab: SettingsTab = .general) {
        model.tab = tab
        if let window {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 520),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false)
        window.title = "Meetingly Settings"
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(
            rootView: SettingsView(model: model).environmentObject(AppEnvironment.shared))
        self.window = window

        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard !LibraryWindowController.shared.isShowing,
            !OnboardingWindowController.shared.isVisible
        else { return }
        NSApp.setActivationPolicy(.accessory)
    }
}

@MainActor
final class SettingsModel: ObservableObject {
    @Published var tab: SettingsTab = .general
    @Published var connectionResult: String?
    @Published var connectionModels: [String] = []
    @Published var isTesting = false
    @Published var apiKey: String = ""

    init() {
        apiKey = KeychainSecretStore.shared.secret(for: SecretAccounts.summarizationAPIKey) ?? ""
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        TabView(selection: $model.tab) {
            ForEach(SettingsTab.allCases) { tab in
                ScrollView {
                    pane(tab)
                        .padding(24)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .tabItem { Label(tab.title, systemImage: tab.symbol) }
                .tag(tab)
            }
        }
        .frame(minWidth: 600, minHeight: 480)
    }

    @ViewBuilder
    private func pane(_ tab: SettingsTab) -> some View {
        switch tab {
        case .general: GeneralPane()
        case .detection: DetectionPane()
        case .models: ModelsPane()
        case .summarization: SummarizationPane(model: model)
        case .storage: StoragePane()
        }
    }
}

// MARK: - General

struct GeneralPane: View {
    @EnvironmentObject private var environment: AppEnvironment
    @State private var launchAtLogin = LoginItem.isEnabled
    @State private var courtesyEnabled = false
    @State private var courtesyText = ""
    @State private var autoUpdate = true

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsSection("Startup") {
                // FR-47: a single toggle using the native login-items API.
                Toggle("Start Meetingly at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, newValue in
                        environment.preferences.launchAtLogin = newValue
                        LoginItem.setEnabled(newValue)
                    }
                Text("Uses the system login-items API, so the switch stays in sync with System Settings › General › Login Items.")
                    .settingsCaption()
            }

            SettingsSection("Keyboard shortcuts") {
                // FR-48: user-assignable, works while any app is frontmost.
                Form {
                    KeyboardShortcuts.Recorder("Start / stop recording:", name: .toggleRecording)
                    KeyboardShortcuts.Recorder("Add highlight:", name: .addHighlight)
                }
                Text("These work while any app is frontmost and need no Accessibility or Input Monitoring permission.")
                    .settingsCaption()
            }

            SettingsSection("Recording notice") {
                // Section 12: an optional courtesy notice, off by default.
                Toggle("Copy a notice to the clipboard when recording starts", isOn: $courtesyEnabled)
                    .onChange(of: courtesyEnabled) { _, newValue in
                        environment.preferences.courtesyNoticeEnabled = newValue
                    }
                TextField("Notice", text: $courtesyText, axis: .vertical)
                    .lineLimit(2...4)
                    .disabled(!courtesyEnabled)
                    .onChange(of: courtesyText) { _, newValue in
                        environment.preferences.courtesyNoticeText = newValue
                    }
                Text("Recording laws differ by location, and the meeting platform will not show its own recording indicator to other participants. Obtaining any consent that applies to you is your responsibility.")
                    .settingsCaption()
            }

            SettingsSection("Updates") {
                // FR-54: checks can be disabled, and then no update requests happen at all.
                Toggle("Check for updates automatically", isOn: $autoUpdate)
                    .onChange(of: autoUpdate) { _, newValue in
                        environment.preferences.automaticUpdateChecks = newValue
                    }
                HStack {
                    Button("Check now") {
                        Task { await UpdateService.shared.check(userInitiated: true) }
                    }
                    .disabled(!UpdateService.shared.isConfigured)
                    Text("Version \(UpdateService.shared.currentVersion)").settingsCaption()
                }
                Text("Update checks are the only background network request Meetingly makes by default. Turn this off and it makes none.")
                    .settingsCaption()
                if !UpdateService.shared.isConfigured {
                    Text("This build has no update signing key, so it will never install an update. Downloads are only accepted when their signature verifies against a key baked into the app.")
                        .settingsCaption()
                }
            }

            SettingsSection("Setup") {
                Button("Show the welcome screens again") {
                    OnboardingWindowController.shared.show()
                }
            }
        }
        .onAppear {
            launchAtLogin = LoginItem.isEnabled
            courtesyEnabled = environment.preferences.courtesyNoticeEnabled
            courtesyText = environment.preferences.courtesyNoticeText
            autoUpdate = environment.preferences.automaticUpdateChecks
        }
    }
}

// MARK: - Detection

struct DetectionPane: View {
    @EnvironmentObject private var environment: AppEnvironment
    @State private var detectionEnabled = true
    @State private var calendarTitling = false
    @State private var grace: Double = 30
    @State private var neverAsk: [String] = []
    @State private var newApp = ""
    @State private var preMeetingPrompt = true
    @State private var lookAheadHours = 12
    @State private var hideDeclined = true
    @State private var hideSolo = true
    @State private var excludedCalendars: [String] = []
    @State private var calendarTitles: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsSection("Meeting detection") {
                // FR-5: a global on/off switch.
                Toggle("Offer to record when a meeting starts", isOn: $detectionEnabled)
                    .onChange(of: detectionEnabled) { _, newValue in
                        environment.preferences.detectionEnabled = newValue
                    }
                Text("Meetingly watches whether any app has opened the microphone. It observes device state only - never audio - so this needs no permission and works with no network access. Turn it off and only manual recording is possible.")
                    .settingsCaption()
            }

            SettingsSection("Stop detection") {
                // FR-6: the grace period.
                HStack {
                    Text("Stop recording after the meeting app releases the mic for")
                    Stepper(value: $grace, in: 5...120, step: 5) {
                        Text("\(Int(grace)) s").monospacedDigit()
                    }
                    .onChange(of: grace) { _, newValue in
                        environment.preferences.endGracePeriodSeconds = newValue
                    }
                }
                Text("A brief reconnect inside this window continues the same meeting instead of splitting it.")
                    .settingsCaption()
            }

            SettingsSection("Never ask about these apps") {
                // FR-5: per-app "never ask".
                if neverAsk.isEmpty {
                    Text("No apps excluded.").settingsCaption()
                } else {
                    ForEach(neverAsk, id: \.self) { bundleID in
                        HStack {
                            Text(DetectionPolicy.displayName(for: bundleID))
                            Text(bundleID).settingsCaption()
                            Spacer()
                            Button("Remove") {
                                neverAsk.removeAll { $0 == bundleID }
                                environment.preferences.neverAskApps = neverAsk
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                HStack {
                    TextField("Bundle identifier, e.g. us.zoom.xos", text: $newApp)
                    Button("Add") {
                        let trimmed = newApp.trimmingCharacters(in: .whitespaces)
                        guard !trimmed.isEmpty, !neverAsk.contains(trimmed) else { return }
                        neverAsk.append(trimmed)
                        environment.preferences.neverAskApps = neverAsk
                        newApp = ""
                    }
                    .disabled(newApp.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Text("Dictation, Siri, Voice Memos, and media players are already excluded. Any other app that opens your microphone will prompt, including meeting apps Meetingly has never seen.")
                    .settingsCaption()
            }

            SettingsSection("Calendar") {
                // FR-56: off by default, requested in context. v2 widens this from
                // titling to the upcoming list and the Join action.
                Toggle("Show my upcoming meetings", isOn: $calendarTitling)
                    .onChange(of: calendarTitling) { _, newValue in
                        environment.preferences.calendarEnabled = newValue
                        if newValue, !environment.calendar.isAuthorized {
                            Task {
                                let granted = await environment.calendar.requestAccess()
                                if !granted {
                                    calendarTitling = false
                                    environment.preferences.calendarEnabled = false
                                }
                            }
                        }
                    }
                Text("Meetingly reads your calendar only on this Mac. It is never sent to Meetingly or to anyone else, and it adds no network request of its own - if you have a Google or Exchange account in System Settings, macOS is already syncing it whether Meetingly is installed or not.")
                    .settingsCaption()

                if calendarTitling {
                    Toggle("Offer to record just before a meeting starts", isOn: $preMeetingPrompt)
                        .onChange(of: preMeetingPrompt) { _, newValue in
                            environment.preferences.preMeetingPromptEnabled = newValue
                        }
                    Text("A notification a few minutes ahead, while you still have attention to spare. Meetingly still records nothing until you say so and until the call actually starts.")
                        .settingsCaption()

                    Picker("Look ahead", selection: $lookAheadHours) {
                        Text("4 hours").tag(4)
                        Text("12 hours").tag(12)
                        Text("24 hours").tag(24)
                    }
                    .onChange(of: lookAheadHours) { _, newValue in
                        environment.preferences.calendarLookAheadHours = newValue
                    }

                    Toggle("Hide meetings you declined", isOn: $hideDeclined)
                        .onChange(of: hideDeclined) { _, newValue in
                            environment.preferences.hideDeclinedCalendarEvents = newValue
                        }
                    Toggle("Hide solo blocks with no join link", isOn: $hideSolo)
                        .onChange(of: hideSolo) { _, newValue in
                            environment.preferences.hideSoloCalendarEvents = newValue
                        }
                    Text("Focus time and personal blocks would otherwise fill the list.")
                        .settingsCaption()

                    if !calendarTitles.isEmpty {
                        Text("Calendars to ignore")
                            .font(.system(size: 11, weight: .medium))
                            .padding(.top, 4)
                        ForEach(calendarTitles, id: \.self) { title in
                            Toggle(
                                title,
                                isOn: Binding(
                                    get: { !excludedCalendars.contains(title) },
                                    set: { include in
                                        if include {
                                            excludedCalendars.removeAll { $0 == title }
                                        } else if !excludedCalendars.contains(title) {
                                            excludedCalendars.append(title)
                                        }
                                        environment.preferences.excludedCalendarTitles = excludedCalendars
                                    }))
                        }
                    }
                }
            }
        }
        .onAppear {
            detectionEnabled = environment.preferences.detectionEnabled
            calendarTitling = environment.preferences.calendarEnabled
            grace = environment.preferences.endGracePeriodSeconds
            neverAsk = environment.preferences.neverAskApps
            preMeetingPrompt = environment.preferences.preMeetingPromptEnabled
            lookAheadHours = environment.preferences.calendarLookAheadHours
            hideDeclined = environment.preferences.hideDeclinedCalendarEvents
            hideSolo = environment.preferences.hideSoloCalendarEvents
            excludedCalendars = environment.preferences.excludedCalendarTitles
            Task {
                let titles = await environment.calendarProvider.calendarTitles()
                await MainActor.run { calendarTitles = titles }
            }
        }
    }
}

// MARK: - Models

struct ModelsPane: View {
    @EnvironmentObject private var environment: AppEnvironment
    @State private var engineID = TranscriptionEngineID.parakeet.rawValue
    @State private var language = ""
    @State private var liveTranscription = true

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsSection("Transcription engine") {
                Picker("Engine", selection: $engineID) {
                    ForEach(EngineFactory.availableEngines, id: \.rawValue) { engine in
                        Text(engine.displayName).tag(engine.rawValue)
                    }
                }
                .onChange(of: engineID) { _, newValue in
                    environment.preferences.transcriptionEngineID = newValue
                }
                if let engine = TranscriptionEngineID(rawValue: engineID) {
                    Text(engine.detail).settingsCaption()
                }
                Text("Transcription always runs on this Mac. Audio is never sent to a cloud speech service.")
                    .settingsCaption()
            }

            // FR-24: the model manager.
            SettingsSection("Model") {
                switch environment.modelState {
                case .ready:
                    HStack {
                        Label("Downloaded", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(ByteCountFormatter.string(
                            fromByteCount: environment.modelBytesOnDisk, countStyle: .file))
                            .settingsCaption()
                        Spacer()
                        Button("Delete") { environment.deleteModel() }
                    }
                case .downloading:
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: environment.modelProgress)
                        Text("Downloading… \(Int(environment.modelProgress * 100))%")
                            .settingsCaption()
                    }
                case .missing, .unknown:
                    VStack(alignment: .leading, spacing: 8) {
                        modelSpecs
                        Button("Download model") { environment.downloadModel() }
                            .disabled(engineID != TranscriptionEngineID.parakeet.rawValue)
                        if engineID == TranscriptionEngineID.speechAnalyzer.rawValue {
                            Text("macOS fetches this engine's speech assets on first use, so there is nothing for Meetingly to download.")
                                .settingsCaption()
                        }
                    }
                }
                Text("Downloads resume if interrupted and are verified before the model is used. Meetings recorded before a model is ready are transcribed automatically once it lands.")
                    .settingsCaption()
            }

            SettingsSection("Transcription behavior") {
                Toggle("Transcribe live during the meeting", isOn: $liveTranscription)
                    .onChange(of: liveTranscription) { _, newValue in
                        environment.preferences.liveTranscriptionEnabled = newValue
                    }
                Text("Off means the transcript is produced after the meeting ends instead, which uses less power during the call.")
                    .settingsCaption()

                Picker("Language", selection: $language) {
                    Text("Detect automatically").tag("")
                    Text("English").tag("en")
                    Text("Spanish").tag("es")
                    Text("French").tag("fr")
                    Text("German").tag("de")
                }
                .onChange(of: language) { _, newValue in
                    environment.preferences.forcedLanguage = newValue.isEmpty ? nil : newValue
                }
                .disabled(engineID == TranscriptionEngineID.parakeet.rawValue)
                if engineID == TranscriptionEngineID.parakeet.rawValue {
                    Text("Parakeet is English-only. Switch engines for other languages.")
                        .settingsCaption()
                }
            }
        }
        .onAppear {
            engineID = environment.preferences.transcriptionEngineID
            language = environment.preferences.forcedLanguage ?? ""
            liveTranscription = environment.preferences.liveTranscriptionEnabled
            environment.refreshModelState()
        }
    }

    private var modelSpecs: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
            GridRow {
                Text("Download").settingsCaption()
                Text("~600 MB").settingsCaption()
            }
            GridRow {
                Text("Peak memory").settingsCaption()
                Text("~1.4 GB while transcribing").settingsCaption()
            }
            GridRow {
                Text("Speed").settingsCaption()
                Text("Faster than real time on Apple Silicon").settingsCaption()
            }
        }
    }
}

// MARK: - Summarization

struct SummarizationPane: View {
    @ObservedObject var model: SettingsModel
    @EnvironmentObject private var environment: AppEnvironment

    @State private var preset: ProviderPreset = .ollama
    @State private var baseURL = ""
    @State private var modelName = ""
    @State private var contextTokens = 4096
    @State private var customTemplate = ""
    @State private var usingCustomTemplate = false

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsSection("Provider") {
                Picker("Provider", selection: $preset) {
                    ForEach(ProviderPreset.allCases, id: \.self) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                .onChange(of: preset) { _, newValue in
                    if newValue != .custom {
                        baseURL = newValue.baseURL
                        environment.preferences.summarizationBaseURL = baseURL
                    }
                }

                TextField("Base URL", text: $baseURL)
                    .onChange(of: baseURL) { _, newValue in
                        environment.preferences.summarizationBaseURL = newValue
                    }

                TextField("Model name", text: $modelName)
                    .onChange(of: modelName) { _, newValue in
                        environment.preferences.summarizationModel = newValue
                    }

                if preset.requiresAPIKey || !model.apiKey.isEmpty {
                    SecureField("API key", text: $model.apiKey)
                        .onChange(of: model.apiKey) { _, newValue in
                            KeychainSecretStore.shared.setSecret(
                                newValue, for: SecretAccounts.summarizationAPIKey)
                        }
                    Text("Stored in the macOS Keychain, never in a config file.")
                        .settingsCaption()
                }

                HStack {
                    Button("Test connection") { testConnection() }
                        .disabled(model.isTesting || baseURL.isEmpty)
                    if model.isTesting { ProgressView().controlSize(.small) }
                    if let result = model.connectionResult {
                        Text(result)
                            .font(.system(size: 11))
                            .foregroundStyle(model.connectionModels.isEmpty ? .red : .green)
                    }
                }

                if !model.connectionModels.isEmpty {
                    Picker("Available models", selection: $modelName) {
                        ForEach(model.connectionModels, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                    .onChange(of: modelName) { _, newValue in
                        environment.preferences.summarizationModel = newValue
                    }
                }

                if !environment.preferences.isSummarizationConfigured {
                    Text("Summarization stays off until a base URL and model are set. With nothing configured, Meetingly makes no summarization requests at all.")
                        .settingsCaption()
                }

                if preset == .ollama {
                    Text("Recommended model: \(ProviderPreset.recommendedLocalModel). \(ProviderPreset.recommendedLocalModelDescription)")
                        .settingsCaption()
                }

                let profile = ProviderProfile(baseURL: baseURL, model: modelName)
                if profile.requiresConsent, !baseURL.isEmpty {
                    if environment.isConfiguredEndpointTrusted() {
                        Label(
                            "Approved to receive transcripts and notes: \(profile.host ?? baseURL)",
                            systemImage: "checkmark.shield.fill"
                        )
                        .foregroundStyle(.green)
                        .font(.system(size: 12))
                        Button("Revoke approval") {
                            guard let host = profile.host else { return }
                            Task {
                                await environment.coordinator.summarizationService
                                    .revokeConsent(host: host)
                                await MainActor.run { environment.objectWillChange.send() }
                            }
                        }
                    } else {
                        BannerView(text: consentNotice(profile), kind: .info)
                        Button("Allow sending meetings to \(profile.host ?? baseURL)") {
                            environment.trustConfiguredEndpoint()
                        }
                    }
                }
            }

            SettingsSection("Context") {
                HStack {
                    Text("Context length")
                    Stepper(value: $contextTokens, in: 2048...200_000, step: 2048) {
                        Text("\(contextTokens) tokens").monospacedDigit()
                    }
                    .onChange(of: contextTokens) { _, newValue in
                        environment.preferences.summarizationContextTokens = newValue
                    }
                }
                Text("Meetingly always summarizes through a chunked map-reduce pipeline, so a 4K local model and a 200K cloud model behave identically. This value only tells Meetingly how much to fit per request.")
                    .settingsCaption()
            }

            SettingsSection("Prompt") {
                // FR-37: user-customizable template with a one-click reset.
                Toggle("Use a custom summarization prompt", isOn: $usingCustomTemplate)
                    .onChange(of: usingCustomTemplate) { _, newValue in
                        environment.preferences.customPromptTemplate =
                            newValue ? (customTemplate.isEmpty ? PromptBuilder.defaultReduceSystemPrompt : customTemplate) : nil
                        if newValue, customTemplate.isEmpty {
                            customTemplate = PromptBuilder.defaultReduceSystemPrompt
                        }
                    }
                if usingCustomTemplate {
                    TextEditor(text: $customTemplate)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(minHeight: 140)
                        .onChange(of: customTemplate) { _, newValue in
                            environment.preferences.customPromptTemplate = newValue
                        }
                    Button("Reset to default") {
                        customTemplate = PromptBuilder.defaultReduceSystemPrompt
                        environment.preferences.customPromptTemplate = customTemplate
                    }
                }
            }
        }
        .onAppear {
            baseURL = environment.preferences.summarizationBaseURL
            modelName = environment.preferences.summarizationModel
            contextTokens = environment.preferences.summarizationContextTokens
            customTemplate = environment.preferences.customPromptTemplate ?? ""
            usingCustomTemplate = environment.preferences.customPromptTemplate != nil
            preset =
                ProviderPreset.allCases.first { $0.baseURL == baseURL && !$0.baseURL.isEmpty } ?? .custom
            if baseURL.isEmpty { autodetectLocalProvider() }
        }
    }

    private func consentNotice(_ profile: ProviderProfile) -> String {
        switch profile.reachability {
        case .loopback:
            return ""
        case .privateNetwork:
            return "This provider runs on another machine on your network, so meeting content leaves this Mac to reach it. Meetingly will ask before the first send - you can approve it now instead."
        case .internet:
            return "This provider is on the internet. Before the first summary is sent, Meetingly will ask you to confirm exactly what leaves your Mac: the transcript, your notes, and your highlights. The audio never leaves."
        }
    }

    /// FR-31: onboarding and Settings auto-detect a local Ollama instance.
    private func autodetectLocalProvider() {
        Task {
            for candidate in [ProviderPreset.ollama, .lmStudio, .llamaCPP] {
                let profile = ProviderProfile(baseURL: candidate.baseURL, model: "")
                let result = await AppEnvironment.shared.coordinator.summarizationService
                    .testConnection(profile: profile)
                if case .success(let models) = result {
                    await MainActor.run {
                        preset = candidate
                        baseURL = candidate.baseURL
                        environment.preferences.summarizationBaseURL = candidate.baseURL
                        model.connectionModels = models
                        model.connectionResult = "\(candidate.displayName) found"
                        if modelName.isEmpty, let first = models.first {
                            modelName = first
                            environment.preferences.summarizationModel = first
                        }
                    }
                    return
                }
            }
        }
    }

    private func testConnection() {
        model.isTesting = true
        model.connectionResult = nil
        let profile = ProviderProfile(
            baseURL: baseURL,
            model: modelName,
            apiKey: model.apiKey.isEmpty ? nil : model.apiKey,
            contextTokens: contextTokens)
        Task {
            let result = await environment.coordinator.summarizationService.testConnection(
                profile: profile)
            await MainActor.run {
                model.isTesting = false
                switch result {
                case .success(let models):
                    model.connectionModels = models
                    model.connectionResult = "Connected · \(models.count) model\(models.count == 1 ? "" : "s")"
                case .failure(let error):
                    model.connectionModels = []
                    model.connectionResult = error.errorDescription ?? "Connection failed"
                }
            }
        }
    }
}

// MARK: - Storage & Privacy

struct StoragePane: View {
    @EnvironmentObject private var environment: AppEnvironment
    @State private var keepRecordings = false
    @State private var retentionDays = 0
    @State private var spotlight = true
    @State private var diagnostics = false
    @State private var audioBytes: Int64 = 0
    @State private var meetingCount = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsSection("Disk usage") {
                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 4) {
                    GridRow {
                        Text("Meetings")
                        Text("\(meetingCount)").monospacedDigit()
                    }
                    GridRow {
                        Text("Kept audio")
                        Text(ByteCountFormatter.string(fromByteCount: audioBytes, countStyle: .file))
                            .monospacedDigit()
                    }
                    GridRow {
                        Text("Model")
                        Text(ByteCountFormatter.string(
                            fromByteCount: environment.modelBytesOnDisk, countStyle: .file))
                            .monospacedDigit()
                    }
                }
                .font(.system(size: 12))
                Button("Show data folder in Finder") {
                    SystemSettings.reveal(AppPaths.supportDirectory)
                }
            }

            SettingsSection("Recordings") {
                // FR-17: transcript-only by default.
                Toggle("Keep recordings after transcription", isOn: $keepRecordings)
                    .onChange(of: keepRecordings) { _, newValue in
                        environment.preferences.keepRecordings = newValue
                    }
                Text("Off by default: once a transcript is safely stored, the audio is deleted and the transcript, notes, and summary are kept. Keeping audio enables playback and re-transcription with a different model.")
                    .settingsCaption()

                // FR-46: the retention policy.
                Picker("Delete kept audio after", selection: $retentionDays) {
                    Text("Never").tag(0)
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                    Text("90 days").tag(90)
                }
                .disabled(!keepRecordings)
                .onChange(of: retentionDays) { _, newValue in
                    environment.preferences.audioRetentionDays = newValue
                }
                Text("Transcripts, notes, and summaries are never removed by this policy, and audio waiting to be transcribed is never removed at all.")
                    .settingsCaption()
            }

            SettingsSection("Search") {
                Toggle("Index meetings in Spotlight", isOn: $spotlight)
                    .onChange(of: spotlight) { _, newValue in
                        environment.preferences.spotlightIndexingEnabled = newValue
                    }
                Text("The index stays on this Mac. Turning this off removes every Meetingly entry from it.")
                    .settingsCaption()
            }

            SettingsSection("Privacy") {
                // FR-49 / NFR-3.
                Toggle("Send anonymous diagnostics", isOn: $diagnostics)
                    .disabled(true)
                    .onChange(of: diagnostics) { _, newValue in
                        environment.preferences.diagnosticsEnabled = newValue
                    }
                Text("Meetingly ships with no telemetry, analytics, or crash reporting. This build has no diagnostics channel at all, so the switch is inert.")
                    .settingsCaption()

                Text("What can ever leave this Mac:")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.top, 4)
                VStack(alignment: .leading, spacing: 3) {
                    Text("• Model downloads from HuggingFace, when you choose a model.")
                    Text("• Update checks, unless you turn them off in General.")
                    Text("• Summarization requests to the provider you configure - nowhere else.")
                    Text("Audio never leaves this Mac under any configuration.")
                        .fontWeight(.medium)
                }
                .settingsCaption()

                HStack {
                    Button("Open diagnostic log") {
                        NSWorkspace.shared.open(Log.logFileURL())
                    }
                    Button("Clear log") { Log.clearLogs() }
                }
                Text("The log records what happened, never what was said.")
                    .settingsCaption()
            }
        }
        .onAppear {
            keepRecordings = environment.preferences.keepRecordings
            retentionDays = environment.preferences.audioRetentionDays
            spotlight = environment.preferences.spotlightIndexingEnabled
            diagnostics = environment.preferences.diagnosticsEnabled
            audioBytes = (try? environment.store.totalAudioBytes()) ?? 0
            meetingCount = environment.meetings.count
        }
    }
}

// MARK: - Shared

struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension View {
    func settingsCaption() -> some View {
        font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
