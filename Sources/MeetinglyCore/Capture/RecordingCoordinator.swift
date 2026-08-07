import AVFoundation
import Foundation

/// Everything one recording touches, in order: capture, live transcription, assembly,
/// deferred transcription, summarization. The UI layer talks only to this type.
public final class RecordingCoordinator: @unchecked Sendable {
    public let store: MeetingStore
    public let preferences: Preferences
    public let transcriptionService: TranscriptionService
    public let summarizationService: SummarizationService
    private let engineProvider: @Sendable () async throws -> any TranscriptionEngine

    private var session: CaptureSession?
    private var rollingTranscriber: RollingTranscriber?
    private var activeMeeting: Meeting?
    private let lock = NSLock()

    // MARK: - Observation

    public var onStateChange: ((CaptureState, Meeting?) -> Void)?
    public var onElapsed: ((Int) -> Void)?
    public var onLevel: ((Float) -> Void)?
    /// Live transcript updates for the notes panel (FR-18).
    public var onLiveTranscript: ((_ committed: [Segment], _ provisional: [Channel: String]) -> Void)?
    public var onWarning: ((String) -> Void)?
    public var onError: ((String) -> Void)?
    /// A meeting finished processing and is ready in the library (FR-38).
    public var onMeetingReady: ((String) -> Void)?

    public init(
        store: MeetingStore,
        preferences: Preferences,
        secrets: SecretStore,
        engineProvider: @escaping @Sendable () async throws -> any TranscriptionEngine,
        chatClient: any ChatCompleting = OpenAICompatibleClient()
    ) {
        self.store = store
        self.preferences = preferences
        self.engineProvider = engineProvider
        self.transcriptionService = TranscriptionService(
            store: store, preferences: preferences, engineProvider: engineProvider)
        self.summarizationService = SummarizationService(
            store: store, preferences: preferences, secrets: secrets, client: chatClient)
    }

    public var currentMeeting: Meeting? {
        lock.lock()
        defer { lock.unlock() }
        return activeMeeting
    }

    public var state: CaptureState {
        session?.state ?? .idle
    }

    public var isRecording: Bool {
        let state = self.state
        return state == .recording || state == .paused
    }

    public var currentWarnings: [String] { session?.warnings ?? [] }

    public var elapsedMS: Int { session?.elapsedMS ?? 0 }

    // MARK: - Start

    public struct StartRequest: Sendable {
        public var target: CaptureTarget
        public var title: String?
        public var calendarEventID: String?
        public var attendees: [String]

        public init(
            target: CaptureTarget,
            title: String? = nil,
            calendarEventID: String? = nil,
            attendees: [String] = []
        ) {
            self.target = target
            self.title = title
            self.calendarEventID = calendarEventID
            self.attendees = attendees
        }
    }

    @discardableResult
    public func startRecording(_ request: StartRequest) throws -> Meeting {
        lock.lock()
        let alreadyRecording = activeMeeting != nil
        lock.unlock()
        // FR-7: one recording runs at a time in v1.
        if alreadyRecording { try stopRecording() }

        let now = Date()
        let meeting = Meeting(
            startedAt: now,
            title: request.title
                ?? DetectionPolicy.defaultTitle(bundleID: request.target.bundleID, date: now),
            sourceApp: request.target.bundleID,
            sourceAppName: request.target.appName,
            calendarEventId: request.calendarEventID,
            attendees: Meeting.encodedAttendees(request.attendees),
            transcriptionStatus: .pending,
            summaryStatus: preferences.isSummarizationConfigured ? .pending : .notConfigured)
        try store.save(meeting)

        let session = CaptureSession(meetingID: meeting.id, target: request.target)
        session.onLevel = { [weak self] level in self?.onLevel?(level) }
        session.onElapsed = { [weak self] elapsed in self?.onElapsed?(elapsed) }
        session.onGap = { [weak self] gap in try? self?.store.addGap(gap) }
        session.onError = { [weak self] error in
            self?.onError?(error.errorDescription ?? "Recording failed.")
        }
        session.onStateChange = { [weak self] state in
            guard let self else { return }
            self.onStateChange?(state, self.currentMeeting)
        }

        do {
            let mode = try session.start()
            try store.updateMeeting(id: meeting.id) { $0.captureMode = mode }
        } catch {
            try? store.deleteMeeting(id: meeting.id)
            throw error
        }

        for warning in session.warnings { onWarning?(warning) }

        lock.lock()
        self.session = session
        var stored = meeting
        stored.captureMode = session.captureMode
        activeMeeting = stored
        lock.unlock()

        startLiveTranscription(meeting: stored, session: session)
        Log.info(.app, "recording started: \(meeting.id)")
        return stored
    }

