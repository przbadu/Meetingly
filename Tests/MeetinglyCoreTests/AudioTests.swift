import AVFoundation
import XCTest

@testable import MeetinglyCore

final class TimelineMixerTests: XCTestCase {

    func testMicGoesLeftAndTapGoesRight() {
        // PRD 10.1: microphone on the left channel, process tap on the right. This is
        // what makes You/Others attribution a channel lookup (FR-28).
        let mixer = TimelineMixer(sampleRate: 1000)
        mixer.append([1, 1, 1, 1], channel: .me, atFrame: 0)
        mixer.append([-1, -1, -1, -1], channel: .them, atFrame: 0)

        let chunk = try! XCTUnwrap(mixer.flush())
        XCTAssertEqual(chunk.frameCount, 4)
        XCTAssertEqual(chunk.left, [1, 1, 1, 1])
        XCTAssertEqual(chunk.right, [-1, -1, -1, -1])
        XCTAssertEqual(chunk.interleaved, [1, -1, 1, -1, 1, -1, 1, -1])
    }

    func testMisalignedSourcesStayInSync() {
        // The two sources arrive at different times and buffer sizes; a late buffer
        // must land at its own timeline position, not be appended at the end.
        let mixer = TimelineMixer(sampleRate: 1000)
        mixer.append([9, 9], channel: .them, atFrame: 4)
        mixer.append([1, 1, 1, 1, 1, 1], channel: .me, atFrame: 0)

        let chunk = try! XCTUnwrap(mixer.flush())
        XCTAssertEqual(chunk.left, [1, 1, 1, 1, 1, 1])
        XCTAssertEqual(chunk.right, [0, 0, 0, 0, 9, 9], "the tap's audio sits at frame 4")
    }

    func testAbsentChannelIsSilentNotBlocking() {
        // FR-11: with system audio denied, mic-only recording still works.
        let mixer = TimelineMixer(sampleRate: 1000, hasLeft: true, hasRight: false)
        mixer.append([1, 2, 3], channel: .me, atFrame: 0)

        let chunk = try! XCTUnwrap(mixer.drain())
        XCTAssertEqual(chunk.left, [1, 2, 3])
        XCTAssertEqual(chunk.right, [0, 0, 0])
    }

    func testWatermarkWaitsForBothChannels() {
        let mixer = TimelineMixer(sampleRate: 1000, maxLagSeconds: 10)
        mixer.append([1, 1, 1, 1, 1, 1, 1, 1], channel: .me, atFrame: 0)
        mixer.append([2, 2], channel: .them, atFrame: 0)

        let chunk = try! XCTUnwrap(mixer.drain())
        XCTAssertEqual(chunk.frameCount, 2, "only what both channels have delivered")
    }

    func testAStalledChannelDoesNotHoldUpTheRecording() {
        // A source can stall (device switch, tap failure). The lag cap bounds the delay
        // so the recording keeps flowing, matching the under-2-second gap of FR-9.
        let mixer = TimelineMixer(sampleRate: 1000, maxLagSeconds: 1.0)
        mixer.append([Float](repeating: 1, count: 5000), channel: .me, atFrame: 0)
        mixer.append([2, 2], channel: .them, atFrame: 0)

        let chunk = try! XCTUnwrap(mixer.drain())
        XCTAssertEqual(chunk.frameCount, 4000, "5000 written minus the 1000-frame lag cap")
        XCTAssertEqual(chunk.right.suffix(10), [Float](repeating: 0, count: 10), "the stalled channel is silence")
    }

    func testDrainIsMonotonicAndNonOverlapping() {
        let mixer = TimelineMixer(sampleRate: 1000)
        mixer.append([1, 2, 3], channel: .me, atFrame: 0)
        mixer.append([1, 2, 3], channel: .them, atFrame: 0)
        let first = try! XCTUnwrap(mixer.drain())

        mixer.append([4, 5], channel: .me, atFrame: 3)
        mixer.append([4, 5], channel: .them, atFrame: 3)
        let second = try! XCTUnwrap(mixer.drain())

        XCTAssertEqual(first.startFrame, 0)
        XCTAssertEqual(second.startFrame, 3)
        XCTAssertEqual(second.left, [4, 5], "no frame is emitted twice")
        XCTAssertNil(mixer.drain(), "nothing new means nothing drained")
    }

