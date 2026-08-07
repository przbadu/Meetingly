import AVFoundation
import Foundation

/// Captures the user's own voice with `AVAudioEngine` on the default input device,
/// with voice processing enabled so echo cancellation removes speaker bleed when the
/// user is not wearing headphones (PRD 10.1).
public final class MicrophoneRecorder: @unchecked Sendable {
    public var onSamples: ((_ samples: [Float], _ hostTime: UInt64) -> Void)?
    /// Level meter for the notes panel and the onboarding mic test, 0...1.
    public var onLevel: ((Float) -> Void)?
    /// Fired when the input device changes mid-recording so the session can mark the
    /// bounded gap on the timeline (FR-9).
    public var onDeviceChanged: (() -> Void)?

    private var engine: AVAudioEngine?
    private var isRunning = false
    private var deviceObserver: NSObjectProtocol?
    private let lock = NSLock()

    public private(set) var sampleRate: Double = 48_000

    public init() {}

    public func start(enableVoiceProcessing: Bool = true) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !isRunning else { return }

        let engine = AVAudioEngine()
        let input = engine.inputNode

        if enableVoiceProcessing {
            // Voice processing is best-effort: some aggregate/virtual input devices
            // reject it, and a recording without echo cancellation beats no recording.
            do {
                try input.setVoiceProcessingEnabled(true)
            } catch {
                Log.info(.capture, "Voice processing unavailable on this input; continuing without it")
            }
        }

        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw CaptureError.engineStartFailed("the input device reported an empty format")
        }
        sampleRate = format.sampleRate

        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, time in
            self?.handle(buffer: buffer, time: time)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw CaptureError.engineStartFailed(error.localizedDescription)
        }

        self.engine = engine
        isRunning = true
        observeConfigurationChanges(engine)
        Log.info(.capture, "Microphone started (rate \(Int(sampleRate)) Hz, \(format.channelCount) ch)")
    }

    private func observeConfigurationChanges(_ engine: AVAudioEngine) {
        deviceObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Log.info(.capture, "Input configuration changed; following the new default device")
            self.onDeviceChanged?()
            self.restartAfterDeviceChange()
        }
    }

    /// FR-9: capture continues on the new device without user action, with the gap bounded.
    private func restartAfterDeviceChange() {
        lock.lock()
        let wasRunning = isRunning
        lock.unlock()
        guard wasRunning else { return }
        stop()
        // A short settle keeps CoreAudio from handing back the device that is going away.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.3) { [weak self] in
            try? self?.start()
        }
    }

    private func handle(buffer: AVAudioPCMBuffer, time: AVAudioTime) {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0, let channelData = buffer.floatChannelData else { return }

        var mono = [Float](repeating: 0, count: frameCount)
        let channels = Int(buffer.format.channelCount)
        if channels == 1 {
            mono.withUnsafeMutableBufferPointer { pointer in
                pointer.baseAddress!.update(from: channelData[0], count: frameCount)
            }
        } else {
            let scale = 1.0 / Float(channels)
            for frame in 0..<frameCount {
                var sum: Float = 0
                for channel in 0..<channels { sum += channelData[channel][frame] }
                mono[frame] = sum * scale
            }
        }

        if onLevel != nil {
            var peak: Float = 0
            for sample in mono { peak = max(peak, abs(sample)) }
            onLevel?(min(1, peak))
        }

        onSamples?(mono, time.hostTime)
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard isRunning else { return }
        isRunning = false
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        Log.info(.capture, "Microphone stopped")
    }

    public func teardown() {
        stop()
        if let deviceObserver {
            NotificationCenter.default.removeObserver(deviceObserver)
            self.deviceObserver = nil
        }
    }

    deinit {
        if let deviceObserver { NotificationCenter.default.removeObserver(deviceObserver) }
    }
}

public enum HostClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    public static func now() -> UInt64 { mach_absolute_time() }

    /// Converts a mach host-time delta into seconds. Both the mic tap and the process
    /// tap IOProc report host time, which is what puts them on one common clock.
    public static func seconds(from start: UInt64, to end: UInt64) -> Double {
        guard end >= start else { return 0 }
        let delta = end - start
        let nanoseconds = Double(delta) * Double(timebase.numer) / Double(timebase.denom)
        return nanoseconds / 1_000_000_000
    }
}
