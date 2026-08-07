import AVFoundation
import Foundation

/// Crash-safe capture (FR-12, NFR-11): audio is written to disk in short, individually
/// finalized chunks throughout the recording, so a crash, force-quit, or power loss
/// loses no more than one chunk's worth of audio.
///
/// Chunks are plain CAF/Float32 files - cheap to finalize, trivially concatenable, and
/// readable even if the app never gets to run its cleanup path. The final Opus encode
/// happens once, at assembly time.
public final class ChunkWriter {
    public let directory: URL
    public let sampleRate: Double
    /// Seconds of audio per chunk. NFR-11 requires a flush at least every 10 seconds.
    public let chunkSeconds: Double

    private var currentFile: AVAudioFile?
    private var currentIndex = 0
    private var framesInCurrentChunk = 0
    private let format: AVAudioFormat
    private let lock = NSLock()

    public private(set) var totalFramesWritten = 0
    /// Fires with the URL each time a chunk is finalized on disk.
    public var onChunkFinalized: ((URL) -> Void)?

    public init(directory: URL, sampleRate: Double = 48_000, chunkSeconds: Double = 8) throws {
        self.directory = directory
        self.sampleRate = sampleRate
        self.chunkSeconds = chunkSeconds
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 2,
                interleaved: false)
        else {
            throw CaptureError.audioFormatUnavailable
        }
        self.format = format
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private var framesPerChunk: Int { Int(chunkSeconds * sampleRate) }

    public func write(_ chunk: TimelineMixer.StereoChunk) throws {
        lock.lock()
        defer { lock.unlock() }
        try writeLocked(left: chunk.left, right: chunk.right)
    }

    public func write(left: [Float], right: [Float]) throws {
        lock.lock()
        defer { lock.unlock() }
        try writeLocked(left: left, right: right)
    }

    private func writeLocked(left: [Float], right: [Float]) throws {
        let count = min(left.count, right.count)
        guard count > 0 else { return }

        var offset = 0
        while offset < count {
            if currentFile == nil { try openChunkLocked() }
            let remaining = framesPerChunk - framesInCurrentChunk
            let take = min(remaining, count - offset)

            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(take))
            else { throw CaptureError.bufferAllocationFailed }
            buffer.frameLength = AVAudioFrameCount(take)
            left.withUnsafeBufferPointer { pointer in
                buffer.floatChannelData![0].update(from: pointer.baseAddress! + offset, count: take)
            }
            right.withUnsafeBufferPointer { pointer in
                buffer.floatChannelData![1].update(from: pointer.baseAddress! + offset, count: take)
            }
            try currentFile?.write(from: buffer)

            framesInCurrentChunk += take
            totalFramesWritten += take
            offset += take

            if framesInCurrentChunk >= framesPerChunk { finalizeChunkLocked() }
        }
    }

    /// The chunk currently being written. It carries a `.partial` extension until it is
    /// finalized, so a crash leaves only complete, readable chunks behind - which is
    /// exactly the guarantee NFR-11 makes.
    private var partialURL: URL {
        directory.appendingPathComponent(String(format: "chunk-%05d.caf.partial", currentIndex))
    }

    private var finalizedURL: URL {
        directory.appendingPathComponent(String(format: "chunk-%05d.caf", currentIndex))
    }

    private func openChunkLocked() throws {
        let url = partialURL
        try? FileManager.default.removeItem(at: url)
        currentFile = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false,
            ],
            commonFormat: .pcmFormatFloat32,
            interleaved: false)
        framesInCurrentChunk = 0
    }

    private func finalizeChunkLocked() {
        guard currentFile != nil else { return }
        let source = partialURL
        let destination = finalizedURL
        // Releasing the AVAudioFile closes the extended-audio-file and writes the header.
        currentFile = nil

        if framesInCurrentChunk > 0 {
            try? FileManager.default.removeItem(at: destination)
            do {
                try FileManager.default.moveItem(at: source, to: destination)
                currentIndex += 1
                framesInCurrentChunk = 0
                onChunkFinalized?(destination)
                return
            } catch {
                Log.error(.capture, "could not finalize chunk \(currentIndex): \(error)")
            }
        }
        try? FileManager.default.removeItem(at: source)
        framesInCurrentChunk = 0
    }

    /// Finalizes whatever is in flight - called on pause, sleep, and stop.
    public func flush() {
        lock.lock()
        defer { lock.unlock() }
        finalizeChunkLocked()
    }

    public func close() {
        flush()
    }

    public var durationSeconds: Double {
        Double(totalFramesWritten) / sampleRate
    }

    /// Every finalized chunk in timeline order.
    public static func chunkURLs(in directory: URL) -> [URL] {
        let contents =
            (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil)) ?? []
        return contents
            .filter { $0.pathExtension == "caf" && $0.lastPathComponent.hasPrefix("chunk-") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

public enum CaptureError: LocalizedError, Equatable {
    case audioFormatUnavailable
    case bufferAllocationFailed
    case microphoneDenied
    case systemAudioDenied
    case noAudioSources
    case tapCreationFailed(String)
    case engineStartFailed(String)
    case diskFull
    case noChunks

    public var errorDescription: String? {
        switch self {
        case .audioFormatUnavailable:
            return "The audio format required for recording is unavailable on this Mac."
        case .bufferAllocationFailed:
            return "Could not allocate an audio buffer."
        case .microphoneDenied:
            return "Microphone access is off. Meetingly can still record the other participants."
        case .systemAudioDenied:
            return "System Audio Recording access is off. Meetingly can still record your microphone."
        case .noAudioSources:
            return "Neither the microphone nor system audio is available, so there is nothing to record."
        case .tapCreationFailed(let detail):
            return "System audio could not be captured: \(detail)"
        case .engineStartFailed(let detail):
            return "The audio engine could not start: \(detail)"
        case .diskFull:
            return "The disk filled up. Recording stopped and everything captured so far was kept."
        case .noChunks:
            return "No audio was captured."
        }
    }
}
