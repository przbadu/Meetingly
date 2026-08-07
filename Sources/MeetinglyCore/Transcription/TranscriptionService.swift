import Foundation

/// Runs deferred transcription: meetings recorded before a model existed (FR-25),
/// recordings recovered after an unclean exit (NFR-12), and explicit re-transcription
/// with a different model (FR-29).
///
/// Pipeline isolation (NFR-13): a transcription failure never loses or corrupts audio.
/// Audio is only eligible for deletion after a transcript is committed successfully.
public actor TranscriptionService {
    private let store: MeetingStore
    private let engineProvider: @Sendable () async throws -> any TranscriptionEngine
    private let preferences: Preferences

    private var isProcessing = false
    private var currentTask: Task<Void, Never>?

    /// Fired when a queued meeting finishes so the app can notify and summarize.
    public var onTranscribed: (@Sendable (String) -> Void)?
    public var onFailed: (@Sendable (String, String) -> Void)?
    public var onProgress: (@Sendable (String, Double) -> Void)?

    public init(
        store: MeetingStore,
        preferences: Preferences,
        engineProvider: @escaping @Sendable () async throws -> any TranscriptionEngine
    ) {
        self.store = store
        self.preferences = preferences
        self.engineProvider = engineProvider
    }

    public func setHandlers(
        onTranscribed: (@Sendable (String) -> Void)? = nil,
        onFailed: (@Sendable (String, String) -> Void)? = nil,
        onProgress: (@Sendable (String, Double) -> Void)? = nil
    ) {
        if let onTranscribed { self.onTranscribed = onTranscribed }
        if let onFailed { self.onFailed = onFailed }
        if let onProgress { self.onProgress = onProgress }
    }

    /// Works through every meeting waiting for a transcript.
    public func processQueue() async {
        guard !isProcessing else { return }
        isProcessing = true
        defer { isProcessing = false }

        let pending = (try? store.meetingsPendingTranscription()) ?? []
        guard !pending.isEmpty else { return }

        let engine: any TranscriptionEngine
        do {
            engine = try await engineProvider()
            try await engine.prepare()
        } catch {
            Log.info(.transcription, "queue paused: engine unavailable")
            return
        }

        for meeting in pending {
            do {
                try await transcribe(meeting: meeting, engine: engine)
                onTranscribed?(meeting.id)
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                Log.error(.transcription, "meeting \(meeting.id) failed: \(message)")
                try? store.updateMeeting(id: meeting.id) {
                    $0.transcriptionStatus = .failed
                    $0.transcriptionError = message
                }
                onFailed?(meeting.id, message)
            }
        }

        // Release the weights between meetings so idle memory stays inside NFR-9.
        await engine.unload()
    }

    /// Transcribes one meeting from its stored audio file.
    public func transcribe(meeting: Meeting, engine: any TranscriptionEngine) async throws {
        guard let audioPath = meeting.audioPath else {
            throw TranscriptionError.audioUnreadable("the recording is no longer on disk")
        }
        let url = URL(fileURLWithPath: audioPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw TranscriptionError.audioUnreadable("the recording is no longer on disk")
        }

        try store.updateMeeting(id: meeting.id) {
            $0.transcriptionStatus = .running
            $0.transcriptionError = nil
        }

        let channels = try ChunkAssembler.readChannels(from: url)
        var segments: [Segment] = []

        // Each channel is transcribed independently, which is what gives You/Others
        // attribution for free (FR-28).
        let work: [(Channel, [Float])] = [(.me, channels.me), (.them, channels.them)]
        var completed = 0.0
        let total = Double(work.filter { !$0.1.isEmpty }.count)

        for (channel, samples) in work {
            guard !samples.isEmpty, hasSignal(samples) else { continue }
            try Task.checkCancellation()
            let window = AudioWindow(samples: samples, sampleRate: 16_000, channel: channel, startMS: 0)
            let produced = try await engine.transcribe(window)
            segments.append(contentsOf: produced.map { $0.asSegment(meetingId: meeting.id, engine: engine.id) })
            completed += 1
            if total > 0 { onProgress?(meeting.id, completed / total) }
        }

        segments.sort { $0.startMS < $1.startMS }
        try store.replaceSegments(meetingId: meeting.id, segments: segments)
        try store.updateMeeting(id: meeting.id) {
            $0.transcriptionStatus = .complete
            $0.transcriptionError = nil
            if $0.summaryStatus == .notConfigured, self.preferences.isSummarizationConfigured {
                $0.summaryStatus = .pending
            }
        }

        // FR-17: the audio is only now eligible for deletion, and only if policy says so.
        applyAudioRetention(meetingID: meeting.id)
        Log.info(.transcription, "meeting \(meeting.id) transcribed: \(segments.count) segments")
    }

    /// True when the channel contains something other than digital silence, so a
    /// muted or absent source does not waste an inference pass.
    private func hasSignal(_ samples: [Float]) -> Bool {
        var peak: Float = 0
        var index = 0
        // Sampling every 64th frame is enough to spot a live channel and keeps this
        // O(n/64) on a multi-hour recording.
        while index < samples.count {
            peak = max(peak, abs(samples[index]))
            if peak > 0.002 { return true }
            index += 64
        }
        return false
    }

    /// FR-17: transcript-only by default; audio is kept when the global setting or the
    /// per-meeting override says so.
    public func applyAudioRetention(meetingID: String) {
        guard let meeting = try? store.meeting(id: meetingID),
            let audioPath = meeting.audioPath
        else { return }
        guard meeting.transcriptionStatus == .complete else { return }

        let keep = meeting.keepAudio ?? preferences.keepRecordings
        guard !keep else { return }

        try? FileManager.default.removeItem(at: URL(fileURLWithPath: audioPath))
        try? store.updateMeeting(id: meetingID) { $0.audioPath = nil }
        Log.info(.transcription, "meeting \(meetingID) audio removed per retention policy")
    }

    public func start() {
        currentTask?.cancel()
        currentTask = Task { [weak self] in await self?.processQueue() }
    }

    public func cancel() {
        currentTask?.cancel()
        currentTask = nil
    }
}
