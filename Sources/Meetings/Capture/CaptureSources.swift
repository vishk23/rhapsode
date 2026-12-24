import AVFoundation
import CoreAudio
import Foundation

/// A running input on one Core Audio device: a microphone, or the private device that carries
/// a system-audio tap. Used directly rather than through AVCaptureSession or AVAudioEngine so
/// both tracks are stamped by the same clock, and so dictation's own session is left alone
/// (Core Audio lets any number of clients read a device).
final class CaptureStream {
    let device: AudioObjectID
    let sampleRate: Double
    let ring = CaptureRingBuffer()
    private var ioProc: AudioDeviceIOProcID?
    private var listeners: [CoreAudioListener] = []
    private let onClose: () -> Void

    /// `onChange` runs on `queue` when the device goes away or changes format. `onClose` runs
    /// exactly once, also when this throws.
    init(
        device: AudioObjectID, watching: [(AudioObjectID, AudioObjectPropertySelector)],
        queue: DispatchQueue, onChange: @escaping () -> Void, onClose: @escaping () -> Void = {}
    ) throws {
        self.device = device
        self.onClose = onClose
        guard let format = device.read(
            kAudioDevicePropertyStreamFormat, scope: kAudioObjectPropertyScopeInput,
            initial: AudioStreamBasicDescription()
        ), format.mSampleRate > 0, format.mFormatID == kAudioFormatLinearPCM,
            format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 else {
            sampleRate = 0
            onClose()
            throw CoreAudioError(action: "read the audio format", status: kAudioDeviceUnsupportedFormatError)
        }
        sampleRate = format.mSampleRate

        // Runs on Core Audio's real-time thread. A plain C callback: a block would be sent
        // through a dispatch queue, whose worker threads aren't real-time.
        let callback: AudioDeviceIOProc = { _, now, input, inputTime, _, _, context in
            guard let context else { return noErr }
            let stamp = inputTime.pointee.mFlags.contains(.hostTimeValid) ? inputTime.pointee : now.pointee
            Unmanaged<CaptureRingBuffer>.fromOpaque(context).takeUnretainedValue()
                .write(input, hostTime: stamp.mHostTime)
            return noErr
        }
        do {
            try CoreAudioError.check(
                AudioDeviceCreateIOProcID(device, callback, Unmanaged.passUnretained(ring).toOpaque(), &ioProc),
                "open the audio device")
            try CoreAudioError.check(AudioDeviceStart(device, ioProc), "start the audio device")
        } catch {
            close()
            throw error
        }
        listeners = watching.map { CoreAudioListener($0.0, $0.1, queue: queue, onChange: onChange) }
    }

    private var isClosed = false

    func close() {
        guard !isClosed else { return }
        isClosed = true
        listeners = []
        if let ioProc {
            AudioDeviceStop(device, ioProc)
            AudioDeviceDestroyIOProcID(device, ioProc)
        }
        onClose()
        // A device that vanished may have one last callback in flight, which must not touch
        // freed memory.
        let ring = ring
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { withExtendedLifetime(ring) {} }
    }

    deinit { close() }
}

/// Knows how to open a track's device, and when the open one is no longer the right one.
protocol CaptureSource {
    /// System-wide properties whose change may call for a different device.
    var watchedSystemProperties: [AudioObjectPropertySelector] { get }
    func open(queue: DispatchQueue, onChange: @escaping () -> Void) throws -> CaptureStream
    func isCurrent(_ stream: CaptureStream) -> Bool
}

struct MicrophoneSource: CaptureSource {
    /// Nil follows the system's default input.
    let preferredUID: String?
    let watchedSystemProperties = [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices]

    init(preferredUID: String?) {
        self.preferredUID = preferredUID.flatMap { $0.isEmpty || $0 == "default" ? nil : $0 }
    }

    /// The chosen microphone while it is plugged in, otherwise the default one.
    private var device: AudioObjectID? {
        if let preferredUID,
           let id = AudioObjectID.translate(preferredUID as CFString, with: kAudioHardwarePropertyTranslateUIDToDevice),
           id.read(kAudioDevicePropertyDeviceIsAlive, initial: UInt32(0)) == 1 {
            return id
        }
        return AudioObjectID.system.object(kAudioHardwarePropertyDefaultInputDevice)
    }