    func testFrameIndexFromElapsedTime() {
        let mixer = TimelineMixer(sampleRate: 48_000)
        XCTAssertEqual(mixer.frameIndex(forElapsed: 0), 0)
        XCTAssertEqual(mixer.frameIndex(forElapsed: 1.0), 48_000)
        XCTAssertEqual(mixer.frameIndex(forElapsed: 0.5), 24_000)
    }
}

final class ResamplerTests: XCTestCase {

    func testPassthroughWhenRatesMatch() {
        let resampler = LinearResampler(inputRate: 48_000, outputRate: 48_000)
        XCTAssertTrue(resampler.isPassthrough)
        XCTAssertEqual(resampler.resample([1, 2, 3]), [1, 2, 3])
    }

    func testDownsamplingProducesTheExpectedCount() {
        // 48 kHz to 16 kHz is the mixer-to-engine path used on every meeting.
        let resampler = LinearResampler(inputRate: 48_000, outputRate: 16_000)
        let input = [Float](repeating: 0.5, count: 48_000)
        let output = resampler.resample(input)
        XCTAssertEqual(Double(output.count), 16_000, accuracy: 2)
    }

    func testConsecutiveBuffersKeepTheOutputRateStable() {
        // Fractional position must carry across calls, or the output drifts.
        let resampler = LinearResampler(inputRate: 44_100, outputRate: 16_000)
        var total = 0
        for _ in 0..<10 {
            total += resampler.resample([Float](repeating: 0.1, count: 4_410)).count
        }
        XCTAssertEqual(Double(total), 16_000, accuracy: 5, "10 x 0.1 s must yield ~1 s at 16 kHz")
    }

    func testSignalIsPreservedThroughResampling() {
        let resampler = LinearResampler(inputRate: 48_000, outputRate: 16_000)
        let tone = TestFixtures.tone(seconds: 0.5, frequency: 200, sampleRate: 48_000)
        let output = resampler.resample(tone)
        let peak = output.map(abs).max() ?? 0
        XCTAssertGreaterThan(peak, 0.3, "a 200 Hz tone survives downsampling to 16 kHz")
    }
}

final class ChunkWriterTests: XCTestCase {

    func testChunksAreFinalizedIncrementally() throws {
        // NFR-11: audio is flushed to disk in finalized chunks at least every 10 seconds.
        try TestFixtures.withTemporarySupportDirectory { directory in
            let chunkDirectory = directory.appendingPathComponent("chunks")
            let writer = try ChunkWriter(directory: chunkDirectory, sampleRate: 1000, chunkSeconds: 1)

            var finalized: [URL] = []
            writer.onChunkFinalized = { finalized.append($0) }

            // 3.5 seconds of audio at a 1-second chunk size.
            let samples = [Float](repeating: 0.2, count: 3_500)
            try writer.write(left: samples, right: samples)

            XCTAssertEqual(finalized.count, 3, "three whole chunks are already on disk")
            XCTAssertEqual(
                ChunkWriter.chunkURLs(in: chunkDirectory).count, 3,
                "the in-flight chunk is not yet visible as a finalized chunk")

            writer.close()
            XCTAssertEqual(
                ChunkWriter.chunkURLs(in: chunkDirectory).count, 4, "the tail is finalized on close")
            XCTAssertEqual(writer.totalFramesWritten, 3_500)
        }
    }

    func testChunkSizeBoundsWhatACrashCanLose() throws {
        // FR-12: force-quitting mid-meeting preserves all audio except at most 10 seconds.
        try TestFixtures.withTemporarySupportDirectory { directory in
            let chunkDirectory = directory.appendingPathComponent("chunks")
            let writer = try ChunkWriter(directory: chunkDirectory, sampleRate: 1000, chunkSeconds: 8)
            XCTAssertLessThanOrEqual(writer.chunkSeconds, 10.0)

            // Simulate a crash: write without ever calling close().
            try writer.write(
                left: [Float](repeating: 0.1, count: 20_000),
                right: [Float](repeating: 0.1, count: 20_000))

            let survivors = ChunkWriter.chunkURLs(in: chunkDirectory)
            XCTAssertEqual(survivors.count, 2, "16 of 20 seconds survived a crash")
            XCTAssertTrue(
                survivors.allSatisfy { (try? AVAudioFile(forReading: $0)) != nil },
                "every surviving chunk must be readable, not a half-written header")

            var recoveredFrames = 0
            for url in survivors {
                let file = try AVAudioFile(forReading: url)
                recoveredFrames += Int(file.length)
            }
            let lostSeconds = (20_000 - recoveredFrames) / 1000
            XCTAssertLessThanOrEqual(lostSeconds, 10, "NFR-11 bounds the loss at 10 seconds")
        }
    }

