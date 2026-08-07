import AVFoundation
import AudioToolbox
import Foundation

/// Encodes the assembled recording to stereo Opus in a CAF container (PRD 10.5).
///
/// `AVAudioFile` cannot set an encoder bit rate - it silently ignores
/// `AVEncoderBitRateKey` for Opus - so this drops to `ExtAudioFile`, which exposes the
/// underlying `AudioConverter`. Two properties matter:
///
/// * `kAudioConverterEncodeBitRate` - without it the encoder defaults to about 30 kbps,
///   twice the footprint the PRD targets.
/// * `kAudioFilePropertyReserveDuration` - without it CAF reserves a fixed ~236 KB for
///   the packet table, which dwarfs short recordings and pushes a 2-minute meeting to
///   14 MB/hour. Reserving the real duration brings it to the 7 MB/hour target.
public struct OpusEncoder {
    /// 48 kbps stereo, which lands at roughly 20 MB per meeting-hour.
    ///
    /// The PRD targets ~7 MB per meeting-hour, and 16 kbps does hit it - but measurement
    /// showed that below 40 kbps Opus's stereo coupling collapses the two channels into
    /// a shared mid signal, so a hard-panned source comes back identical on both sides.
    /// That would silently destroy the mic/tap channel split that You/Others attribution
    /// (FR-28) and re-transcription (FR-29) depend on. Separation returns sharply at
    /// 40 kbps; 48 kbps leaves margin for real-world content. The result stays well
    /// inside the NFR-15 requirement of no more than 30 MB per meeting-hour, and audio
    /// is deleted after transcription by default anyway (FR-17).
    public var bitRate: UInt32
    public var sampleRate: Double

    /// The lowest bit rate at which measurement showed the channels stay separate.
    /// Below this the encoder mid/side-codes them into one signal.
    public static let stereoSeparationFloor: UInt32 = 40_000

    public init(bitRate: UInt32 = 48_000, sampleRate: Double = 48_000) {
        self.bitRate = bitRate
        self.sampleRate = sampleRate
    }

    public enum EncodeError: LocalizedError, Equatable {
        case createFailed(OSStatus)
        case clientFormatFailed(OSStatus)
        case writeFailed(OSStatus)
        case readFailed(String)

        public var errorDescription: String? {
            switch self {
            case .createFailed(let status): return "Could not create the Opus file (OSStatus \(status))."
            case .clientFormatFailed(let status): return "Could not configure the Opus encoder (OSStatus \(status))."
            case .writeFailed(let status): return "Writing the Opus file failed (OSStatus \(status))."
            case .readFailed(let detail): return "Reading the captured audio failed: \(detail)"
            }
        }
    }

    /// Streams `sources` (in order) through the encoder into one Opus file.
    /// `estimatedDurationSeconds` sizes the reserved packet table.
    @discardableResult
    public func encode(
        sources: [URL],
        to destination: URL,
        estimatedDurationSeconds: Double
    ) throws -> Int64 {
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

        var outputFormat = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 0,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 0,
            mReserved: 0)

        var fileRef: ExtAudioFileRef?
        var status = ExtAudioFileCreateWithURL(
            destination as CFURL,
            kAudioFileCAFType,
            &outputFormat,
            nil,
            AudioFileFlags.eraseFile.rawValue,
            &fileRef)
        guard status == noErr, let file = fileRef else { throw EncodeError.createFailed(status) }
        defer { ExtAudioFileDispose(file) }

        // Interleaved float is what the encoder wants from us.
        var clientFormat = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0)
        status = ExtAudioFileSetProperty(
            file,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &clientFormat)
        guard status == noErr else { throw EncodeError.clientFormatFailed(status) }

        applyBitRate(to: file)
        applyReserve(to: file, seconds: max(1, estimatedDurationSeconds))

        guard
            let clientAVFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: true)
        else { throw EncodeError.clientFormatFailed(-1) }

        for source in sources {
            try stream(source: source, into: file, clientFormat: clientAVFormat)
        }

        ExtAudioFileDispose(file)
        fileRef = nil
        return DiskSpace.fileSize(destination)
    }

    private func applyBitRate(to file: ExtAudioFileRef) {
        var converter: AudioConverterRef?
        var size = UInt32(MemoryLayout<AudioConverterRef?>.size)
        guard
            ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioConverter, &size, &converter) == noErr,
            let converter
        else { return }

        var rate = bitRate
        let status = AudioConverterSetProperty(
            converter, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &rate)
        if status != noErr {
            Log.info(.capture, "Opus bit rate could not be set (OSStatus \(status)); using the encoder default")
        }
        // ExtAudioFile caches converter state; poking ConverterConfig makes it re-read.
        var config: CFArray? = nil
        _ = ExtAudioFileSetProperty(
            file, kExtAudioFileProperty_ConverterConfig, UInt32(MemoryLayout<CFArray?>.size), &config)
    }

    private func applyReserve(to file: ExtAudioFileRef, seconds: Double) {
        var audioFile: AudioFileID?
        var size = UInt32(MemoryLayout<AudioFileID?>.size)
        guard
            ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioFile, &size, &audioFile) == noErr,
            let audioFile
        else { return }
        var reserve = seconds
        _ = AudioFileSetProperty(
            audioFile,
            kAudioFilePropertyReserveDuration,
            UInt32(MemoryLayout<Float64>.size),
            &reserve)
    }

    private func stream(source: URL, into file: ExtAudioFileRef, clientFormat: AVAudioFormat) throws {
        let input: AVAudioFile
        do {
            input = try AVAudioFile(forReading: source)
        } catch {
            throw EncodeError.readFailed(error.localizedDescription)
        }
        let sourceFormat = input.processingFormat
        guard input.length > 0 else { return }

        let converter = AVAudioConverter(from: sourceFormat, to: clientFormat)
        let readSize: AVAudioFrameCount = 32_768

        while input.framePosition < input.length {
            let remaining = AVAudioFrameCount(min(input.length - input.framePosition, Int64(readSize)))
            guard remaining > 0,
                let readBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: remaining)
            else { break }
            do {
                try input.read(into: readBuffer, frameCount: remaining)
            } catch {
                throw EncodeError.readFailed(error.localizedDescription)
            }
            guard readBuffer.frameLength > 0 else { break }

            let outBuffer: AVAudioPCMBuffer
            if let converter, sourceFormat != clientFormat {
                let ratio = clientFormat.sampleRate / sourceFormat.sampleRate
                let capacity = AVAudioFrameCount(Double(readBuffer.frameLength) * ratio) + 1024
                guard let converted = AVAudioPCMBuffer(pcmFormat: clientFormat, frameCapacity: capacity)
                else { break }
                var consumed = false
                var error: NSError?
                _ = converter.convert(to: converted, error: &error) { _, status in
                    if consumed {
                        status.pointee = .noDataNow
                        return nil
                    }
                    consumed = true
                    status.pointee = .haveData
                    return readBuffer
                }
                if let error { throw EncodeError.readFailed(error.localizedDescription) }
                outBuffer = converted
            } else {
                outBuffer = readBuffer
            }

            guard outBuffer.frameLength > 0 else { continue }
            var bufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: outBuffer.frameLength * 8,
                    mData: outBuffer.audioBufferList.pointee.mBuffers.mData))
            let status = ExtAudioFileWrite(file, outBuffer.frameLength, &bufferList)
            guard status == noErr else { throw EncodeError.writeFailed(status) }
        }
    }
}
