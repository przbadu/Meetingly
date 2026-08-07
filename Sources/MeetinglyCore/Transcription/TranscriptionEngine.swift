import Foundation

public enum TranscriptionEngineID: String, CaseIterable, Sendable {
    case parakeet
    case speechAnalyzer

    public var displayName: String {
        switch self {
        case .parakeet: return "Parakeet TDT v3"
        case .speechAnalyzer: return "Apple Speech (system)"
        }
    }

    public var detail: String {
        switch self {
        case .parakeet:
            return "NVIDIA Parakeet running on Apple Silicon via Core ML. Fast, accurate, English. Downloads once (~600 MB)."
        case .speechAnalyzer:
            return "Apple's on-device speech framework. No app-managed download - macOS fetches its assets on first use. Multilingual."
        }
    }

    /// PRD 10.3: models are described by the bundled manifest.
    public var requiresManagedDownload: Bool {
        switch self {
        case .parakeet: return true
        case .speechAnalyzer: return false
        }
    }
}

/// One window of audio handed to an engine, always mono 16 kHz float samples.
public struct AudioWindow: Sendable, Equatable {
    public var samples: [Float]
    public var sampleRate: Double
    public var channel: Channel
    /// Where `samples[0]` sits on the meeting timeline.
    public var startMS: Int

    public init(samples: [Float], sampleRate: Double = 16_000, channel: Channel, startMS: Int) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.channel = channel
        self.startMS = startMS
    }

    public var durationMS: Int {
        Int(Double(samples.count) / sampleRate * 1000)
    }
}

/// A transcript fragment produced by an engine, before storage.
public struct TranscriptSegment: Sendable, Equatable {
    public var startMS: Int
    public var endMS: Int
    public var channel: Channel
    public var text: String
    /// False while the fragment is still in the rolling tail (PRD 10.3).
    public var isFinal: Bool

    public init(startMS: Int, endMS: Int, channel: Channel, text: String, isFinal: Bool) {
        self.startMS = startMS
        self.endMS = endMS
        self.channel = channel
        self.text = text
        self.isFinal = isFinal
    }

    public func asSegment(meetingId: String, engine: String) -> Segment {
        Segment(
            meetingId: meetingId,
            startMS: startMS,
            endMS: endMS,
            channel: channel,
            text: text,
            engine: engine)
    }
}

/// PRD 10.3: all speech-to-text runs behind one protocol so engines are interchangeable.
public protocol TranscriptionEngine: AnyObject, Sendable {
    var id: String { get }
    var displayName: String { get }
    /// Model downloaded / OS supported.
    var isAvailable: Bool { get async }
    var supportedLanguages: [String] { get }
    /// Bytes, shown in the model picker.
    var peakMemoryEstimate: UInt64 { get }

    /// Load weights into memory.
    func prepare() async throws
    func transcribe(_ window: AudioWindow) async throws -> [TranscriptSegment]
    /// Release RAM between meetings.
    func unload() async
}

public enum TranscriptionError: LocalizedError, Equatable {
    case modelNotAvailable(String)
    case engineFailed(String)
    case audioUnreadable(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .modelNotAvailable(let name):
            return "The \(name) model isn't downloaded yet. Meetingly will transcribe this meeting once it finishes."
        case .engineFailed(let detail):
            return "Transcription failed: \(detail)"
        case .audioUnreadable(let detail):
            return "The recording could not be read: \(detail)"
        case .cancelled:
            return "Transcription was cancelled."
        }
    }
}
