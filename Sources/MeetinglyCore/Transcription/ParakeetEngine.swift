import Foundation
import FluidAudio

/// Parakeet TDT v3 running on Apple Silicon through FluidAudio's Core ML models -
/// the default engine (PRD 10.3). Fully on-device; the only network use is the
/// one-time model download the user initiates.
public actor ParakeetEngine: TranscriptionEngine {
    public nonisolated let id = TranscriptionEngineID.parakeet.rawValue
    public nonisolated let displayName = TranscriptionEngineID.parakeet.displayName
    public nonisolated let supportedLanguages = ["en"]
    public nonisolated let peakMemoryEstimate: UInt64 = 1_400 * 1024 * 1024

    private var manager: AsrManager?
    private let modelsDirectory: URL?

    public init(modelsDirectory: URL? = nil) {
        self.modelsDirectory = modelsDirectory
    }

    public var isAvailable: Bool {
        ParakeetModelInstaller(modelsDirectory: modelsDirectory).isInstalled
    }

    public func prepare() async throws {
        if manager != nil { return }

        do {
            let models = try await AsrModels.downloadAndLoad(to: modelsDirectory, version: .v3)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            self.manager = manager
            Log.info(.transcription, "Parakeet engine ready")
        } catch {
            throw TranscriptionError.engineFailed(error.localizedDescription)
        }
    }

    public func transcribe(_ window: AudioWindow) async throws -> [TranscriptSegment] {
        guard let manager = self.manager else { throw TranscriptionError.modelNotAvailable(displayName) }

        // Parakeet needs a minimum amount of audio; below that the model errors out
        // rather than returning an empty result, so short windows are skipped.
        guard window.samples.count >= Int(window.sampleRate) else { return [] }

        do {
            // A fresh decoder state per window keeps overlapping rolling passes
            // independent - the stabilizer, not the decoder, carries continuity.
            var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
            let result = try await manager.transcribe(
                window.samples, decoderState: &decoderState, language: nil)
            let words = Self.words(from: result, offsetMS: window.startMS)
            guard !words.isEmpty else {
                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return [] }
                return [
                    TranscriptSegment(
                        startMS: window.startMS,
                        endMS: window.startMS + window.durationMS,
                        channel: window.channel,
                        text: text,
                        isFinal: false)
                ]
            }
            return SegmentBuilder.drain(words: words, channel: window.channel)
        } catch is CancellationError {
            throw TranscriptionError.cancelled
        } catch {
            throw TranscriptionError.engineFailed(error.localizedDescription)
        }
    }

    /// Word-level timings, which the rolling stabilizer needs to align passes.
    public func words(_ window: AudioWindow) async throws -> [TimedWord] {
        guard let manager = self.manager else { throw TranscriptionError.modelNotAvailable(displayName) }
        guard window.samples.count >= Int(window.sampleRate) else { return [] }

        do {
            var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
            let result = try await manager.transcribe(
                window.samples, decoderState: &decoderState, language: nil)
            return Self.words(from: result, offsetMS: window.startMS)
        } catch is CancellationError {
            throw TranscriptionError.cancelled
        } catch {
            throw TranscriptionError.engineFailed(error.localizedDescription)
        }
    }

    static func words(from result: ASRResult, offsetMS: Int) -> [TimedWord] {
        guard let timings = result.tokenTimings, !timings.isEmpty else { return [] }
        let wordTimings = buildWordTimings(from: timings)
        return wordTimings.compactMap { timing in
            let text = timing.word.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return nil }
            return TimedWord(
                text: text,
                startMS: offsetMS + Int(timing.startTime * 1000),
                endMS: offsetMS + Int(timing.endTime * 1000))
        }
    }

    public func unload() async {
        let manager = self.manager
        self.manager = nil
        await manager?.cleanup()
        Log.info(.transcription, "Parakeet engine unloaded")
    }
}

/// Model download and disk management for Parakeet (FR-24).
public struct ParakeetModelInstaller: Sendable {
    public let modelsDirectory: URL?

    public init(modelsDirectory: URL? = nil) {
        self.modelsDirectory = modelsDirectory
    }

    public var directory: URL {
        modelsDirectory ?? AsrModels.defaultCacheDirectory(for: .v3)
    }

    public var isInstalled: Bool {
        AsrModels.modelsExist(at: directory, version: .v3)
    }

    /// Downloads with progress. FluidAudio's downloader is resumable across launches
    /// and verifies each compiled model before it is used (FR-24).
    public func download(progress: (@Sendable (Double) -> Void)? = nil) async throws {
        do {
            _ = try await AsrModels.download(
                to: modelsDirectory,
                version: .v3,
                progressHandler: { fraction in
                    progress?(fraction.fractionCompleted)
                })
        } catch {
            throw TranscriptionError.engineFailed("Model download failed: \(error.localizedDescription)")
        }
    }

    public var installedBytes: Int64 {
        DiskSpace.directorySize(directory)
    }

    public func delete() throws {
        try FileManager.default.removeItem(at: directory)
    }
}
