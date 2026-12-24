import Combine
import Foundation

/// Everything the UI needs for meetings. The UI only reads the published state and
/// calls these methods; it never touches capture, transcription or storage directly.
@MainActor
final class MeetingController: ObservableObject {
    static let shared = MeetingController()

    enum RecordingState: Equatable { case idle, starting, recording, paused, stopping }

    @Published private(set) var recordingState: RecordingState = .idle
    @Published private(set) var activeMeetingID: UUID?
    /// Recorded time so far, not counting pauses.
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var micLevel: Float = 0
    @Published private(set) var systemLevel: Float = 0
    /// Rough transcript while recording, oldest first. Replaced by the final one afterwards.
    /// This is also the feed a future live assistant will read.
    @Published private(set) var liveSegments: [TranscriptSegment] = []
    /// Problems worth showing during a recording ("Can't hear the call").
    @Published private(set) var warning: String?
    /// Name of an app that seems to be in a call that isn't being recorded.
    @Published private(set) var detectedCallApp: String?
    /// Newest first.
    @Published private(set) var meetings: [Meeting] = []

    /// Called once at launch: loads saved meetings, recovers interrupted ones, starts call detection.
    func activate() {}

    func startRecording(sourceApp: String? = nil) async {}
    func pause() {}
    func resume() {}
    func stopRecording() async {}
    func dismissDetectedCall() {}

    func updateUserNotes(_ text: String, for id: UUID) {}
    /// Edits by the user; marks the notes as edited so they aren't silently replaced.
    func updateNotes(_ markdown: String, for id: UUID) {}
    func rename(_ id: UUID, to title: String) {}
    func setSpeakerName(_ name: String, for key: String, in id: UUID) {}
    /// Writes the notes again with a template, e.g. after renaming speakers.
    func regenerateNotes(for id: UUID, templateID: String) async {}
    /// Runs again from the saved audio. For `.failed` meetings.
    func reprocess(_ id: UUID) async {}
    func delete(_ id: UUID) {}
    /// Matches title, notes and transcript.
    func search(_ query: String) -> [Meeting] { meetings }
    func audioURL(for id: UUID, track: MeetingTrack) -> URL? { nil }
    /// Notes plus transcript, for copy and export.
    func markdownExport(for id: UUID) -> String { "" }
}

struct MeetingTemplate: Identifiable, Equatable {
    let id: String
    let name: String
    /// Added to the note-writing prompt.
    let instructions: String

    /// First one is the default.
    static let all: [MeetingTemplate] = [MeetingTemplate(id: "general", name: "General", instructions: "")]
}
