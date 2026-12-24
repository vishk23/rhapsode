import Foundation

/// Titles, search and export: everything that turns a meeting into plain text.
enum MeetingText {
    /// Used until the notes give the meeting a real title. Also how a title the user
    /// typed is told apart from one the app made up.
    static func defaultTitle(sourceApp: String?, createdAt: Date) -> String {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMdjmm")
        let kind = sourceApp.map { "\($0) call" } ?? "Meeting"
        return "\(kind), \(formatter.string(from: createdAt))"
    }

    static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    static func searchable(_ meeting: Meeting) -> String {
        let speakers = meeting.speakerNames.values.joined(separator: "\n")
        return folded(
            ([meeting.title, meeting.sourceApp ?? "", speakers, meeting.userNotes, meeting.notes]
                + meeting.segments.map(\.text)).joined(separator: "\n"))
    }

    /// Every word must appear somewhere, in any order.
    static func matches(_ searchable: String, query: String) -> Bool {
        folded(query).split(whereSeparator: \.isWhitespace).allSatisfy { searchable.contains($0) }
    }

    static func timestamp(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }

    static func markdown(_ meeting: Meeting) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .long
        formatter.timeStyle = .short
        var details = [formatter.string(from: meeting.createdAt)]
        if meeting.duration >= 60 { details.append("\(Int((meeting.duration / 60).rounded())) min") }
        if let app = meeting.sourceApp { details.append(app) }

        var parts = ["# \(meeting.title)", details.joined(separator: " · ")]
        func add(_ heading: String, _ body: String) {
            let body = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { parts.append("## \(heading)\n\n\(body)") }
        }
        let notes = meeting.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty { parts.append(notes) }
        add("My notes", meeting.userNotes)
        add("Transcript", meeting.segments.map {
            "**\(meeting.displayName(forSpeaker: $0.speaker))** (\(timestamp($0.start))): \($0.text)"
        }.joined(separator: "\n\n"))
        return parts.joined(separator: "\n\n") + "\n"
    }
}
