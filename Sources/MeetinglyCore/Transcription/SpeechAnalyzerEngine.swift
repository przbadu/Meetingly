import AVFoundation
import Foundation
import Speech

/// Apple's on-device SpeechAnalyzer (macOS 26+). PRD 10.3 prefers it where the OS
/// provides it because there is no app-managed download and no model management -
/// the OS fetches its speech assets on first use.
@available(macOS 26.0, *)
public actor SpeechAnalyzerEngine: TranscriptionEngine {
    public nonisolated let id = TranscriptionEngineID.speechAnalyzer.rawValue
    public nonisolated let displayName = TranscriptionEngineID.speechAnalyzer.displayName
    public nonisolated let peakMemoryEstimate: UInt64 = 500 * 1024 * 1024

    private let locale: Locale
    private var installedLocales: [Locale] = []

    public nonisolated var supportedLanguages: [String] {
        [locale.identifier]
    }

    public init(locale: Locale = Locale.current) {
        self.locale = locale
    }

    public var isAvailable: Bool {
        get async {
            guard SpeechTranscriber.isAvailable else { return false }
            let transcriber = SpeechTranscriber(locale: resolvedLocale(), preset: .timeIndexedTranscriptionWithAlternatives)
            return await AssetInventory.status(forModules: [transcriber]) == .installed
        }
    }

    private func resolvedLocale() -> Locale {
        locale
    }

    /// Triggers the OS asset download for the selected locale if it is not present.
    /// This is the one moment SpeechAnalyzer may need a network connection.
    public func prepare() async throws {
        guard SpeechTranscriber.isAvailable else {
            throw TranscriptionError.modelNotAvailable(displayName)
        }
        let target = await SpeechTranscriber.supportedLocale(equivalentTo: locale) ?? locale
        let transcriber = SpeechTranscriber(locale: target, preset: .timeIndexedTranscriptionWithAlternatives)
        let status = await AssetInventory.status(forModules: [transcriber])
        if status != .installed {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        }
        installedLocales = await SpeechTranscriber.installedLocales
        Log.info(.transcription, "SpeechAnalyzer ready (locales: \(installedLocales.count))")
    }

    public func transcribe(_ window: AudioWindow) async throws -> [TranscriptSegment] {
        let words = try await words(window)
        guard !words.isEmpty else { return [] }
        return SegmentBuilder.drain(words: words, channel: window.channel)
    }

    public func words(_ window: AudioWindow) async throws -> [TimedWord] {
        guard SpeechTranscriber.isAvailable else {
            throw TranscriptionError.modelNotAvailable(displayName)
        }
        guard !window.samples.isEmpty else { return [] }

        let target = await SpeechTranscriber.supportedLocale(equivalentTo: locale) ?? locale
        let transcriber = SpeechTranscriber(
            locale: target,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange])

        guard
            let analysisFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: [transcriber])
        else {
            throw TranscriptionError.engineFailed("no compatible audio format")
        }

        guard let buffer = try Self.makeBuffer(from: window, targetFormat: analysisFormat) else {
            throw TranscriptionError.audioUnreadable("could not convert window to the analyzer format")
        }

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let analyzer = SpeechAnalyzer(modules: [transcriber])

        let collector = Task { () -> [TimedWord] in
            var collected: [TimedWord] = []
            for try await result in transcriber.results {
                collected.append(
                    contentsOf: Self.words(from: result, offsetMS: window.startMS))
            }
            return collected
        }

        continuation.yield(AnalyzerInput(buffer: buffer))
        continuation.finish()

        do {
            try await analyzer.start(inputSequence: stream)
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch is CancellationError {
            collector.cancel()
            throw TranscriptionError.cancelled
        } catch {
            collector.cancel()
            throw TranscriptionError.engineFailed(error.localizedDescription)
        }

        return (try? await collector.value) ?? []
    }

    /// Pulls per-run timings out of the attributed result. Runs without an
    /// `audioTimeRange` fall back to interpolating across the result's own range,
    /// so the stabilizer always receives monotonic timestamps.
    static func words(from result: SpeechTranscriber.Result, offsetMS: Int) -> [TimedWord] {
        let attributed = result.text
        let resultStartMS = offsetMS + Int(result.range.start.seconds * 1000)
        let resultEndMS = offsetMS + Int(result.range.end.seconds * 1000)

        var words: [TimedWord] = []
        for run in attributed.runs {
            let text = String(attributed[run.range].characters).trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            if let range = run.audioTimeRange {
                words.append(
                    TimedWord(
                        text: text,
                        startMS: offsetMS + Int(range.start.seconds * 1000),
                        endMS: offsetMS + Int(range.end.seconds * 1000)))
            } else {
                words.append(TimedWord(text: text, startMS: resultStartMS, endMS: resultEndMS))
            }
        }

        // A run can hold several words; split them so the stabilizer compares word-by-word.
        var expanded: [TimedWord] = []
        for word in words {
            let parts = word.text.split(separator: " ").map(String.init)
            guard parts.count > 1 else {
                expanded.append(word)
                continue
            }
            let span = max(1, word.endMS - word.startMS) / parts.count
            for (index, part) in parts.enumerated() {
                expanded.append(
                    TimedWord(
                        text: part,
                        startMS: word.startMS + index * span,
                        endMS: word.startMS + (index + 1) * span))
            }
        }
        return expanded
    }

    static func makeBuffer(from window: AudioWindow, targetFormat: AVAudioFormat) throws -> AVAudioPCMBuffer? {
        guard
            let sourceFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: window.sampleRate,
                channels: 1,
                interleaved: false),
            let source = AVAudioPCMBuffer(
                pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(window.samples.count))
        else { return nil }

        source.frameLength = AVAudioFrameCount(window.samples.count)
        window.samples.withUnsafeBufferPointer { pointer in
            source.floatChannelData![0].update(from: pointer.baseAddress!, count: window.samples.count)
        }

        if sourceFormat == targetFormat { return source }
        return try AudioConversion.convert(source, to: targetFormat)
    }

    public func unload() async {
        installedLocales = []
    }
}

public enum AudioConversion {
    /// Sample-rate/format conversion used wherever audio crosses an engine boundary.
    public static func convert(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) throws -> AVAudioPCMBuffer? {
        guard let converter = AVAudioConverter(from: buffer.format, to: format) else { return nil }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }

        var consumed = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, statusPointer in
            if consumed {
                statusPointer.pointee = .noDataNow
                return nil
            }
            consumed = true
            statusPointer.pointee = .haveData
            return buffer
        }
        if let conversionError {
            throw TranscriptionError.audioUnreadable(conversionError.localizedDescription)
        }
        guard status != .error else { return nil }
        return output
    }
}
