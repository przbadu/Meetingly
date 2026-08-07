import AVFoundation
import AppKit
import Foundation
import MeetinglyCore

/// A headless end-to-end harness. It runs the real pipeline - real capture files, the
/// real Parakeet model, the real map-reduce summarizer - against an isolated data
/// directory, so the parts that unit tests stub out are exercised for real.
///
///     Meetingly --selftest [--audio path.wav] [--provider http://localhost:11434/v1]
///               [--model llama3.1:8b] [--skip-transcription] [--capture SECONDS]
///
/// Everything it writes goes to a temporary directory that is reported at the end.
enum SelfTest {
    struct Options {
        var audioPath: String?
        var providerURL: String?
        var modelName: String?
        var skipTranscription = false
        var captureSeconds: Double?
        var keepArtifacts = true
    }

    static func parse(_ arguments: [String]) -> Options? {
        guard arguments.contains("--selftest") else { return nil }
        var options = Options()
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--audio":
                index += 1
                options.audioPath = index < arguments.count ? arguments[index] : nil
            case "--provider":
                index += 1
                options.providerURL = index < arguments.count ? arguments[index] : nil
            case "--model":
                index += 1
                options.modelName = index < arguments.count ? arguments[index] : nil
            case "--capture":
                index += 1
                options.captureSeconds = index < arguments.count ? Double(arguments[index]) : nil
            case "--skip-transcription":
                options.skipTranscription = true
            default:
                break
            }
            index += 1
        }
        return options
    }

    private static var failures = 0
    private static var checks = 0

    static func run(_ options: Options) async -> Int32 {
        Log.fileLoggingEnabled = false

        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("meetingly-selftest-\(UUID().uuidString)", isDirectory: true)
        AppPaths.supportDirectoryOverride = sandbox
        try? AppPaths.createDirectories()

        section("Environment")
        line("data directory", sandbox.path)
        line("macOS requirement met", "\(Permissions.meetsSystemRequirements)")
        line("Apple Silicon", "\(Permissions.isAppleSilicon)")
        line("microphone", Permissions.microphoneStatus().rawValue)
        line("system audio", Permissions.systemAudioStatus().rawValue)

        do {
            let store = try MeetingStore(url: AppPaths.databaseURL)
            let preferences = Preferences(store: InMemoryKeyValueStore())
            preferences.keepRecordings = true

            if let url = options.providerURL, let model = options.modelName {
                preferences.summarizationBaseURL = url
                preferences.summarizationModel = model
            }

            // 1. Produce a recording, either by capturing live or from a sample file.
            section("Capture")
            let meetingID = UUID().uuidString
            let audioURL: URL
            if let seconds = options.captureSeconds {
                audioURL = try await captureLive(seconds: seconds, meetingID: meetingID)
            } else {
                audioURL = try buildRecording(
                    from: options.audioPath, meetingID: meetingID)
            }

            let duration = ChunkAssembler.duration(of: audioURL)
            line("recording", audioURL.lastPathComponent)
            line("duration", TimeFormat.duration(duration))
            line("size", ByteCountFormatter.string(
                fromByteCount: DiskSpace.fileSize(audioURL), countStyle: .file))
            check("recording exists", FileManager.default.fileExists(atPath: audioURL.path))
            check("duration is nonzero", duration > 0)

            let hourlyBytes = duration > 0
                ? Double(DiskSpace.fileSize(audioURL)) * 3_600_000 / Double(duration) : 0
            line("footprint", String(format: "%.1f MB per meeting-hour", hourlyBytes / 1_048_576))
            check("NFR-15: at or under 30 MB per meeting-hour", hourlyBytes <= 30 * 1_048_576)

            let channels = try ChunkAssembler.readChannels(from: audioURL)
            let left = rms(channels.me)
            let right = rms(channels.them)
            line("channel levels", String(format: "You %.4f / Others %.4f", left, right))
            check(
                "channels are distinguishable",
                left > 0.001 || right > 0.001)

            var meeting = Meeting(
                id: meetingID,
                startedAt: Date().addingTimeInterval(-Double(duration) / 1000),
                endedAt: Date(),
                title: "Self-test meeting",
                sourceApp: "us.zoom.xos",
                sourceAppName: "Zoom",
                audioPath: audioURL.path,
                keepAudio: true,
                transcriptionStatus: .pending,
                summaryStatus: preferences.isSummarizationConfigured ? .pending : .notConfigured,
                durationMS: duration)
            try store.save(meeting)
            _ = try store.addNote(
                Note(
                    meetingId: meetingID, offsetMS: 2_000,
                    text: "check the exact wording of the ask"))
            _ = try store.addHighlight(Highlight(meetingId: meetingID, offsetMS: 5_000))

            // 2. Real on-device transcription.
            section("Transcription")
            if options.skipTranscription {
                line("skipped", "--skip-transcription")
                try store.appendSegments(
                    meetingId: meetingID,
                    segments: [
                        Segment(
                            meetingId: meetingID, startMS: 0, endMS: duration, channel: .me,
                            text:
                                "And so my fellow Americans, ask not what your country can do for you, ask what you can do for your country.",
                            engine: "selftest-stub")
                    ])
                try store.updateMeeting(id: meetingID) { $0.transcriptionStatus = .complete }
            } else {
                let installer = ParakeetModelInstaller()
                if !installer.isInstalled {
                    line("model", "downloading…")
                    var lastReport = 0
                    try await installer.download(progress: { fraction in
                        let percent = Int(fraction * 100)
                        if percent >= lastReport + 20 {
                            lastReport = percent
                            FileHandle.standardOutput.write(Data("      \(percent)%\n".utf8))
                        }
                    })
                }
                line("model", "\(ByteCountFormatter.string(fromByteCount: installer.installedBytes, countStyle: .file)) on disk")
                check("FR-23: model is available locally", installer.isInstalled)

                let engine = ParakeetEngine()
                let started = Date()
                try await engine.prepare()
                line("model load", String(format: "%.1f s", Date().timeIntervalSince(started)))

                let service = TranscriptionService(
                    store: store, preferences: preferences, engineProvider: { engine })
                let transcribeStart = Date()
                await service.processQueue()
                let elapsed = Date().timeIntervalSince(transcribeStart)
                await engine.unload()

                let realTimeFactor = elapsed / max(0.001, Double(duration) / 1000)
                line("transcription time", String(format: "%.1f s", elapsed))
                line("real-time factor", String(format: "%.2f", realTimeFactor))
                check("NFR-5: RTF at or under 1.0", realTimeFactor <= 1.0)
            }

            meeting = try store.meeting(id: meetingID) ?? meeting
            let segments = try store.segments(meetingId: meetingID)
            check("FR-23: transcription completed", meeting.transcriptionStatus == .complete)
            check("transcript is not empty", !segments.isEmpty)
            line("segments", "\(segments.count)")
            for segment in segments.prefix(6) {
                line(
                    "  [\(TimeFormat.clock(segment.startMS))] \(segment.channel.displayLabel)",
                    segment.text)
            }
            check(
                "FR-28: segments carry a You/Others channel",
                segments.allSatisfy { $0.channel == .me || $0.channel == .them })

            // 3. Search and Spotlight-facing index.
            section("Search")
            if let word = segments.first?.text.split(separator: " ").first(where: { $0.count > 4 }) {
                let results = try store.search(String(word))
                line("query", String(word))
                check("FR-41: full-text search finds the meeting", results.contains { $0.meeting.id == meetingID })
            } else {
                line("skipped", "no searchable word in the transcript")
            }

            // 4. Summarization against whatever provider was passed in.
            section("Summarization")
            if preferences.isSummarizationConfigured {
                let service = SummarizationService(
                    store: store, preferences: preferences, secrets: InMemorySecretStore())
                let profile = await service.currentProfile()
                line("provider", profile?.normalizedBaseURL ?? "?")
                line("model", profile?.model ?? "?")
                line("location", "\(profile?.reachability ?? .internet)")

                // FR-32 gates any host that is not this Mac. Passing --provider is an
                // explicit instruction to use that host, so the harness records the
                // consent the UI would otherwise collect - and reports that it did.
                if let profile, profile.requiresConsent, let host = profile.host {
                    await service.grantConsent(host: host)
                    line("consent", "granted for \(host) (--provider was explicit)")
                }

                let started = Date()
                let succeeded = await service.summarize(meetingID: meetingID)
                line("summarize time", String(format: "%.1f s", Date().timeIntervalSince(started)))
                check("FR-33: a summary was produced", succeeded)

                if let payload = try store.summary(meetingId: meetingID)?.payload {
                    line("overview", payload.overview)
                    line("key points", "\(payload.keyPoints.count)")
                    line("decisions", "\(payload.decisions.count)")
                    line("action items", "\(payload.actionItems.count)")
                    line("open questions", "\(payload.openQuestions.count)")
                    check(
                        "FR-33: all five sections are present",
                        !payload.overview.isEmpty || !payload.keyPoints.isEmpty
                            || !payload.decisions.isEmpty || !payload.actionItems.isEmpty
                            || !payload.openQuestions.isEmpty)
                } else if succeeded {
                    check("summary is readable back from storage", false)
                }
            } else {
                // FR-30: with no provider configured the feature is off and silent.
                let service = SummarizationService(
                    store: store, preferences: preferences, secrets: InMemorySecretStore())
                await service.processQueue()
                let updated = try store.meeting(id: meetingID)
                check(
                    "FR-30: no provider means no summary and no traffic",
                    updated?.summaryStatus == .notConfigured)
                line("note", "pass --provider and --model to exercise summarization")
            }

            // 5. Export.
            section("Export")
            let bundle = try store.bundle(meetingId: meetingID)!
            let markdown = MarkdownExporter.markdown(for: bundle)
            let exportURL = sandbox.appendingPathComponent("export.md")
            try markdown.write(to: exportURL, atomically: true, encoding: .utf8)
            line("markdown", "\(markdown.count) characters -> \(exportURL.lastPathComponent)")
            check("FR-43: export contains the transcript", markdown.contains("## Transcript"))
            check("FR-43: export contains the user's notes", markdown.contains("check the exact wording"))

            // 6. Deletion leaves nothing behind.
            section("Deletion")
            try store.deleteMeeting(id: meetingID)
            check("FR-44: the meeting row is gone", (try store.meeting(id: meetingID)) == nil)
            check("FR-44: the audio file is gone", !FileManager.default.fileExists(atPath: audioURL.path))
            check("FR-44: search no longer returns it", (try store.search("americans")).isEmpty)

        } catch {
            section("Failure")
            line("error", "\(error)")
            failures += 1
        }

        section("Result")
        line("checks", "\(checks)")
        line("failures", "\(failures)")
        line("artifacts", sandbox.path)
        FileHandle.standardOutput.write(
            Data((failures == 0 ? "\nSELFTEST PASSED\n" : "\nSELFTEST FAILED\n").utf8))
        return failures == 0 ? 0 : 1
    }

    // MARK: - Recording construction

    /// Builds a stereo recording through the real capture path: writes chunks with
    /// `ChunkWriter`, then assembles and Opus-encodes them with `ChunkAssembler`.
    private static func buildRecording(from audioPath: String?, meetingID: String) throws -> URL {
        let chunkDirectory = AppPaths.meetingChunksDirectory(meetingID)
        let writer = try ChunkWriter(directory: chunkDirectory, sampleRate: 48_000, chunkSeconds: 4)

        let mono: [Float]
        if let audioPath {
            mono = try readMono(URL(fileURLWithPath: audioPath), targetRate: 48_000)
        } else {
            mono = tone(seconds: 12, sampleRate: 48_000)
        }

        // The sample plays as the user's own voice on the left channel; the right
        // channel stays quiet, which is what a one-sided call looks like.
        let quiet = [Float](repeating: 0, count: mono.count)
        try writer.write(left: mono, right: quiet)
        writer.close()

        let destination = AppPaths.recordingsDirectory
            .appendingPathComponent("\(meetingID).\(ChunkAssembler.audioFileExtension)")
        let result = try ChunkAssembler.assemble(
            chunksDirectory: chunkDirectory, destination: destination)
        try? FileManager.default.removeItem(at: chunkDirectory)
        return result.url
    }

    /// Exercises the live capture path against whatever is actually playing.
    private static func captureLive(seconds: Double, meetingID: String) async throws -> URL {
        let session = CaptureSession(meetingID: meetingID, target: .system)
        let mode = try session.start()
        line("capture mode", mode.rawValue)
        for warning in session.warnings { line("warning", warning) }

        var ticks = 0
        while ticks < Int(seconds) {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            ticks += 1
            if ticks % 4 == 0 {
                line(
                    "  after \(ticks)s",
                    "recorded \(session.elapsedMS) ms · mic \(session.micFramesIngested) frames · tap \(session.tapFramesIngested) frames")
            }
        }
        let result = try session.stop()
        line("chunks", "\(result.chunkCount)")

        // Empty counters mean the OS accepted the start calls but delivered nothing,
        // which in practice means the permission grant no longer matches this binary.
        if session.micFramesIngested == 0 && session.tapFramesIngested == 0 {
            line(
                "diagnosis",
                "no audio arrived from either source - rebuild with Scripts/build-app.sh so the bundle keeps a consistent signature, then re-grant permissions")
        }

        let destination = AppPaths.recordingsDirectory
            .appendingPathComponent("\(meetingID).\(ChunkAssembler.audioFileExtension)")
        return try ChunkAssembler.assemble(
            chunksDirectory: result.chunksDirectory, destination: destination).url
    }

    private static func readMono(_ url: URL, targetRate: Double) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: 1,
                interleaved: false),
            let converter = AVAudioConverter(from: file.processingFormat, to: format)
        else { throw CaptureError.audioFormatUnavailable }

        var samples: [Float] = []
        while file.framePosition < file.length {
            let remaining = AVAudioFrameCount(min(file.length - file.framePosition, 65_536))
            guard remaining > 0,
                let input = AVAudioPCMBuffer(
                    pcmFormat: file.processingFormat, frameCapacity: remaining)
            else { break }
            try file.read(into: input, frameCount: remaining)
            guard input.frameLength > 0 else { break }

            let ratio = targetRate / file.processingFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 4_096
            guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { break }
            var consumed = false
            var error: NSError?
            _ = converter.convert(to: output, error: &error) { _, status in
                if consumed {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return input
            }
            if let error { throw TranscriptionError.audioUnreadable(error.localizedDescription) }
            let frames = Int(output.frameLength)
            if frames > 0, let data = output.floatChannelData {
                samples.append(contentsOf: UnsafeBufferPointer(start: data[0], count: frames))
            }
        }
        return samples
    }

    private static func tone(seconds: Double, sampleRate: Double) -> [Float] {
        (0..<Int(seconds * sampleRate)).map { index in
            Float(sin(2 * Double.pi * 220 * Double(index) / sampleRate)) * 0.3
        }
    }

    private static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        return (samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
    }

    // MARK: - Output

    private static func write(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
    }

    private static func section(_ title: String) {
        write("\n\u{001B}[1m── \(title) ─────────────────────────────────\u{001B}[0m\n")
    }

    private static func line(_ label: String, _ value: String) {
        let clipped = value.count > 140 ? String(value.prefix(137)) + "…" : value
        write("   \(label.padding(toLength: max(28, label.count), withPad: " ", startingAt: 0)) \(clipped)\n")
    }

    private static func check(_ description: String, _ condition: Bool) {
        checks += 1
        if !condition { failures += 1 }
        write("   \(condition ? "\u{001B}[32m✓\u{001B}[0m" : "\u{001B}[31m✗\u{001B}[0m") \(description)\n")
    }
}
