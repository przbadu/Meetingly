import Foundation
import XCTest

@testable import MeetinglyCore

/// A chat client that answers from a script, so the whole summarization pipeline runs
/// end to end in tests without a live model.
final class StubChatClient: ChatCompleting, @unchecked Sendable {
    struct Call: Sendable {
        var messages: [ChatMessage]
        var requestJSON: Bool
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    /// Returns a reply for a call, or throws. Index is the zero-based call number.
    var responder: @Sendable (Int, [ChatMessage], Bool) throws -> String
    var models: [String] = ["stub-model"]
    var modelsError: LLMError?

    init(responder: @escaping @Sendable (Int, [ChatMessage], Bool) throws -> String) {
        self.responder = responder
    }

    /// Convenience: map calls answer with a fixed body, the reduce call with fixed JSON.
    convenience init(mapReply: String = "POINTS:\n- something happened", reduceJSON: String) {
        self.init { _, _, requestJSON in
            requestJSON ? reduceJSON : mapReply
        }
    }

    func complete(messages: [ChatMessage], profile: ProviderProfile, requestJSON: Bool) async throws
        -> String
    {
        lock.lock()
        let index = _calls.count
        _calls.append(Call(messages: messages, requestJSON: requestJSON))
        lock.unlock()
        return try responder(index, messages, requestJSON)
    }

    func listModels(profile: ProviderProfile) async throws -> [String] {
        if let modelsError { throw modelsError }
        return models
    }

    var mapCallCount: Int { calls.filter { !$0.requestJSON }.count }
    var reduceCallCount: Int { calls.filter { $0.requestJSON }.count }
}

/// A transcription engine that returns scripted text, so pipeline tests never need a model.
final class StubTranscriptionEngine: TranscriptionEngine, @unchecked Sendable {
    let id = "stub"
    let displayName = "Stub Engine"
    let supportedLanguages = ["en"]
    let peakMemoryEstimate: UInt64 = 0

    private let lock = NSLock()
    private var _prepareCount = 0
    private var _windows: [AudioWindow] = []

    var isAvailable: Bool { available }
    var available = true
    var prepareError: Error?
    /// Text produced per channel.
    var textByChannel: [Channel: String] = [.me: "hello from me", .them: "hello from them"]

    var prepareCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _prepareCount
    }

    var receivedWindows: [AudioWindow] {
        lock.lock()
        defer { lock.unlock() }
        return _windows
    }

    func prepare() async throws {
        if let prepareError { throw prepareError }
        lock.lock()
        _prepareCount += 1
        lock.unlock()
    }

    func transcribe(_ window: AudioWindow) async throws -> [TranscriptSegment] {
        lock.lock()
        _windows.append(window)
        lock.unlock()
        guard let text = textByChannel[window.channel], !text.isEmpty else { return [] }
        return [
            TranscriptSegment(
                startMS: window.startMS,
                endMS: window.startMS + max(window.durationMS, 1000),
                channel: window.channel,
                text: text,
                isFinal: true)
        ]
    }

    func unload() async {}
}

enum TestFixtures {
    static func makeStore() throws -> MeetingStore {
        try MeetingStore.inMemory()
    }

    static func meeting(
        id: String = UUID().uuidString,
        title: String = "Test meeting",
        startedAt: Date = Date(timeIntervalSince1970: 1_754_560_000),
        durationMS: Int = 60_000,
        sourceApp: String? = "us.zoom.xos"
    ) -> Meeting {
        Meeting(
            id: id,
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(Double(durationMS) / 1000),
            title: title,
            sourceApp: sourceApp,
            sourceAppName: sourceApp.map(DetectionPolicy.displayName(for:)),
            transcriptionStatus: .complete,
            durationMS: durationMS)
    }

    static func segments(
        meetingID: String,
        count: Int,
        spacingMS: Int = 5_000,
        text: String = "This is a line of the meeting transcript."
    ) -> [Segment] {
        (0..<count).map { index in
            Segment(
                meetingId: meetingID,
                startMS: index * spacingMS,
                endMS: index * spacingMS + 4_000,
                channel: index % 2 == 0 ? .me : .them,
                text: "\(text) Number \(index).",
                engine: "stub")
        }
    }

    static let sampleSummaryJSON = """
        {
          "overview": "The team reviewed the pricing page rollout and agreed a launch date.",
          "key_points": ["Pricing page copy is final", "Legal review is outstanding"],
          "decisions": ["Ship the pricing page on the 14th"],
          "action_items": [
            {"owner": "You", "task": "Check with legal on the pricing page"},
            {"owner": "Dana", "task": "Update the marketing site copy"}
          ],
          "open_questions": ["Do we need a migration banner for existing customers?"]
        }
        """

    /// An isolated data directory for tests that touch the filesystem.
    static func withTemporarySupportDirectory<T>(_ body: (URL) throws -> T) rethrows -> T {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meetingly-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previous = AppPaths.supportDirectoryOverride
        AppPaths.supportDirectoryOverride = directory
        Log.fileLoggingEnabled = false
        defer {
            AppPaths.supportDirectoryOverride = previous
            try? FileManager.default.removeItem(at: directory)
        }
        return try body(directory)
    }

    static func withTemporarySupportDirectoryAsync<T>(_ body: (URL) async throws -> T) async rethrows -> T {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meetingly-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previous = AppPaths.supportDirectoryOverride
        AppPaths.supportDirectoryOverride = directory
        Log.fileLoggingEnabled = false
        defer {
            AppPaths.supportDirectoryOverride = previous
            try? FileManager.default.removeItem(at: directory)
        }
        return try await body(directory)
    }

    /// A short speech-like signal, so silence detection and file round-trips see real data.
    static func tone(seconds: Double, frequency: Double = 220, sampleRate: Double = 16_000) -> [Float] {
        let count = Int(seconds * sampleRate)
        return (0..<count).map { index in
            Float(sin(2 * Double.pi * frequency * Double(index) / sampleRate)) * 0.4
        }
    }
}
