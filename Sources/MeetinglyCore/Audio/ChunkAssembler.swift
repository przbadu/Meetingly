import AVFoundation
import Foundation

/// Assembles finalized chunks into a single seamless recording (FR-12) and encodes it
/// to stereo Opus (PRD 10.5). See `OpusEncoder` for why the bit rate is set where it is
/// and what that means for the NFR-15 footprint.
public enum ChunkAssembler {
    /// Opus in a CAF container: AVFoundation writes it natively, it holds the stereo
    /// channel split intact, and it stays well inside the NFR-15 footprint ceiling.
    public static let audioFileExtension = "caf"

    public struct AssemblyResult: Sendable, Equatable {
        public var url: URL
        public var durationMS: Int
        public var byteCount: Int64
        public var chunkCount: Int
    }

    /// Concatenates every chunk in `chunksDirectory` into `destination`.
    /// Chunks are read in filename order, which is capture order.
    @discardableResult
    public static func assemble(
        chunksDirectory: URL,
        destination: URL,
        encodeOpus: Bool = true
    ) throws -> AssemblyResult {
        let chunks = ChunkWriter.chunkURLs(in: chunksDirectory)
        guard !chunks.isEmpty else { throw CaptureError.noChunks }

        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }

        let firstFile = try AVAudioFile(forReading: chunks[0])
        let sampleRate = firstFile.processingFormat.sampleRate

        // Total duration is known up front from the chunk headers, which lets the Opus
        // encoder reserve exactly the packet-table space it needs.
        var totalFrames: Int64 = 0
        for chunkURL in chunks {
            guard let file = try? AVAudioFile(forReading: chunkURL) else { continue }
            totalFrames += file.length
        }
        let durationSeconds = Double(totalFrames) / sampleRate
        let durationMS = Int(durationSeconds * 1000)

        if encodeOpus {
            try OpusEncoder().encode(
                sources: chunks, to: destination, estimatedDurationSeconds: durationSeconds)
        } else {
            try writeLinearPCM(chunks: chunks, to: destination, sampleRate: sampleRate)
        }

        return AssemblyResult(
            url: destination,
            durationMS: durationMS,
            byteCount: DiskSpace.fileSize(destination),
            chunkCount: chunks.count)
    }

    /// Uncompressed fallback, used by tests and by the "export audio" path where
    /// fidelity matters more than size.
    private static func writeLinearPCM(chunks: [URL], to destination: URL, sampleRate: Double) throws {
        let output = try AVAudioFile(
            forWriting: destination,
            settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ])

        for chunkURL in chunks {
            let input = try AVAudioFile(forReading: chunkURL)
            let format = input.processingFormat
            guard input.length > 0 else { continue }

            while input.framePosition < input.length {
                let remaining = AVAudioFrameCount(min(input.length - input.framePosition, 65_536))
                guard remaining > 0,
                    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: remaining)
                else { break }
                try input.read(into: buffer, frameCount: remaining)
                guard buffer.frameLength > 0 else { break }
                try output.write(from: buffer)
            }
        }
    }

    /// Reads a recording back as per-channel 16 kHz mono float samples, which is what
    /// the transcription engines take.
    public static func readChannels(
        from url: URL,
        targetSampleRate: Double = 16_000
    ) throws -> (me: [Float], them: [Float]) {
        let file = try AVAudioFile(forReading: url)
        let sourceFormat = file.processingFormat
        guard
            let targetFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: targetSampleRate,
                channels: sourceFormat.channelCount,
                interleaved: false)
        else { throw CaptureError.audioFormatUnavailable }

        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw TranscriptionError.audioUnreadable("no converter from \(sourceFormat) to \(targetFormat)")
        }

        var me: [Float] = []
        var them: [Float] = []
        let readSize: AVAudioFrameCount = 65_536

        // AVAudioFile.read throws at end of file rather than returning zero frames, so
        // the loop is bounded by framePosition rather than by an empty read.
        while file.framePosition < file.length {
            let remaining = AVAudioFrameCount(min(file.length - file.framePosition, Int64(readSize)))
            guard remaining > 0,
                let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: remaining)
            else { break }
            try file.read(into: inputBuffer, frameCount: remaining)
            if inputBuffer.frameLength == 0 { break }

            let ratio = targetSampleRate / sourceFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(inputBuffer.frameLength) * ratio) + 1024
            guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity)
            else { break }

            var consumed = false
            var error: NSError?
            _ = converter.convert(to: outputBuffer, error: &error) { _, status in
                if consumed {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return inputBuffer
            }
            if let error { throw TranscriptionError.audioUnreadable(error.localizedDescription) }

            let frames = Int(outputBuffer.frameLength)
            guard frames > 0, let channelData = outputBuffer.floatChannelData else { continue }
            me.append(contentsOf: UnsafeBufferPointer(start: channelData[0], count: frames))
            if targetFormat.channelCount > 1 {
                them.append(contentsOf: UnsafeBufferPointer(start: channelData[1], count: frames))
            }
        }

        return (me, them)
    }

    public static func duration(of url: URL) -> Int {
        guard let file = try? AVAudioFile(forReading: url) else { return 0 }
        return Int(Double(file.length) / file.processingFormat.sampleRate * 1000)
    }
}
