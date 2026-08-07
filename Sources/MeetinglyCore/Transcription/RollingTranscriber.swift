import Foundation

/// Live transcription during the meeting (PRD 10.3): audio is kept in a ring buffer and
/// every few seconds the engine transcribes the trailing window of each channel
/// independently. Overlapping outputs are stabilized by agreement between successive
/// passes, so committed text is final while the tail stays provisional.
///
/// The two channels are transcribed independently, which is what makes "You vs Others"
/// attribution free (FR-28).
public actor RollingTranscriber {
    public struct Update: Sendable {
        /// Segments newly promoted to final and safe to persist.
        public var committed: [TranscriptSegment]
        /// The current provisional tail per channel, for the live view only.
        public var provisional: [Channel: String]
    }

    private let engine: any TranscriptionEngine
    private let engineID: String
    /// Seconds of audio in each rolling pass. PRD 10.3 specifies 20-30 s.
    private let windowSeconds: Double
    /// How often a pass runs. Bounded by NFR-6 (utterance visible within 5 s p95).
    private let intervalSeconds: Double
    private let sampleRate: Double

    private var buffers: [Channel: [Float]] = [.me: [], .them: []]
    /// Absolute frame index of `buffers[channel][0]`.
    private var bufferBase: [Channel: Int] = [.me: 0, .them: 0]
    private var stabilizers: [Channel: TranscriptStabilizer] = [
        .me: TranscriptStabilizer(), .them: TranscriptStabilizer(),
    ]
    private var carryOver: [Channel: [TimedWord]] = [.me: [], .them: []]

    private var activeChannels: Set<Channel>
    private var lastPassEnd: [Channel: Int] = [.me: 0, .them: 0]
    private var isRunning = false
    private var pumpTask: Task<Void, Never>?

    public private(set) var provisionalText: [Channel: String] = [.me: "", .them: ""]

    /// Delivered whenever a pass produces newly final segments or a changed tail.
    public var onUpdate: (@Sendable (Update) -> Void)?

    public init(
        engine: any TranscriptionEngine,
        engineID: String,
        activeChannels: Set<Channel> = [.me, .them],
        sampleRate: Double = 16_000,
        windowSeconds: Double = 24,
        intervalSeconds: Double = 3
    ) {
        self.engine = engine
        self.engineID = engineID
        self.activeChannels = activeChannels
        self.sampleRate = sampleRate
        self.windowSeconds = windowSeconds
        self.intervalSeconds = intervalSeconds
    }

    public func setUpdateHandler(_ handler: @escaping @Sendable (Update) -> Void) {
        onUpdate = handler
    }

    /// Feeds 16 kHz mono samples for one channel, positioned on the meeting timeline.
    public func append(_ samples: [Float], channel: Channel, atFrame frame: Int) {
        guard activeChannels.contains(channel), !samples.isEmpty else { return }
        var buffer = buffers[channel] ?? []
        if buffer.isEmpty {
            // Anchor an empty buffer at the incoming frame rather than padding back to
            // zero, so a recording started mid-meeting carries correct timeline offsets
            // without retaining minutes of silence.
            bufferBase[channel] = frame
        }
        let base = bufferBase[channel] ?? 0
        let offset = frame - base
        if offset > buffer.count {
            buffer.append(contentsOf: repeatElement(0, count: offset - buffer.count))
        }
        if offset < 0 {
            // Older than what is retained; nothing useful to do with it.
            return
        }
        buffer.append(contentsOf: samples)
        buffers[channel] = buffer
        trim(channel: channel)
    }

    /// Keeps only what a pass could still need, so memory stays flat over a long meeting (NFR-14).
    private func trim(channel: Channel) {
        guard var buffer = buffers[channel] else { return }
        let retain = Int(windowSeconds * 2 * sampleRate)
        guard buffer.count > retain else { return }
        let drop = buffer.count - retain
        buffer.removeFirst(drop)
        buffers[channel] = buffer
        bufferBase[channel] = (bufferBase[channel] ?? 0) + drop
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        pumpTask = Task { [weak self] in
            guard let self else { return }
            while await self.isRunningNow() {
                try? await Task.sleep(nanoseconds: UInt64(self.intervalSecondsValue() * 1_000_000_000))
                guard !Task.isCancelled else { break }
                await self.runPass()
            }
        }
    }

    private func isRunningNow() -> Bool { isRunning }
    private func intervalSecondsValue() -> Double { intervalSeconds }

    /// One rolling pass over every active channel.
    public func runPass() async {
        var committed: [TranscriptSegment] = []
        for channel in activeChannels.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let window = makeWindow(channel: channel) else { continue }
            let words: [TimedWord]
            do {
                words = try await requestWords(window)
            } catch {
                Log.debug(.transcription, "rolling pass failed on \(channel.rawValue): \(error)")
                continue
            }
            guard !words.isEmpty else { continue }

            let stabilizer = stabilizers[channel] ?? TranscriptStabilizer()
            let ingestion = stabilizer.ingest(words)
            stabilizers[channel] = stabilizer

            provisionalText[channel] = ingestion.provisional.map(\.text).joined(separator: " ")

            if !ingestion.newlyCommitted.isEmpty {
                let (segments, remainder) = SegmentBuilder.build(
                    words: ingestion.newlyCommitted,
                    channel: channel,
                    carryOver: carryOver[channel] ?? [])
                carryOver[channel] = remainder
                committed.append(contentsOf: segments)
            }
        }

        guard !committed.isEmpty || !provisionalText.values.joined().isEmpty else { return }
        onUpdate?(Update(committed: committed, provisional: provisionalText))
    }

    private func requestWords(_ window: AudioWindow) async throws -> [TimedWord] {
        if let parakeet = engine as? ParakeetEngine {
            return try await parakeet.words(window)
        }
        if #available(macOS 26.0, *), let speech = engine as? SpeechAnalyzerEngine {
            return try await speech.words(window)
        }
        // Engines without word timings still contribute text; the whole segment is
        // treated as one word-like unit so agreement still works.
        let segments = try await engine.transcribe(window)
        return segments.map { TimedWord(text: $0.text, startMS: $0.startMS, endMS: $0.endMS) }
    }

    private func makeWindow(channel: Channel) -> AudioWindow? {
        guard let buffer = buffers[channel], !buffer.isEmpty else { return nil }
        let base = bufferBase[channel] ?? 0
        let endFrame = base + buffer.count
        let windowFrames = Int(windowSeconds * sampleRate)
        let startFrame = max(base, endFrame - windowFrames)

        // Skip a pass when too little new audio arrived to be worth the compute.
        let minimumNewFrames = Int(0.8 * sampleRate)
        if endFrame - (lastPassEnd[channel] ?? 0) < minimumNewFrames { return nil }
        lastPassEnd[channel] = endFrame

        let sliceStart = startFrame - base
        guard sliceStart >= 0, sliceStart < buffer.count else { return nil }
        let samples = Array(buffer[sliceStart...])
        guard samples.count >= Int(sampleRate) else { return nil }

        return AudioWindow(
            samples: samples,
            sampleRate: sampleRate,
            channel: channel,
            startMS: Int(Double(startFrame) / sampleRate * 1000))
    }

    /// End of meeting: run one last pass, then commit whatever is still provisional
    /// since there will be no further pass to agree with.
    public func finish() async -> [TranscriptSegment] {
        isRunning = false
        pumpTask?.cancel()
        pumpTask = nil

        // A final pass with the minimum-new-audio gate lifted.
        for channel in activeChannels { lastPassEnd[channel] = 0 }
        await runPass()

        var segments: [TranscriptSegment] = []
        for channel in activeChannels.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let stabilizer = stabilizers[channel] else { continue }
            let tail = stabilizer.finalizeTail()
            let words = (carryOver[channel] ?? []) + tail
            carryOver[channel] = []
            segments.append(contentsOf: SegmentBuilder.drain(words: words, channel: channel))
            provisionalText[channel] = ""
        }
        return segments
    }

    public func cancel() {
        isRunning = false
        pumpTask?.cancel()
        pumpTask = nil
    }

    public func engineIdentifier() -> String { engineID }
}
