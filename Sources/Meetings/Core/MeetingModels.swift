import Foundation

/// One saved meeting. Stored as `meeting.json` in its own folder next to its audio.
public struct Meeting: Codable, Identifiable, Equatable, Sendable {
    public enum Status: Codable, Equatable, Sendable {
        case recording
        /// Audio is saved; transcript or notes are still being made.
        case processing(String)
        case ready
        /// Audio (and maybe the transcript) is safe, but a later step failed. Retryable.
        case failed(String)
    }

    public var id: UUID
    public var title: String
    public var createdAt: Date
    public var duration: TimeInterval
    /// Display name of the call app, when known ("Zoom", "Google Chrome").
    public var sourceApp: String?
    public var status: Status
    /// What the user typed during the meeting. Never overwritten by generated notes.
    public var userNotes: String
    /// Generated notes, in Markdown. The user may edit them.
    public var notes: String
    public var notesEditedByUser: Bool
    public var templateID: String
    public var segments: [TranscriptSegment]
    /// Speaker key to display name, e.g. "S1": "Dana". "me" defaults to "Me".
    public var speakerNames: [String: String]
    /// File names inside the meeting's folder.
    public var micAudioFile: String?
    public var systemAudioFile: String?
    /// Questions the user wanted answered. Optional because older meetings have none on disk.
    public var goals: [MeetingGoal]?
    /// The brief used for it, as it was then.
    public var brief: MeetingBrief?

    public init(
        id: UUID = UUID(), title: String, createdAt: Date = Date(), duration: TimeInterval = 0,
        sourceApp: String? = nil, status: Status = .recording, userNotes: String = "", notes: String = "",
        notesEditedByUser: Bool = false, templateID: String = "general", segments: [TranscriptSegment] = [],
        speakerNames: [String: String] = [:], micAudioFile: String? = nil, systemAudioFile: String? = nil,
        goals: [MeetingGoal]? = nil
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.duration = duration
        self.sourceApp = sourceApp
        self.status = status
        self.userNotes = userNotes
        self.notes = notes
        self.notesEditedByUser = notesEditedByUser
        self.templateID = templateID
        self.segments = segments
        self.speakerNames = speakerNames
        self.micAudioFile = micAudioFile
        self.systemAudioFile = systemAudioFile
        self.goals = goals
    }

    public func displayName(forSpeaker key: String) -> String {
        if let name = speakerNames[key], !name.isEmpty { return name }
        if key == TranscriptSegment.me { return "Me" }
        if key.hasPrefix("S"), let number = Int(key.dropFirst()) { return "Speaker \(number)" }
        return "Them"
    }
}

public struct TranscriptSegment: Codable, Identifiable, Equatable, Sendable {
    /// The user's own microphone.
    public static let me = "me"
    /// Call audio before speakers have been told apart. Afterwards: "S1", "S2", ...
    public static let them = "them"

    public var id: UUID
    /// Seconds from the start of the meeting.
    public var start: TimeInterval
    public var end: TimeInterval
    public var speaker: String
    public var text: String

    public init(id: UUID = UUID(), start: TimeInterval, end: TimeInterval, speaker: String, text: String) {
        self.id = id
        self.start = start
        self.end = end
        self.speaker = speaker
        self.text = text
    }
}

public enum MeetingTrack: String, Codable, Sendable { case mic, system }