    private func startLiveTranscription(meeting: Meeting, session: CaptureSession) {
        guard preferences.liveTranscriptionEnabled else { return }
        let store = self.store
        let meetingID = meeting.id
        let channels: Set<Channel>
        switch session.captureMode {
        case .full: channels = [.me, .them]
        case .micOnly: channels = [.me]
        case .systemOnly: channels = [.them]
        case .none: channels = []
        }
        guard !channels.isEmpty else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                let engine = try await self.engineProvider()
                // FR-22 / FR-25: a missing model must not block recording; the meeting
                // simply transcribes later and the panel says so.
                guard await engine.isAvailable else {
                    self.onWarning?(
                        "Transcription will run after the model finishes downloading.")
                    return
                }
                try await engine.prepare()

                let transcriber = RollingTranscriber(
                    engine: engine, engineID: engine.id, activeChannels: channels)
                await transcriber.setUpdateHandler { [weak self] update in
                    guard let self else { return }
                    let segments = update.committed.map {
                        $0.asSegment(meetingId: meetingID, engine: engine.id)
                    }
                    if !segments.isEmpty {
                        // Never silent: losing transcript text is exactly the failure a
                        // user cannot detect for themselves.
                        do {
                            try store.appendSegments(meetingId: meetingID, segments: segments)
                        } catch {
                            Log.error(
                                .transcription,
                                "live transcript write failed, \(segments.count) segments lost: \(error)")
                            self.onWarning?(
                                "Some transcript lines could not be saved. The recording is unaffected and can be transcribed again afterwards.")
                        }
                    }
                    self.onLiveTranscript?(segments, update.provisional)
                }
                await transcriber.start()

                self.lock.lock()
                self.rollingTranscriber = transcriber
                self.lock.unlock()
                session.rollingTranscriber = transcriber
            } catch {
                Log.error(.transcription, "live transcription unavailable: \(error)")
                self.onWarning?(
                    "Live transcription isn't running for this meeting. It will be transcribed when the recording ends.")
            }
        }
    }

    // MARK: - Notes, highlights, pause

    public func addNote(text: String) throws -> Note? {
        guard let meeting = currentMeeting else { return nil }
        return try store.addNote(
            Note(meetingId: meeting.id, offsetMS: elapsedMS, text: text))
    }

    @discardableResult
    public func upsertLiveNote(id: Int64?, text: String) throws -> Int64? {
        guard let meeting = currentMeeting else { return nil }
        return try store.upsertNote(
            id: id, meetingId: meeting.id, offsetMS: elapsedMS, text: text)
    }

    @discardableResult
    public func addHighlight() throws -> Highlight? {
        guard let meeting = currentMeeting else { return nil }
        let highlight = try store.addHighlight(
            Highlight(meetingId: meeting.id, offsetMS: elapsedMS))
        Log.info(.app, "highlight at \(elapsedMS)ms")
        return highlight
    }

    public func pause(reason: Gap.Reason = .paused) {
        session?.pause(reason: reason)
    }

    public func resume() throws {
        try session?.resume()
    }

    // MARK: - Stop

    /// Stops capture, assembles the recording, finalizes the transcript, and kicks off
    /// summarization. Each stage is independently recoverable (NFR-13).
    @discardableResult
    public func stopRecording() throws -> String? {
        lock.lock()
        guard let session, let meeting = activeMeeting else {
            lock.unlock()
            return nil
        }
        let transcriber = rollingTranscriber
        self.session = nil
        self.rollingTranscriber = nil
        activeMeeting = nil
        lock.unlock()

        let result = try session.stop()
        let meetingID = meeting.id

        Task { [weak self] in
            guard let self else { return }
            await self.finishMeeting(
                meetingID: meetingID, result: result, transcriber: transcriber)
        }
        return meetingID
    }

    private func finishMeeting(
        meetingID: String,
        result: CaptureSession.StopResult,
        transcriber: RollingTranscriber?
    ) async {
        // 1. Drain the live transcriber's provisional tail into final segments.
        var liveSegmentCount = 0
        if let transcriber {
            let tail = await transcriber.finish()
            let engineID = await transcriber.engineIdentifier()
            if !tail.isEmpty {
                let segments = tail.map { $0.asSegment(meetingId: meetingID, engine: engineID) }
                do {
                    try store.appendSegments(meetingId: meetingID, segments: segments)
                } catch {
                    Log.error(.transcription, "final transcript write failed: \(error)")
                }
            }
            liveSegmentCount = ((try? store.segments(meetingId: meetingID)) ?? []).count
        }

        // 2. Assemble the chunks into one Opus recording (FR-12, FR-17).
        var audioPath: String?
        var durationMS = result.durationMS
        if result.chunkCount > 0 {
            let destination = AppPaths.recordingsDirectory
                .appendingPathComponent("\(meetingID).\(ChunkAssembler.audioFileExtension)")
            do {
                let assembly = try ChunkAssembler.assemble(
                    chunksDirectory: result.chunksDirectory, destination: destination)
                audioPath = assembly.url.path
                durationMS = max(durationMS, assembly.durationMS)
                try? FileManager.default.removeItem(at: result.chunksDirectory)
                Log.info(
                    .capture,
                    "assembled \(assembly.chunkCount) chunks -> \(assembly.byteCount / 1024) KB")
            } catch {
                Log.error(.capture, "assembly failed: \(error)")
                onError?("The recording could not be assembled. The raw chunks were kept.")
            }
        }

        try? store.updateMeeting(id: meetingID) {
            $0.endedAt = Date()
            $0.durationMS = durationMS
            $0.audioPath = audioPath
            $0.captureMode = result.captureMode
            // Live transcription already produced the transcript; otherwise it stays
            // pending and the deferred queue picks it up (FR-25).
            if liveSegmentCount > 0 {
                $0.transcriptionStatus = .complete
            }
        }

        if liveSegmentCount > 0 {
            await transcriptionService.applyAudioRetention(meetingID: meetingID)
        } else {
            await transcriptionService.processQueue()
        }

        onMeetingReady?(meetingID)

        // 3. Summarize (FR-33). Dispatch happens immediately after the meeting ends (NFR-7).
        if preferences.isSummarizationConfigured {
            await summarizationService.summarize(meetingID: meetingID)
        }
    }

    /// FR-16: discard removes audio, partial transcript, and notes, and creates no entry.
    public func discardRecording() {
        lock.lock()
        let session = self.session
        let meeting = activeMeeting
        let transcriber = rollingTranscriber
        self.session = nil
        self.rollingTranscriber = nil
        activeMeeting = nil
        lock.unlock()

        Task { await transcriber?.cancel() }
        session?.discard()
        if let meeting {
            try? store.deleteMeeting(id: meeting.id)
            Log.info(.app, "recording discarded: \(meeting.id)")
        }
        onStateChange?(.idle, nil)
    }

    // MARK: - Recovery (NFR-12)

    public struct RecoveredRecording: Sendable, Equatable {
        public var meetingID: String
        public var chunkCount: Int
        public var durationMS: Int
    }

    /// After an unclean exit, any chunk directory left on disk is an interrupted
    /// recording. Each is reassembled into a valid meeting and queued for transcription.
    @discardableResult
    public func recoverInterruptedRecordings() -> [RecoveredRecording] {
        let root = AppPaths.chunksDirectory
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey])
        else { return [] }

        var recovered: [RecoveredRecording] = []
        for directory in entries {
            let meetingID = directory.lastPathComponent
            let chunks = ChunkWriter.chunkURLs(in: directory)
            guard !chunks.isEmpty else {
                try? FileManager.default.removeItem(at: directory)
                continue
            }

            let destination = AppPaths.recordingsDirectory
                .appendingPathComponent("\(meetingID).\(ChunkAssembler.audioFileExtension)")
            guard
                let assembly = try? ChunkAssembler.assemble(
                    chunksDirectory: directory, destination: destination)
            else {
                Log.error(.capture, "could not recover \(meetingID)")
                continue
            }

            if (try? store.meeting(id: meetingID)) == nil {
                let meeting = Meeting(
                    id: meetingID,
                    startedAt: (try? directory.resourceValues(forKeys: [.creationDateKey]))?
                        .creationDate ?? Date(),
                    endedAt: Date(),
                    title: "Recovered meeting",
                    transcriptionStatus: .pending,
                    summaryStatus: preferences.isSummarizationConfigured ? .pending : .notConfigured,
                    durationMS: assembly.durationMS)
                try? store.save(meeting)
            }

            try? store.updateMeeting(id: meetingID) {
                $0.audioPath = assembly.url.path
                $0.durationMS = max($0.durationMS, assembly.durationMS)
                if $0.endedAt == nil { $0.endedAt = Date() }
                // A partial live transcript may exist; the deferred pass replaces it
                // with a full-file transcription of the recovered audio.
                $0.transcriptionStatus = .pending
            }

            try? FileManager.default.removeItem(at: directory)
            recovered.append(
                RecoveredRecording(
                    meetingID: meetingID,
                    chunkCount: assembly.chunkCount,
                    durationMS: assembly.durationMS))
            Log.info(.app, "recovered interrupted recording \(meetingID)")
        }
        return recovered
    }

    /// Runs the deferred queues: pending transcriptions first, then pending summaries.
    public func drainQueues() {
        Task { [weak self] in
            guard let self else { return }
            await self.transcriptionService.processQueue()
            await self.summarizationService.processQueue()
        }
    }

    /// FR-46: daily maintenance pass for the retention policy.
    public func runMaintenance() {
        let days = preferences.audioRetentionDays
        guard days > 0 else { return }
        let pruned = (try? store.pruneAudio(olderThan: Double(days) * 86_400)) ?? []
        if !pruned.isEmpty {
            Log.info(.storage, "retention pass removed audio for \(pruned.count) meetings")
        }
    }
}
