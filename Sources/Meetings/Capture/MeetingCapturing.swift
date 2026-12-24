import Foundation

/// Records the microphone and the Mac's audio output as two separate tracks.
protocol MeetingCapturing: AnyObject {
    /// 16 kHz mono samples for live use. Called off the main thread. `startTime` is
    /// seconds from the start of the meeting, on one clock shared by both tracks.
    var onSamples: ((_ track: MeetingTrack, _ samples: [Float], _ startTime: TimeInterval) -> Void)? { get set }
    /// 0...1, main thread, for the level meters.
    var onLevel: ((_ track: MeetingTrack, _ level: Float) -> Void)? { get set }
    /// A track stopped working and could not be recovered. The other keeps recording.
    var onTrackFailure: ((_ track: MeetingTrack, _ message: String) -> Void)? { get set }

    /// Writes `mic.caf` and `system.caf` (16 kHz mono PCM16) into `directory` as audio
    /// arrives, readable even after a crash. File position equals meeting time, so gaps
    /// (pause, device change) are padded with silence. Throws only if neither track starts.
    /// `offset` goes on with the files already there, at that many seconds into the meeting.
    func start(directory: URL, microphoneUID: String?, continuingAt offset: TimeInterval?) async throws
    func pause()
    func resume()
    /// Finishes both files.
    func stop() async
}

/// Notices when another app starts or stops using the microphone, i.e. a call.
protocol MeetingDetecting: AnyObject {
    /// Main thread. The app's display name, or nil when the call ended.
    var onCallChange: ((_ appName: String?) -> Void)? { get set }
    func start()
    func stop()
}