    func open(queue: DispatchQueue, onChange: @escaping () -> Void) throws -> CaptureStream {
        // Without permission Core Audio would happily deliver silence.
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw CaptureError.microphoneDenied
        }
        guard let device else { throw CaptureError.noMicrophone }
        return try CaptureStream(
            device: device,
            watching: [(device, kAudioDevicePropertyDeviceIsAlive), (device, kAudioDevicePropertyNominalSampleRate),
                       (device, kAudioDevicePropertyStreamConfiguration)],
            queue: queue, onChange: onChange)
    }

    func isCurrent(_ stream: CaptureStream) -> Bool {
        stream.device == device && stream.device.read(
            kAudioDevicePropertyNominalSampleRate, initial: Float64(0)) == stream.sampleRate
    }
}

/// Everything the Mac plays, except our own sounds. The tap sits ahead of the output device,
/// so switching to AirPods doesn't disturb it, and volume or mute don't change what it hears.
///
/// The tap and aggregate device setup is adapted from Muesli (MIT); see
/// Vendor/THIRD_PARTY_NOTICES.md.
struct SystemAudioSource: CaptureSource {
    let watchedSystemProperties = [kAudioHardwarePropertyDefaultOutputDevice]

    func open(queue: DispatchQueue, onChange: @escaping () -> Void) throws -> CaptureStream {
        try Self.open(
            CATapDescription(stereoGlobalTapButExcludeProcesses: [AudioObjectID.ownProcess].compactMap { $0 }),
            uid: "meeting-audio", queue: queue, onChange: onChange)
    }

    static func open(
        _ description: CATapDescription, uid: String, queue: DispatchQueue, onChange: @escaping () -> Void
    ) throws -> CaptureStream {
        description.name = "Rhapsode Meeting Audio"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var tap = AudioObjectID(kAudioObjectUnknown)
        try CoreAudioError.check(AudioHardwareCreateProcessTap(description, &tap), "listen to the Mac's audio")

        let aggregate: AudioObjectID
        do {
            aggregate = try makeAggregate(uid: uid, tapUID: description.uuid.uuidString)
        } catch {
            AudioHardwareDestroyProcessTap(tap)
            throw error
        }
        return try CaptureStream(
            device: aggregate,
            watching: [(tap, kAudioTapPropertyFormat), (aggregate, kAudioDevicePropertyDeviceIsAlive),
                       (aggregate, kAudioDevicePropertyNominalSampleRate)],
            queue: queue, onChange: onChange,
            onClose: {
                AudioHardwareDestroyAggregateDevice(aggregate)
                AudioHardwareDestroyProcessTap(tap)
            })
    }

    func isCurrent(_ stream: CaptureStream) -> Bool {
        let format = stream.device.read(
            kAudioDevicePropertyStreamFormat, scope: kAudioObjectPropertyScopeInput,
            initial: AudioStreamBasicDescription())
        return format?.mSampleRate == stream.sampleRate
    }

    private static func makeAggregate(uid: String, tapUID: String) throws -> AudioObjectID {
        let name = Bundle.main.bundleIdentifier ?? "com.vishk23.rhapsode"
        var status: OSStatus = noErr
        // Fixed UIDs, because macOS keeps settings for every UID it has ever seen. The second
        // is for when a crashed run still holds the first.
        for uid in ["\(name).\(uid)", "\(name).\(uid)-2"] {
            let description: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Rhapsode Meeting Audio",
                kAudioAggregateDeviceUIDKey: uid,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapListKey: [
                    [kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: true],
                ],
                // Waiting for a tapped app to make sound first can hang Zoom's audio startup.
                kAudioAggregateDeviceTapAutoStartKey: false,
            ]
            var device = AudioObjectID(kAudioObjectUnknown)
            status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &device)
            if status == noErr, device != kAudioObjectUnknown { return device }
        }
        throw CoreAudioError(action: "set up recording of the Mac's audio", status: status)
    }
}

enum CaptureError: LocalizedError {
    case microphoneDenied
    case noMicrophone
    case alreadyRecording

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            "Rhapsode isn't allowed to use the microphone. Turn it on in System Settings > Privacy & Security > Microphone."
        case .noMicrophone: "No microphone is connected."
        case .alreadyRecording: "A meeting is already being recorded."
        }
    }
}
