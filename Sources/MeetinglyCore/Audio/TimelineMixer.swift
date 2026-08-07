import Foundation

/// Interleaves the two capture sources onto one stereo timeline: microphone on the
/// left channel, process tap on the right (PRD 10.1). Attribution is then a channel
/// lookup rather than diarization.
///
/// The two sources arrive asynchronously, at different buffer sizes, and either can
/// stall or be absent entirely (denied permission, failed tap). The mixer places every
/// buffer at its absolute frame position on the meeting timeline and fills anything
/// missing with silence, so a stalled or absent source can never shift the other one
/// out of sync.
///
/// This type is deliberately free of CoreAudio so its behavior is exercised directly
/// in tests.
public final class TimelineMixer {
    public let sampleRate: Double
    /// Frames of lag tolerated before a channel is treated as silent and drained past.
    /// Bounds the gap introduced by a mid-recording device switch (FR-9: under 2 s).
    public let maxLagFrames: Int

    private var left = ChannelBuffer()
    private var right = ChannelBuffer()

    /// Frames already handed to the writer.
    public private(set) var drainedFrames: Int = 0

    /// Which sources this session actually has, which decides the drain watermark.
    public var hasLeft: Bool
    public var hasRight: Bool

    public init(
        sampleRate: Double = 48_000,
        hasLeft: Bool = true,
        hasRight: Bool = true,
        maxLagSeconds: Double = 1.5
    ) {
        self.sampleRate = sampleRate
        self.hasLeft = hasLeft
        self.hasRight = hasRight
        self.maxLagFrames = Int(maxLagSeconds * sampleRate)
    }

    private struct ChannelBuffer {
        /// Absolute frame index of `samples[0]`.
        var baseFrame: Int = 0
        var samples: [Float] = []
        /// Highest absolute frame index written + 1.
        var writtenThrough: Int = 0

        mutating func write(_ incoming: [Float], at frame: Int) {
            guard !incoming.isEmpty else { return }
            // Ignore anything that lands entirely before what was already drained away.
            let start = max(frame, baseFrame)
            let skip = start - frame
            guard skip < incoming.count else { return }
            let slice = Array(incoming[skip...])

            let offset = start - baseFrame
            let required = offset + slice.count
            if samples.count < required {
                samples.append(contentsOf: repeatElement(0, count: required - samples.count))
            }
            for (index, value) in slice.enumerated() {
                // Sum rather than overwrite: overlapping writes from a device switch
                // blend instead of clipping one source out.
                let position = offset + index
                samples[position] = samples[position] == 0 ? value : (samples[position] + value) * 0.5
            }
            writtenThrough = max(writtenThrough, start + slice.count)
        }

        mutating func take(through frame: Int) -> [Float] {
            let count = max(0, frame - baseFrame)
            guard count > 0 else { return [] }
            if samples.count < count {
                samples.append(contentsOf: repeatElement(0, count: count - samples.count))
            }
            let taken = Array(samples[0..<count])
            samples.removeFirst(count)
            baseFrame = frame
            writtenThrough = max(writtenThrough, frame)
            return taken
        }
    }

    /// Absolute frame index for a sample arriving `elapsedSeconds` after capture started.
    public func frameIndex(forElapsed elapsedSeconds: Double) -> Int {
        max(0, Int((elapsedSeconds * sampleRate).rounded()))
    }

    public func append(_ samples: [Float], channel: Channel, atFrame frame: Int) {
        switch channel {
        case .me: left.write(samples, at: frame)
        case .them: right.write(samples, at: frame)
        }
    }

    public func append(_ samples: [Float], channel: Channel, elapsedSeconds: Double) {
        append(samples, channel: channel, atFrame: frameIndex(forElapsed: elapsedSeconds))
    }

    /// The frame both channels have caught up to, with a lag cap so one stalled source
    /// does not hold up the recording.
    public var watermark: Int {
        let leftMark = hasLeft ? left.writtenThrough : Int.max
        let rightMark = hasRight ? right.writtenThrough : Int.max
        let agreed = min(leftMark, rightMark)
        if agreed == Int.max {
            // Neither source is configured; nothing to drain.
            return drainedFrames
        }
        let leading = max(hasLeft ? left.writtenThrough : 0, hasRight ? right.writtenThrough : 0)
        return max(agreed, leading - maxLagFrames)
    }

    public struct StereoChunk: Sendable, Equatable {
        /// Interleaved L,R,L,R… ready for an AVAudioFile write.
        public var interleaved: [Float]
        public var left: [Float]
        public var right: [Float]
        public var startFrame: Int
        public var frameCount: Int

        public init(interleaved: [Float], left: [Float], right: [Float], startFrame: Int, frameCount: Int) {
            self.interleaved = interleaved
            self.left = left
            self.right = right
            self.startFrame = startFrame
            self.frameCount = frameCount
        }
    }

    /// Produces everything both channels have agreed on since the last drain.
    @discardableResult
    public func drain() -> StereoChunk? {
        drain(through: watermark)
    }

    /// Drains explicitly up to `frame`, used at end of capture to flush the tail.
    @discardableResult
    public func drain(through frame: Int) -> StereoChunk? {
        let target = max(frame, drainedFrames)
        let count = target - drainedFrames
        guard count > 0 else { return nil }

        let leftSamples = left.take(through: target)
        let rightSamples = right.take(through: target)
        let leftPadded = pad(leftSamples, to: count)
        let rightPadded = pad(rightSamples, to: count)

        var interleaved = [Float](repeating: 0, count: count * 2)
        for index in 0..<count {
            interleaved[index * 2] = leftPadded[index]
            interleaved[index * 2 + 1] = rightPadded[index]
        }

        let chunk = StereoChunk(
            interleaved: interleaved,
            left: leftPadded,
            right: rightPadded,
            startFrame: drainedFrames,
            frameCount: count)
        drainedFrames = target
        return chunk
    }

    /// End of capture: flush everything either source has written.
    @discardableResult
    public func flush() -> StereoChunk? {
        drain(through: max(left.writtenThrough, right.writtenThrough))
    }

    private func pad(_ samples: [Float], to count: Int) -> [Float] {
        if samples.count == count { return samples }
        if samples.count > count { return Array(samples[0..<count]) }
        return samples + [Float](repeating: 0, count: count - samples.count)
    }

    public func reset() {
        left = ChannelBuffer()
        right = ChannelBuffer()
        drainedFrames = 0
    }
}
