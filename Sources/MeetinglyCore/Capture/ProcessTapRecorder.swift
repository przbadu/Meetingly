import AVFoundation
import CoreAudio
import Foundation

/// Captures the audio one process is playing, using a CoreAudio process tap attached
/// to a private aggregate device (PRD 10.1).
///
/// This taps only the audio that the meeting app plays, so music or notification sounds
/// from other apps never enter the recording. It needs no kernel extension, no virtual
/// audio driver, and no Screen Recording permission - only the system audio-capture
/// consent that matches what the app actually does.
public final class ProcessTapRecorder: @unchecked Sendable {
    public struct Configuration: Sendable {
        /// Every audio process object belonging to the meeting app. An empty list taps
        /// the whole system mix, which is the fallback when the app cannot be pinned down.
        public var processObjectIDs: [AudioObjectID]
        public var muteBehavior: CATapMuteBehavior

        public init(processObjectIDs: [AudioObjectID], muteBehavior: CATapMuteBehavior = .unmuted) {
            self.processObjectIDs = processObjectIDs
            self.muteBehavior = muteBehavior
        }

        /// Resolves a capture target to the set of process objects to tap.
        ///
        /// Browsers and Electron apps play meeting audio from a helper process that is
        /// often not the one holding the microphone, so tapping only the detected
        /// process can record silence. This includes every process sharing the app's
        /// bundle prefix - still nothing from any other app.
        public static func resolving(
            processObjectID: AudioObjectID?,
            bundleID: String?
        ) -> Configuration {
            guard let bundleID, !bundleID.isEmpty else {
                return Configuration(processObjectIDs: processObjectID.map { [$0] } ?? [])
            }

            let processes = AudioProcesses.all()
            let related = DetectionPolicy.relatedBundleIDs(
                for: bundleID, among: processes.map(\.bundleID))
            var ids = processes.filter { related.contains($0.bundleID) }.map(\.id)
            if let processObjectID, !ids.contains(processObjectID) { ids.append(processObjectID) }

            if ids.count > 1 {
                Log.info(.capture, "tapping \(ids.count) processes for \(bundleID)")
            }
            return Configuration(processObjectIDs: ids)
        }
    }

    /// Delivers deinterleaved mono samples (the tap's channels mixed down) plus the
    /// host time of the first frame, which is what places them on the meeting timeline.
    public var onSamples: ((_ samples: [Float], _ hostTime: UInt64) -> Void)?

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "com.meetingly.processtap", qos: .userInitiated)
    private var tapFormat: AVAudioFormat?
    private var isRunning = false

    public private(set) var sampleRate: Double = 48_000
    public private(set) var channelCount: Int = 2

    public init() {}

    public func start(configuration: Configuration) throws {
        guard !isRunning else { return }

        let description: CATapDescription
        if !configuration.processObjectIDs.isEmpty {
            description = CATapDescription(
                stereoMixdownOfProcesses: configuration.processObjectIDs)
        } else {
            // No specific process: tap everything except our own output, which is the
            // honest fallback when the meeting app cannot be identified.
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        }
        description.uuid = UUID()
        description.muteBehavior = configuration.muteBehavior
        description.name = "Meetingly Capture"
        description.isPrivate = true

        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr, tapID != AudioObjectID(kAudioObjectUnknown) else {
            throw CaptureError.tapCreationFailed(
                "AudioHardwareCreateProcessTap failed (OSStatus \(status)). "
                    + "This usually means System Audio Recording permission was denied.")
        }

        // The tap's stream format tells us the rate and channel count to expect.
        var streamDescription = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddress = CoreAudioProperty.address(kAudioTapPropertyFormat)
        status = AudioObjectGetPropertyData(tapID, &formatAddress, 0, nil, &size, &streamDescription)
        guard status == noErr, let format = AVAudioFormat(streamDescription: &streamDescription) else {
            cleanup()
            throw CaptureError.tapCreationFailed("could not read the tap's stream format")
        }
        tapFormat = format
        sampleRate = format.sampleRate
        channelCount = Int(format.channelCount)

        guard let outputUID = AudioProcesses.deviceUID(AudioProcesses.defaultOutputDeviceID) else {
            cleanup()
            throw CaptureError.tapCreationFailed("no default output device")
        }

        let aggregateUID = UUID().uuidString
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Meetingly Aggregate",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            // Private keeps the device out of Sound Settings and other apps' device lists.
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                ]
            ],
        ]

        status = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregateID)
        guard status == noErr, aggregateID != AudioObjectID(kAudioObjectUnknown) else {
            cleanup()
            throw CaptureError.tapCreationFailed(
                "AudioHardwareCreateAggregateDevice failed (OSStatus \(status))")
        }

        let channels = channelCount
        status = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, queue) {
            [weak self] _, inputData, inputTime, _, _ in
            guard let self else { return }
            self.handle(inputData: inputData, inputTime: inputTime, channels: channels)
        }
        guard status == noErr, ioProcID != nil else {
            cleanup()
            throw CaptureError.tapCreationFailed("AudioDeviceCreateIOProcIDWithBlock failed (OSStatus \(status))")
        }

        status = AudioDeviceStart(aggregateID, ioProcID)
        guard status == noErr else {
            cleanup()
            throw CaptureError.tapCreationFailed("AudioDeviceStart failed (OSStatus \(status))")
        }

        isRunning = true
        Log.info(
            .capture,
            "Process tap started (rate \(Int(sampleRate)) Hz, \(channelCount) ch)")
    }

    private func handle(
        inputData: UnsafePointer<AudioBufferList>,
        inputTime: UnsafePointer<AudioTimeStamp>,
        channels: Int
    ) {
        let bufferList = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: inputData))
        guard let first = bufferList.first, let data = first.mData else { return }

        let bytesPerFrame = MemoryLayout<Float>.size * Int(first.mNumberChannels)
        guard bytesPerFrame > 0 else { return }
        let frameCount = Int(first.mDataByteSize) / bytesPerFrame
        guard frameCount > 0 else { return }

        let pointer = data.assumingMemoryBound(to: Float.self)
        var mono = [Float](repeating: 0, count: frameCount)

        if first.mNumberChannels <= 1 {
            for index in 0..<frameCount { mono[index] = pointer[index] }
        } else {
            // The tap hands us interleaved frames; mix to mono for the right channel
            // of the meeting recording.
            let sourceChannels = Int(first.mNumberChannels)
            let scale = 1.0 / Float(sourceChannels)
            for frame in 0..<frameCount {
                var sum: Float = 0
                for channel in 0..<sourceChannels {
                    sum += pointer[frame * sourceChannels + channel]
                }
                mono[frame] = sum * scale
            }
        }

        onSamples?(mono, inputTime.pointee.mHostTime)
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        if let ioProcID {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            self.ioProcID = nil
        }
        cleanup()
        Log.info(.capture, "Process tap stopped")
    }

    private func cleanup() {
        if aggregateID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    deinit {
        stop()
    }
}
