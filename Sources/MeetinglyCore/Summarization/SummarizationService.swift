import Foundation

/// Drives summarization for completed meetings (FR-33) and owns the retry policy of
/// FR-34: transcript, notes, and audio are saved regardless of outcome; failures retry
/// with backoff for a bounded period, then leave the meeting "Summary pending" with a
/// one-click retry and an automatic run the next time the provider is reachable.
public actor SummarizationService {
    private let store: MeetingStore
    private let preferences: Preferences
    private let secrets: SecretStore
    private let client: any ChatCompleting

    private var isProcessing = false
    private var runningMeetingID: String?
    private var currentTask: Task<Void, Never>?

    /// Bounded retry window before the meeting is parked as pending (FR-34).
    public var maxAttempts = 3

    public var onCompleted: (@Sendable (String) -> Void)?
    public var onFailed: (@Sendable (String, String) -> Void)?
    public var onProgress: (@Sendable (String, SummarizationProgress) -> Void)?
    /// Raised when a remote host needs explicit consent before any content is sent (FR-32).
    public var onConsentRequired: (@Sendable (String, String) -> Void)?

    public init(
        store: MeetingStore,
        preferences: Preferences,
        secrets: SecretStore,
        client: any ChatCompleting = OpenAICompatibleClient()
    ) {
        self.store = store
        self.preferences = preferences
        self.secrets = secrets
        self.client = client
    }

    public func setHandlers(
        onCompleted: (@Sendable (String) -> Void)? = nil,
        onFailed: (@Sendable (String, String) -> Void)? = nil,
        onProgress: (@Sendable (String, SummarizationProgress) -> Void)? = nil,
        onConsentRequired: (@Sendable (String, String) -> Void)? = nil
    ) {
        if let onCompleted { self.onCompleted = onCompleted }
        if let onFailed { self.onFailed = onFailed }
        if let onProgress { self.onProgress = onProgress }
        if let onConsentRequired { self.onConsentRequired = onConsentRequired }
    }

    /// The configured provider, or nil when summarization is off (FR-30).
    public func currentProfile() -> ProviderProfile? {
        guard preferences.isSummarizationConfigured else { return nil }
        return ProviderProfile(
            baseURL: preferences.summarizationBaseURL,
            model: preferences.summarizationModel,
            apiKey: secrets.secret(for: SecretAccounts.summarizationAPIKey),
            contextTokens: preferences.summarizationContextTokens)
    }

    /// FR-32: any host that is not this Mac must be on the consented list before a
    /// single byte of meeting content is sent.
    public func consentSatisfied(for profile: ProviderProfile) -> Bool {
        guard profile.requiresConsent else { return true }
        guard let host = profile.host else { return false }
        return preferences.consentedRemoteHosts.contains(host)
    }

    /// Whether the user has already approved this host, so the UI can offer to grant
    /// consent up front instead of waiting for a meeting to be blocked.
    public func isHostConsented(_ profile: ProviderProfile) -> Bool {
        guard profile.requiresConsent else { return true }
        guard let host = profile.host else { return false }
        return preferences.consentedRemoteHosts.contains(host)
    }

    public func revokeConsent(host: String) {
        preferences.consentedRemoteHosts = preferences.consentedRemoteHosts.filter { $0 != host }
    }

    public func grantConsent(host: String) {
        var hosts = preferences.consentedRemoteHosts
        guard !hosts.contains(host) else { return }
        hosts.append(host)
        preferences.consentedRemoteHosts = hosts
    }

    public func processQueue() async {
        guard !isProcessing else { return }
        isProcessing = true
        defer { isProcessing = false }

        guard let profile = currentProfile() else { return }
        let pending = (try? store.meetingsPendingSummary()) ?? []
        for meeting in pending {
            guard !Task.isCancelled else { break }
            await summarize(meetingID: meeting.id, profile: profile)
        }
    }

    @discardableResult
    public func summarize(meetingID: String, profile providedProfile: ProviderProfile? = nil) async -> Bool {
        guard let profile = providedProfile ?? currentProfile() else {
            try? store.updateMeeting(id: meetingID) { $0.summaryStatus = .notConfigured }
            return false
        }

        guard consentSatisfied(for: profile) else {
            let host = profile.host ?? profile.baseURL
            try? store.updateMeeting(id: meetingID) {
                $0.summaryStatus = .pending
                $0.summaryError =
                    "Waiting for your approval to send this meeting to \(host)."
            }
            onConsentRequired?(meetingID, host)
            return false
        }

        guard let bundle = try? store.bundle(meetingId: meetingID) else { return false }
        // A meeting with neither transcript nor notes has nothing to summarize.
        guard !bundle.segments.isEmpty || !bundle.notes.isEmpty else {
            try? store.updateMeeting(id: meetingID) {
                $0.summaryStatus = .failed
                $0.summaryError = "There was nothing to summarize - no transcript and no notes."
            }
            return false
        }

        runningMeetingID = meetingID
        defer { runningMeetingID = nil }

        try? store.updateMeeting(id: meetingID) {
            $0.summaryStatus = .running
            $0.summaryError = nil
        }

        let summarizer = MapReduceSummarizer(client: client)
        let context = SummarizationContext.build(from: bundle)
        let template = preferences.customPromptTemplate
        let progressHandler = onProgress
        let capturedID = meetingID

        var lastMessage = "Summarization failed."
        for attempt in 0..<maxAttempts {
            if attempt > 0 {
                let delay = pow(2.0, Double(attempt)) * 2.0
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            if Task.isCancelled { break }

            do {
                let result = try await summarizer.summarize(
                    segments: bundle.segments,
                    context: context,
                    profile: profile,
                    promptTemplate: template,
                    progress: { progress in progressHandler?(capturedID, progress) })

                let json = try result.payload.encodedJSON()
                try store.saveSummary(
                    StoredSummary(meetingId: meetingID, model: profile.model, json: json))
                try store.updateMeeting(id: meetingID) {
                    $0.summaryStatus = .complete
                    $0.summaryError =
                        result.didShrinkWindows
                        ? "Some parts of the transcript were condensed to fit the model's context."
                        : nil
                }
                Log.info(
                    .summarization,
                    "meeting \(meetingID) summarized (\(result.windowCount) windows, attempt \(attempt + 1))")
                onCompleted?(meetingID)
                return true
            } catch {
                let llmError = error as? LLMError
                lastMessage = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                Log.error(.summarization, "meeting \(meetingID) attempt \(attempt + 1): \(lastMessage)")
                if let llmError, !llmError.isRetryable { break }
            }
        }

        // FR-34: park as pending with a one-click retry; the transcript and notes are untouched.
        try? store.updateMeeting(id: meetingID) {
            $0.summaryStatus = .pending
            $0.summaryError = lastMessage
        }
        onFailed?(meetingID, lastMessage)
        return false
    }

    /// FR-31: "Test connection" verifies the endpoint and reports actionable errors.
    public func testConnection(profile: ProviderProfile) async -> Result<[String], LLMError> {
        do {
            let models = try await client.listModels(profile: profile)
            return .success(models)
        } catch let error as LLMError {
            return .failure(error)
        } catch {
            return .failure(.transport(error.localizedDescription))
        }
    }

    /// FR-36: regenerate on demand, warning about overwriting edits is the UI's job.
    public func regenerate(meetingID: String) async -> Bool {
        await summarize(meetingID: meetingID)
    }

    public func start() {
        currentTask?.cancel()
        currentTask = Task { [weak self] in await self?.processQueue() }
    }

    public func cancel() {
        currentTask?.cancel()
        currentTask = nil
    }

    public func activeMeetingID() -> String? { runningMeetingID }
}
