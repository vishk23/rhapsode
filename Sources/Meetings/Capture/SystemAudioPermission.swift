import AppKit
import AVFoundation

/// macOS asks about system audio only when a tap first runs, and offers no way to look up the
/// answer. A refused tap still runs, but hears exact zeros, which is also what a quiet Mac
/// sounds like. So the check makes its own sound, far too quiet for a person, and listens for
/// it with a tap on this app alone.
enum SystemAudioPermission {
    static let deniedMessage = "Rhapsode can't hear the other side of the call. Enable Rhapsode under System Settings > Privacy & Security > Screen & System Audio Recording."

    /// Brings up the system's question if it hasn't been answered yet, and reports whether
    /// system audio can be heard right now. Nil if that couldn't be tested. Records nothing.
    @discardableResult
    static func request() async -> Bool? {
        await withCheckedContinuation { continuation in
            check { continuation.resume(returning: $0) }
        }
    }

    /// `completion` runs on a background queue.
    static func check(completion: @escaping (Bool?) -> Void) {
        let queue = DispatchQueue(label: "com.vishk23.rhapsode.meeting.permission", qos: .utility)
        queue.async {
            // Playing first also makes this process known to Core Audio, which the tap needs.
            guard let player = try? AVAudioPlayer(data: probeSound), player.play(),
                  let own = AudioObjectID.ownProcess,
                  let stream = try? SystemAudioSource.open(
                      CATapDescription(stereoMixdownOfProcesses: [own]), uid: "permission-check",
                      queue: queue, onChange: {}) else { return completion(nil) }
            queue.asyncAfter(deadline: .now() + 1.5) {
                let samples = stream.ring.read(sampleRate: stream.sampleRate).flatMap(\.samples)
                stream.close()
                player.stop()
                completion(samples.isEmpty ? nil : samples.contains { $0 != 0 })
            }
        }
    }

    @MainActor
    static func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    /// Two seconds of a 200 Hz tone at about -80 dB, as a WAV file.
    private static let probeSound: Data = {
        let rate = 16_000
        let samples = (0..<rate * 2).map { Int16(3 * sin(2 * .pi * 200 * Double($0) / Double(rate))).littleEndian }
        func little<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        let body = samples.withUnsafeBytes { Data($0) }
        var wav = Data("RIFF".utf8) + little(UInt32(36 + body.count)) + Data("WAVEfmt ".utf8) + little(UInt32(16))
        wav += little(UInt16(1)) + little(UInt16(1)) + little(UInt32(rate)) + little(UInt32(rate * 2))
        wav += little(UInt16(2)) + little(UInt16(16)) + Data("data".utf8) + little(UInt32(body.count)) + body
        return wav
    }()
}