    func testChunksSortInCaptureOrder() throws {
        try TestFixtures.withTemporarySupportDirectory { directory in
            let chunkDirectory = directory.appendingPathComponent("chunks")
            let writer = try ChunkWriter(directory: chunkDirectory, sampleRate: 100, chunkSeconds: 1)
            for _ in 0..<12 {
                try writer.write(left: [Float](repeating: 0, count: 100), right: [Float](repeating: 0, count: 100))
            }
            writer.close()
            let urls = ChunkWriter.chunkURLs(in: chunkDirectory)
            XCTAssertEqual(urls.first?.lastPathComponent, "chunk-00000.caf")
            XCTAssertEqual(urls.last?.lastPathComponent, "chunk-00011.caf")
            XCTAssertEqual(urls, urls.sorted { $0.lastPathComponent < $1.lastPathComponent })
        }
    }
}

final class ChunkAssemblerTests: XCTestCase {

    /// Writes `seconds` of a distinct tone per channel into chunk files.
    private func makeChunks(
        in directory: URL, seconds: Double, sampleRate: Double = 48_000, chunkSeconds: Double = 1
    ) throws {
        let writer = try ChunkWriter(
            directory: directory, sampleRate: sampleRate, chunkSeconds: chunkSeconds)
        let left = TestFixtures.tone(seconds: seconds, frequency: 220, sampleRate: sampleRate)
        let right = TestFixtures.tone(seconds: seconds, frequency: 440, sampleRate: sampleRate)
        try writer.write(left: left, right: right)
        writer.close()
    }

    func testChunksAssembleIntoOneSeamlessRecording() throws {
        // FR-12: chunks are assembled into a single seamless recording.
        try TestFixtures.withTemporarySupportDirectory { directory in
            let chunkDirectory = directory.appendingPathComponent("chunks")
            try makeChunks(in: chunkDirectory, seconds: 3.5)

            let destination = directory.appendingPathComponent("meeting.caf")
            let result = try ChunkAssembler.assemble(
                chunksDirectory: chunkDirectory, destination: destination, encodeOpus: false)

            XCTAssertEqual(result.chunkCount, 4)
            XCTAssertEqual(Double(result.durationMS), 3_500, accuracy: 60)
            XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        }
    }

    func testOpusEncodingStaysWellInsideTheFootprintCeiling() throws {
        // NFR-15: no more than 30 MB per meeting-hour, targeting roughly 7 MB.
        try TestFixtures.withTemporarySupportDirectory { directory in
            let chunkDirectory = directory.appendingPathComponent("chunks")
            try makeChunks(in: chunkDirectory, seconds: 10)

            let destination = directory.appendingPathComponent("meeting.caf")
            let result = try ChunkAssembler.assemble(
                chunksDirectory: chunkDirectory, destination: destination, encodeOpus: true)

            let bytesPerHour = Double(result.byteCount) * 360.0
            XCTAssertLessThan(
                bytesPerHour, 30 * 1024 * 1024,
                "\(Int(bytesPerHour / 1024 / 1024)) MB/hour exceeds the NFR-15 ceiling")
        }
    }

