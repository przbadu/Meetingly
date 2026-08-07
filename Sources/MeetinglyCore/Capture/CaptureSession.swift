import AVFoundation
import CoreAudio
import Foundation

public enum CaptureState: String, Sendable, Equatable {
    case idle
    case starting
    case recording
    case paused
    case stopping
}

public struct CaptureTarget: Sendable, Equatable {
    public var processObjectID: AudioObjectID?
    public var bundleID: String?
    public var appName: String?

    public init(processObjectID: AudioObjectID? = nil, bundleID: String? = nil, appName: String? = nil) {
        self.processObjectID = processObjectID
        self.bundleID = bundleID
        self.appName = appName
    }

    public static let system = CaptureTarget(appName: "System audio")
}

/// Owns one recording end to end: starts both sources, places their audio on a common
/// timeline, writes crash-safe chunks, and feeds the live transcriber.
///
/// Everything here is degradation-aware: either source can be missing (FR-10, FR-11)
/// and the session still records what it can, reporting the mode it ended up in.
public final class CaptureSession: @unchecked Sendable {
    public let meetingID: String
    public let target: CaptureTarget
    public private(set) var state: CaptureState = .idle
    public private(set) var captureMode: CaptureMode = .none
    /// Non-fatal problems worth surfacing as a banner rather than an error (FR-10, FR-11).
    public private(set) var warnings: [String] = []

    private let mixerRate: Double = 48_000
    private let transcriptionRate: Double = 16_000

    private let microphone = MicrophoneRecorder()
    private let tap = ProcessTapRecorder()
    private var mixer: TimelineMixer
    private var writer: ChunkWriter?
    private let chunksDirectory: URL

    private var micResampler: LinearResampler?
    private var tapResampler: LinearResampler?
    private var micTranscriptionResampler: LinearResampler?
    private var tapTranscriptionResampler: LinearResampler?

    private var startHostTime: UInt64 = 0
    /// Frames of the timeline skipped by pauses, so meeting-timeline offsets stay
    /// equal to elapsed *recorded* time (PRD 10.5 defines note offsets that way).
    private var pausedFrames: Int = 0
    private var pauseStartedAt: Date?

    private let stateLock = NSLock()
    private var drainTimer: DispatchSourceTimer?
    private let drainQueue = DispatchQueue(label: "com.meetingly.capture.drain", qos: .userInitiated)

    public var rollingTranscriber: RollingTranscriber?

    /// Frames delivered by each source. These make "the recording came out empty"
    /// diagnosable - the usual cause is a TCC grant that no longer applies to the
    /// running binary, which looks identical to working capture until you count frames.
    ///
    /// Each counter is written only by its own source's audio thread and read for
    /// display, so no lock is taken on the realtime path.
    public private(set) var micFramesIngested = 0
    public private(set) var tapFramesIngested = 0
    public var mixerWatermark: Int { mixer.watermark }
    public var mixerDrained: Int { mixer.drainedFrames }

    // MARK: - Callbacks

    public var onLevel: ((Float) -> Void)?
    public var onStateChange: ((CaptureState) -> Void)?
    public var onError: ((CaptureError) -> Void)?
    public var onGap: ((Gap) -> Void)?
    /// Elapsed recorded milliseconds, ticked once per second for the menu bar timer.
    public var onElapsed: ((Int) -> Void)?

    public init(meetingID: String, target: CaptureTarget, chunksDirectory: URL? = nil) {
        self.meetingID = meetingID
        self.target = target
        self.chunksDirectory = chunksDirectory ?? AppPaths.meetingChunksDirectory(meetingID)
        self.mixer = TimelineMixer(sampleRate: 48_000)
    }

    public var elapsedMS: Int {
        guard let writer else { return 0 }
        return Int(writer.durationSeconds * 1000)
    }

    public var chunksURL: URL { chunksDirectory }

    // MARK: - Lifecycle

    public struct StartOptions: Sendable {
        public var captureMicrophone: Bool
        public var captureSystemAudio: Bool
        public var enableVoiceProcessing: Bool

        public init(
            captureMicrophone: Bool = true,
            captureSystemAudio: Bool = true,
            enableVoiceProcessing: Bool = true
        ) {
            self.captureMicrophone = captureMicrophone
            self.captureSystemAudio = captureSystemAudio
            self.enableVoiceProcessing = enableVoiceProcessing
        }
    }

