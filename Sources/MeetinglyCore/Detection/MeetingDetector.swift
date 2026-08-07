import CoreAudio
import Foundation

/// Meeting lifecycle as the detector sees it.
public enum DetectionEvent: Sendable, Equatable {
    /// A process began sustained microphone use and is not denylisted.
    case meetingStarted(bundleID: String, appName: String, processObjectID: AudioObjectID)
    /// The detected app released the microphone and the grace period expired (FR-6).
    case meetingEnded(bundleID: String)
    /// A different app took the microphone: the current meeting ends immediately and a
    /// new detection is raised (FR-6, FR-7).
    case meetingSwitched(fromBundleID: String, toBundleID: String, appName: String, processObjectID: AudioObjectID)
}

/// The pure state machine behind detection, separated from CoreAudio so every timing
/// rule in FR-1, FR-6, and FR-7 is directly testable.
///
/// Time is injected rather than read from the clock, so the tests drive it deterministically.
public final class DetectionStateMachine {
    public private(set) var activeBundleID: String?
    private var candidateBundleID: String?
    private var candidateSince: Date?
    private var releasedAt: Date?

    public var policy: DetectionPolicy
    /// Sustained mic use required before declaring a meeting (FR-1).
    public var debounceSeconds: Double
    /// FR-6: the same app may reacquire the mic inside this window without splitting.
    public var graceSeconds: Double

    public init(policy: DetectionPolicy, debounceSeconds: Double = 2, graceSeconds: Double = 30) {
        self.policy = policy
        self.debounceSeconds = debounceSeconds
        self.graceSeconds = graceSeconds
    }

    /// Feeds the current set of processes holding the microphone. Returns any events
    /// this observation produced.
    public func observe(inputUsers: [AudioProcessInfo], now: Date) -> [DetectionEvent] {
        var events: [DetectionEvent] = []

        // Candidates are the mic users the policy would prompt for.
        let candidates = inputUsers.filter { policy.decide(bundleID: $0.bundleID).shouldPrompt }

        if let activeBundleID {
            if let stillActive = inputUsers.first(where: { $0.bundleID == activeBundleID }) {
                _ = stillActive
                releasedAt = nil
                // A different app joining while one is active ends the current meeting
                // immediately and raises a new detection.
                if let other = candidates.first(where: { $0.bundleID != activeBundleID }) {
                    let appName = DetectionPolicy.displayName(for: other.bundleID)
                    events.append(
                        .meetingSwitched(
                            fromBundleID: activeBundleID,
                            toBundleID: other.bundleID,
                            appName: appName,
                            processObjectID: other.id))
                    self.activeBundleID = other.bundleID
                    candidateBundleID = nil
                    candidateSince = nil
                }
                return events
            }

            // The active app let go of the mic: start (or continue) the grace period.
            if releasedAt == nil { releasedAt = now }
            if let releasedAt, now.timeIntervalSince(releasedAt) >= graceSeconds {
                events.append(.meetingEnded(bundleID: activeBundleID))
                self.activeBundleID = nil
                self.releasedAt = nil
            }

            // A different app taking the mic during the grace period ends the meeting now.
            if let other = candidates.first, other.bundleID != activeBundleID {
                if self.activeBundleID != nil {
                    events.append(.meetingEnded(bundleID: activeBundleID))
                    self.activeBundleID = nil
                    self.releasedAt = nil
                }
                startCandidate(other, now: now)
                if let started = promoteIfSustained(now: now) { events.append(started) }
            }
            return events
        }

        guard let candidate = candidates.first else {
            candidateBundleID = nil
            candidateSince = nil
            return events
        }

        if candidateBundleID != candidate.bundleID {
            startCandidate(candidate, now: now)
        }
        if let started = promoteIfSustained(now: now, candidate: candidate) {
            events.append(started)
        }
        return events
    }

    private func startCandidate(_ candidate: AudioProcessInfo, now: Date) {
        candidateBundleID = candidate.bundleID
        candidateSince = now
        pendingCandidate = candidate
    }

    private var pendingCandidate: AudioProcessInfo?

    private func promoteIfSustained(now: Date, candidate: AudioProcessInfo? = nil) -> DetectionEvent? {
        let target = candidate ?? pendingCandidate
        guard let target, let since = candidateSince, candidateBundleID == target.bundleID else {
            return nil
        }
        guard now.timeIntervalSince(since) >= debounceSeconds else { return nil }
        activeBundleID = target.bundleID
        candidateBundleID = nil
        candidateSince = nil
        pendingCandidate = nil
        releasedAt = nil
        return .meetingStarted(
            bundleID: target.bundleID,
            appName: DetectionPolicy.displayName(for: target.bundleID),
            processObjectID: target.id)
    }

