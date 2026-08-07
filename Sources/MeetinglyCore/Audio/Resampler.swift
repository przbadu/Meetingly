import Foundation

/// Stateful linear resampler used where audio crosses a rate boundary: the mic and the
/// process tap can run at different rates, and the transcription engines want 16 kHz.
///
/// Linear interpolation is adequate for speech at these ratios and, unlike
/// `AVAudioConverter`, carries no per-call setup cost on the realtime path. It keeps a
/// one-sample tail between calls so consecutive buffers join without a click.
public final class LinearResampler {
    public let inputRate: Double
    public let outputRate: Double

    private var previousSample: Float = 0
    private var hasPrevious = false
    /// Fractional read position carried between calls.
    private var position: Double = 0

    public init(inputRate: Double, outputRate: Double) {
        self.inputRate = inputRate
        self.outputRate = outputRate
    }

    public var isPassthrough: Bool { abs(inputRate - outputRate) < 0.5 }

    public func resample(_ input: [Float]) -> [Float] {
        guard !input.isEmpty else { return [] }
        if isPassthrough { return input }

        let ratio = inputRate / outputRate
        // Work in a frame that includes the carried sample at index -1.
        var output: [Float] = []
        output.reserveCapacity(Int(Double(input.count) / ratio) + 2)

        func sample(at index: Int) -> Float {
            if index < 0 { return hasPrevious ? previousSample : input[0] }
            if index >= input.count { return input[input.count - 1] }
            return input[index]
        }

        var readPosition = position
        while readPosition < Double(input.count) {
            let base = Int(floor(readPosition))
            let fraction = Float(readPosition - Double(base))
            let lower = sample(at: base)
            let upper = sample(at: base + 1)
            output.append(lower + (upper - lower) * fraction)
            readPosition += ratio
        }

        position = readPosition - Double(input.count)
        previousSample = input[input.count - 1]
        hasPrevious = true
        return output
    }

    public func reset() {
        previousSample = 0
        hasPrevious = false
        position = 0
    }
}