    @discardableResult
    public func start(options: StartOptions = StartOptions()) throws -> CaptureMode {
        stateLock.lock()
        guard state == .idle else {
            stateLock.unlock()
            return captureMode
        }
        state = .starting
        stateLock.unlock()
        onStateChange?(.starting)

        // FR-12: refuse to start into a nearly full disk rather than fail mid-meeting.
        if DiskSpace.availableBytes() < 200 * 1024 * 1024 {
            setState(.idle)
            throw CaptureError.diskFull
        }

        try FileManager.default.createDirectory(at: chunksDirectory, withIntermediateDirectories: true)
        let writer = try ChunkWriter(directory: chunksDirectory, sampleRate: mixerRate)
        self.writer = writer

        startHostTime = HostClock.now()
        warnings = []

        var hasMic = false
        var hasTap = false

        if options.captureSystemAudio {
            do {
                tap.onSamples = { [weak self] samples, hostTime in
                    self?.ingest(samples, channel: .them, hostTime: hostTime)
                }
                try tap.start(
                    configuration: .resolving(
                        processObjectID: target.processObjectID, bundleID: target.bundleID))
                tapResampler = LinearResampler(inputRate: tap.sampleRate, outputRate: mixerRate)
                tapTranscriptionResampler = LinearResampler(
                    inputRate: tap.sampleRate, outputRate: transcriptionRate)
                hasTap = true
            } catch {
                let message =
                    (error as? CaptureError)?.errorDescription
                    ?? "System audio could not be captured."
                warnings.append(
                    "Other participants aren't being recorded. \(message)")
                Log.error(.capture, "process tap unavailable: \(message)")
            }
        }

        if options.captureMicrophone {
            do {
                microphone.onSamples = { [weak self] samples, hostTime in
                    self?.ingest(samples, channel: .me, hostTime: hostTime)
                }
                microphone.onLevel = { [weak self] level in self?.onLevel?(level) }
                microphone.onDeviceChanged = { [weak self] in
                    self?.markGap(reason: .deviceChange, durationMS: 500)
                }
                try microphone.start(enableVoiceProcessing: options.enableVoiceProcessing)
                micResampler = LinearResampler(inputRate: microphone.sampleRate, outputRate: mixerRate)
                micTranscriptionResampler = LinearResampler(
                    inputRate: microphone.sampleRate, outputRate: transcriptionRate)
                hasMic = true
            } catch {
                warnings.append(
                    "Your own voice isn't being recorded. Grant Microphone access in System Settings > Privacy & Security > Microphone.")
                Log.error(.capture, "microphone unavailable: \(error)")
            }
        }

        guard hasMic || hasTap else {
            tap.stop()
            microphone.stop()
            self.writer = nil
            setState(.idle)
            throw CaptureError.noAudioSources
        }

        mixer = TimelineMixer(sampleRate: mixerRate, hasLeft: hasMic, hasRight: hasTap)
        captureMode =
            hasMic && hasTap ? .full : (hasMic ? .micOnly : .systemOnly)

        startDrainTimer()
        setState(.recording)
        Log.info(.capture, "capture started mode=\(captureMode.rawValue) target=\(target.bundleID ?? "system")")
        return captureMode
    }

    private func setState(_ newState: CaptureState) {
        stateLock.lock()
        state = newState
        stateLock.unlock()
        onStateChange?(newState)
    }

    private func startDrainTimer() {
        let timer = DispatchSource.makeTimerSource(queue: drainQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.drain() }
        timer.resume()
        drainTimer = timer
    }

    /// Places one source's buffer on the shared timeline.
    private func ingest(_ samples: [Float], channel: Channel, hostTime: UInt64) {
        stateLock.lock()
        let currentState = state
        let paused = pausedFrames
        stateLock.unlock()
        guard currentState == .recording else { return }

        switch channel {
        case .me: micFramesIngested += samples.count
        case .them: tapFramesIngested += samples.count
        }

        let elapsed = HostClock.seconds(from: startHostTime, to: hostTime)
        let rawFrame = Int(elapsed * mixerRate)
        let frame = max(0, rawFrame - paused)

        let mixerSamples: [Float]
        switch channel {
        case .me: mixerSamples = micResampler?.resample(samples) ?? samples
        case .them: mixerSamples = tapResampler?.resample(samples) ?? samples
        }
        mixer.append(mixerSamples, channel: channel, atFrame: frame)

        if let transcriber = rollingTranscriber {
            let resampler = channel == .me ? micTranscriptionResampler : tapTranscriptionResampler
            let speechSamples = resampler?.resample(samples) ?? samples
            let speechFrame = Int(Double(frame) / mixerRate * transcriptionRate)
            Task { await transcriber.append(speechSamples, channel: channel, atFrame: speechFrame) }
        }
    }

