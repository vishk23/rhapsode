import Foundation

/// The rough transcript during a recording. Pieces of the two tracks arrive in any
/// order; each new one can reveal that earlier microphone text was echo.
struct LiveTranscript {
    private struct Piece {
        let id = UUID()
        let track: MeetingTrack
        let start: TimeInterval
        let end: TimeInterval
        let words: [MeetingWord]
        var segment: TranscriptSegment?
    }

    private var pieces: [Piece] = []
    private(set) var segments: [TranscriptSegment] = []

    mutating func add(
        _ words: [MeetingWord], track: MeetingTrack, start: TimeInterval, end: TimeInterval,
        micLevel: Loudness, systemLevel: Loudness, clean: (String) -> String
    ) {
        guard !words.isEmpty else { return }
        pieces.append(Piece(track: track, start: start, end: end, words: words))
        // Echo is judged with the last few minutes, which is enough to learn the room.
        let horizon = end - 180
        let recent = pieces.filter { $0.end > horizon }
        let system = recent.filter { $0.track == .system }.flatMap(\.words).sorted { $0.start < $1.start }
        let mic = recent.filter { $0.track == .mic }.flatMap(\.words).sorted { $0.start < $1.start }
        let kept = Set(EchoRemover.remove(
            from: mic, system: system, micLevel: micLevel, systemLevel: systemLevel).map(\.start))

        for index in pieces.indices where pieces[index].end > horizon {
            let piece = pieces[index]
            let words = piece.track == .system ? piece.words : piece.words.filter { kept.contains($0.start) }
            let text = clean(words.map(\.text).joined(separator: " "))
            guard let first = words.first, let last = words.last, !text.isEmpty else {
                pieces[index].segment = nil
                continue
            }
            pieces[index].segment = TranscriptSegment(
                id: piece.id, start: first.start, end: last.end,
                speaker: piece.track == .mic ? TranscriptSegment.me : TranscriptSegment.them, text: text)
        }
        segments = pieces.compactMap(\.segment).sorted { $0.start < $1.start }
    }
}

/// Notices when a track that should carry sound does not, including one that has
/// stopped delivering anything at all.
struct SilenceWatch {
    /// Long enough that nobody is just thinking, short enough to still save the meeting.
    static let limit: TimeInterval = 60
    /// Even a quiet room is louder than this through a working microphone, and the
    /// permission check's own tone is quieter.
    static let floor: Float = 0.0001
    private var lastSound: TimeInterval
    private(set) var hasHeardAnything = false

    init(startingAt time: TimeInterval) { lastSound = time }

    mutating func heard(level: Float, at time: TimeInterval) {
        guard level > Self.floor else { return }
        lastSound = max(lastSound, time)
        hasHeardAnything = true
    }

    /// Starts the minute again, for silence that has a good reason.
    mutating func excuse(at time: TimeInterval) { lastSound = max(lastSound, time) }

    func isSilent(at time: TimeInterval) -> Bool { time - lastSound >= Self.limit }
}