    /// Called when the user starts recording manually so the detector does not raise a
    /// duplicate prompt for the same app.
    public func adopt(bundleID: String) {
        activeBundleID = bundleID
        candidateBundleID = nil
        candidateSince = nil
        releasedAt = nil
    }

    public func reset() {
        activeBundleID = nil
        candidateBundleID = nil
        candidateSince = nil
        releasedAt = nil
        pendingCandidate = nil
    }
}

/// Watches `kAudioDevicePropertyDeviceIsRunningSomewhere` on the default input device
/// (PRD 10.2). The listener observes only device state, never audio, so it needs no
/// permission and consumes effectively zero power while idle.
public final class MeetingDetector: @unchecked Sendable {
    public var onEvent: ((DetectionEvent) -> Void)?

    private let machine: DetectionStateMachine
    private var listenerBlock: AudioObjectPropertyListenerBlock?
    private var observedDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private let queue = DispatchQueue(label: "com.meetingly.detection", qos: .utility)
    private var pollTimer: DispatchSourceTimer?
    private var isRunning = false

    public init(policy: DetectionPolicy, debounceSeconds: Double = 2, graceSeconds: Double = 30) {
        machine = DetectionStateMachine(
            policy: policy, debounceSeconds: debounceSeconds, graceSeconds: graceSeconds)
    }

    public func updatePolicy(_ policy: DetectionPolicy, debounceSeconds: Double, graceSeconds: Double) {
        queue.async { [weak self] in
            self?.machine.policy = policy
            self?.machine.debounceSeconds = debounceSeconds
            self?.machine.graceSeconds = graceSeconds
        }
    }

    public var activeBundleID: String? {
        queue.sync { machine.activeBundleID }
    }

    public func adopt(bundleID: String) {
        queue.async { [weak self] in self?.machine.adopt(bundleID: bundleID) }
    }

    public func start() {
        queue.async { [weak self] in
            guard let self, !self.isRunning else { return }
            self.isRunning = true
            self.installListener()
            self.startPolling()
            Log.info(.detection, "detection started")
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.isRunning = false
            self.removeListener()
            self.pollTimer?.cancel()
            self.pollTimer = nil
            self.machine.reset()
            Log.info(.detection, "detection stopped")
        }
    }

    private func installListener() {
        let deviceID = AudioProcesses.defaultInputDeviceID
        guard deviceID != AudioDeviceID(kAudioObjectUnknown) else { return }
        observedDeviceID = deviceID

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.queue.async { self?.evaluate() }
        }
        listenerBlock = block

        var address = CoreAudioProperty.address(kAudioDevicePropertyDeviceIsRunningSomewhere)
        AudioObjectAddPropertyListenerBlock(deviceID, &address, queue, block)

        // The default input device itself can change (AirPods connect); follow it (FR-9).
        var defaultAddress = CoreAudioProperty.address(kAudioHardwarePropertyDefaultInputDevice)
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &defaultAddress, queue
        ) { [weak self] _, _ in
            self?.queue.async {
                guard let self, self.isRunning else { return }
                self.removeListener()
                self.installListener()
                self.evaluate()
            }
        }
    }

    private func removeListener() {
        guard let listenerBlock, observedDeviceID != AudioDeviceID(kAudioObjectUnknown) else { return }
        var address = CoreAudioProperty.address(kAudioDevicePropertyDeviceIsRunningSomewhere)
        AudioObjectRemovePropertyListenerBlock(observedDeviceID, &address, queue, listenerBlock)
        self.listenerBlock = nil
        observedDeviceID = AudioDeviceID(kAudioObjectUnknown)
    }

    /// The property listener fires on transitions; a slow poll covers the debounce and
    /// grace windows, which are time-based rather than event-based.
    private func startPolling() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1.0)
        timer.setEventHandler { [weak self] in self?.evaluate() }
        timer.resume()
        pollTimer = timer
    }

    private func evaluate() {
        guard isRunning else { return }
        let users = AudioProcesses.usingInput()
        let events = machine.observe(inputUsers: users, now: Date())
        for event in events {
            Log.info(.detection, "event: \(event.logDescription)")
            onEvent?(event)
        }
    }
}

extension DetectionEvent {
    var logDescription: String {
        switch self {
        case .meetingStarted(let bundleID, _, _): return "started \(bundleID)"
        case .meetingEnded(let bundleID): return "ended \(bundleID)"
        case .meetingSwitched(let from, let to, _, _): return "switched \(from) -> \(to)"
        }
    }
}