    /// Moves everything both channels agree on from the mixer into a chunk file.
    private func drain() {
        guard let writer else { return }
        stateLock.lock()
        let currentState = state
        stateLock.unlock()
        guard currentState == .recording else { return }

        guard let chunk = mixer.drain() else { return }
        do {
            try writer.write(chunk)
            onElapsed?(Int(writer.durationSeconds * 1000))
        } catch {
            Log.error(.capture, "chunk write failed: \(error)")
            // A write failure is almost always a full disk; stop cleanly and keep
            // everything already finalized (FR-12).
            onError?(.diskFull)
            _ = try? stop()
        }

        if DiskSpace.availableBytes() < 100 * 1024 * 1024 {
            Log.error(.capture, "disk nearly full; stopping capture")
            onError?(.diskFull)
            _ = try? stop()
        }
    }

    // MARK: - Pause / resume (FR-14, FR-15)

    public func pause(reason: Gap.Reason = .paused) {
        stateLock.lock()
        guard state == .recording else {
            stateLock.unlock()
            return
        }
        state = .paused
        pauseStartedAt = Date()
        stateLock.unlock()

        drain()
        microphone.stop()
        tap.stop()
        writer?.flush()
        onStateChange?(.paused)
        Log.info(.capture, "capture paused (\(reason.rawValue))")
    }

    public func resume() throws {
        stateLock.lock()
        guard state == .paused else {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        let gapSeconds = pauseStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        markGap(reason: .paused, durationMS: Int(gapSeconds * 1000))

        // Advance the paused-frame offset so timeline positions keep tracking
        // recorded time rather than wall-clock time.
        stateLock.lock()
        pausedFrames += Int(gapSeconds * mixerRate)
        pauseStartedAt = nil
        state = .recording
        stateLock.unlock()

        if captureMode == .full || captureMode == .systemOnly {
            try? tap.start(
                configuration: .resolving(
                    processObjectID: target.processObjectID, bundleID: target.bundleID))
        }
        if captureMode == .full || captureMode == .micOnly {
            try microphone.start()
        }
        onStateChange?(.recording)
        Log.info(.capture, "capture resumed after \(Int(gapSeconds))s")
    }

    private func markGap(reason: Gap.Reason, durationMS: Int) {
        guard durationMS > 0 else { return }
        onGap?(
            Gap(
                meetingId: meetingID,
                offsetMS: elapsedMS,
                durationMS: durationMS,
                reason: reason))
    }

    // MARK: - Stop

    public struct StopResult: Sendable {
        public var chunksDirectory: URL
        public var durationMS: Int
        public var captureMode: CaptureMode
        public var chunkCount: Int
    }

    @discardableResult
    public func stop() throws -> StopResult {
        stateLock.lock()
        guard state == .recording || state == .paused || state == .starting else {
            stateLock.unlock()
            return StopResult(
                chunksDirectory: chunksDirectory,
                durationMS: elapsedMS,
                captureMode: captureMode,
                chunkCount: ChunkWriter.chunkURLs(in: chunksDirectory).count)
        }
        state = .stopping
        stateLock.unlock()
        onStateChange?(.stopping)

        drainTimer?.cancel()
        drainTimer = nil

        microphone.teardown()
        tap.stop()

        if let chunk = mixer.flush(), let writer {
            try? writer.write(chunk)
        }
        writer?.close()
        let duration = elapsedMS
        let chunkCount = ChunkWriter.chunkURLs(in: chunksDirectory).count
        writer = nil

        setState(.idle)
        Log.info(.capture, "capture stopped duration=\(duration)ms chunks=\(chunkCount)")

        return StopResult(
            chunksDirectory: chunksDirectory,
            durationMS: duration,
            captureMode: captureMode,
            chunkCount: chunkCount)
    }

    /// FR-16: discard removes every trace immediately.
    public func discard() {
        _ = try? stop()
        try? FileManager.default.removeItem(at: chunksDirectory)
        Log.info(.capture, "capture discarded")
    }
}
