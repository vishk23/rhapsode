import AppKit
import AVFoundation
import os

/// Records the microphone and the Mac's audio into two files on one clock.
///
/// Time zero is the call to `start`, or `offset` seconds before it. Pauses count as time and are silent in the files; time
/// the Mac spends asleep doesn't count, in either track.
final class MeetingRecorder: MeetingCapturing {
    private struct State {
        var onSamples: ((MeetingTrack, [Float], TimeInterval) -> Void)?
        var onLevel: ((MeetingTrack, Float) -> Void)?
        var onTrackFailure: ((MeetingTrack, String) -> Void)?
        var tracks: [CaptureTrack] = []
        var isActive = false
    }

    // The callbacks are set on one thread and called on others.
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private var wakeObserver: NSObjectProtocol?

    /// Silence that fills a gap isn't sent; the next `startTime` jumps ahead instead.
    var onSamples: ((MeetingTrack, [Float], TimeInterval) -> Void)? {
        get { state.withLockUnchecked { $0.onSamples } }
        set { state.withLockUnchecked { $0.onSamples = newValue } }
    }
    var onLevel: ((MeetingTrack, Float) -> Void)? {
        get { state.withLockUnchecked { $0.onLevel } }
        set { state.withLockUnchecked { $0.onLevel = newValue } }
    }
    /// Main thread. The track goes on trying, so audio can still come back.
    var onTrackFailure: ((MeetingTrack, String) -> Void)? {
        get { state.withLockUnchecked { $0.onTrackFailure } }
        set { state.withLockUnchecked { $0.onTrackFailure = newValue } }
    }

    init() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.tracks.forEach { $0.wokeFromSleep() } }
    }

    deinit {
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
    }

    private var tracks: [CaptureTrack] { state.withLockUnchecked { $0.tracks } }

    func start(directory: URL, microphoneUID: String?, continuingAt offset: TimeInterval?) async throws {
        let isFree = state.withLockUnchecked { state in
            defer { state.isActive = true }
            return !state.isActive
        }
        guard isFree else { throw CaptureError.alreadyRecording }

        let origin = CaptureClock.now - (offset ?? 0)
        let continuing = offset != nil
        let system = makeTrack(.system, SystemAudioSource(), directory, origin, continuing)
        let mic = makeTrack(.mic, MicrophoneSource(preferredUID: microphoneUID), directory, origin, continuing)
        state.withLockUnchecked { $0.tracks = [mic, system] }

        // Call audio starts at once, even while macOS is still asking about the microphone.
        async let systemProblem = Self.begin(system)
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        async let micProblem = Self.begin(mic)
        let problems = await (mic: micProblem, system: systemProblem)

        if let micError = problems.mic, problems.system != nil {
            await mic.discard()
            await system.discard()
            state.withLockUnchecked { $0.tracks = []; $0.isActive = false }
            throw micError
        }
        if let error = problems.mic { report(.mic, error.localizedDescription) }
        if let error = problems.system { report(.system, error.localizedDescription) }
    }

    func pause() { tracks.forEach { $0.pause() } }
    func resume() { tracks.forEach { $0.resume() } }

    func stop() async {
        await withTaskGroup(of: Void.self) { group in
            for track in tracks { group.addTask { await track.stop() } }
        }
        state.withLockUnchecked { $0.tracks = []; $0.isActive = false }
    }

    private static func begin(_ track: CaptureTrack) async -> Error? {
        do { return try await track.start() } catch { return error }
    }

    private func makeTrack(
        _ track: MeetingTrack, _ source: CaptureSource, _ directory: URL, _ origin: TimeInterval,
        _ continuing: Bool
    ) -> CaptureTrack {
        CaptureTrack(
            track: track, source: source,
            url: directory.appendingPathComponent("\(track.rawValue).caf"), origin: origin, continuing: continuing,
            events: .init(
                samples: { [weak self] samples, time in self?.onSamples?(track, samples, time) },
                level: { [weak self] level in DispatchQueue.main.async { self?.onLevel?(track, level) } },
                failure: { [weak self] message in self?.report(track, message) }))
    }

    private func report(_ track: MeetingTrack, _ message: String) {
        DispatchQueue.main.async { self.onTrackFailure?(track, message) }
    }
}