    func testChannelsSurviveTheRoundTrip() throws {
        // The whole attribution model depends on L and R staying separate end to end.
        try TestFixtures.withTemporarySupportDirectory { directory in
            let chunkDirectory = directory.appendingPathComponent("chunks")
            let writer = try ChunkWriter(directory: chunkDirectory, sampleRate: 48_000, chunkSeconds: 1)
            let loudLeft = TestFixtures.tone(seconds: 2, frequency: 220, sampleRate: 48_000)
            let silentRight = [Float](repeating: 0, count: loudLeft.count)
            try writer.write(left: loudLeft, right: silentRight)
            writer.close()

            let destination = directory.appendingPathComponent("meeting.caf")
            try ChunkAssembler.assemble(
                chunksDirectory: chunkDirectory, destination: destination, encodeOpus: false)

            let channels = try ChunkAssembler.readChannels(from: destination)
            let leftPeak = channels.me.map(abs).max() ?? 0
            let rightPeak = channels.them.map(abs).max() ?? 0

            XCTAssertGreaterThan(leftPeak, 0.2, "the mic channel carries the signal")
            XCTAssertLessThan(rightPeak, 0.05, "the tap channel stays silent")
            XCTAssertEqual(Double(channels.me.count), 32_000, accuracy: 500, "2 s at 16 kHz")
        }
    }

    func testAssemblingWithNoChunksThrows() throws {
        try TestFixtures.withTemporarySupportDirectory { directory in
            let empty = directory.appendingPathComponent("empty")
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            XCTAssertThrowsError(
                try ChunkAssembler.assemble(
                    chunksDirectory: empty, destination: directory.appendingPathComponent("x.caf"))
            ) { error in
                XCTAssertEqual(error as? CaptureError, .noChunks)
            }
        }
    }
}

final class OpusEncoderTests: XCTestCase {

    private func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        return sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
    }

    /// Encodes a hard-panned signal at `bitRate` and returns the two channels back.
    private func roundTrip(bitRate: UInt32) throws -> (me: [Float], them: [Float], bytes: Int64) {
        try TestFixtures.withTemporarySupportDirectory { directory in
            let chunkDirectory = directory.appendingPathComponent("chunks")
            let writer = try ChunkWriter(directory: chunkDirectory, sampleRate: 48_000, chunkSeconds: 2)
            let left = TestFixtures.tone(seconds: 6, frequency: 220, sampleRate: 48_000)
            try writer.write(left: left, right: [Float](repeating: 0, count: left.count))
            writer.close()

            let destination = directory.appendingPathComponent("out.caf")
            let bytes = try OpusEncoder(bitRate: bitRate).encode(
                sources: ChunkWriter.chunkURLs(in: chunkDirectory),
                to: destination,
                estimatedDurationSeconds: 6)
            let channels = try ChunkAssembler.readChannels(from: destination)
            return (channels.me, channels.them, bytes)
        }
    }

    func testTheDefaultBitRateKeepsTheChannelsSeparate() throws {
        // The whole attribution model (FR-28) and re-transcription (FR-29) depend on the
        // mic and tap channels surviving encoding as distinct signals. Opus mid/side
        // codes them together below ~40 kbps, which would silently merge them.
        let result = try roundTrip(bitRate: OpusEncoder().bitRate)

        let loud = rms(result.me)
        let quiet = rms(result.them)
        XCTAssertGreaterThan(loud, 0.1, "the mic channel carries the signal")
        XCTAssertLessThan(
            quiet, loud / 10,
            "the tap channel must stay quiet - separation collapsed into a mono mid signal")
    }

    func testTheDefaultBitRateIsAboveTheMeasuredSeparationFloor() throws {
        XCTAssertGreaterThanOrEqual(OpusEncoder().bitRate, OpusEncoder.stereoSeparationFloor)
    }

    func testTheDefaultBitRateStaysInsideTheFootprintCeiling() throws {
        // NFR-15: no more than 30 MB per meeting-hour.
        let result = try roundTrip(bitRate: OpusEncoder().bitRate)
        let bytesPerHour = Double(result.bytes) * 600.0
        XCTAssertLessThan(
            bytesPerHour, 30 * 1024 * 1024,
            "\(Int(bytesPerHour / 1024 / 1024)) MB/hour exceeds the NFR-15 ceiling")
    }

    func testEncodingIsFarSmallerThanUncompressedAudio() throws {
        let result = try roundTrip(bitRate: OpusEncoder().bitRate)
        // 6 seconds of stereo 48 kHz float PCM is about 2.3 MB.
        XCTAssertLessThan(result.bytes, 200_000)
    }
}
