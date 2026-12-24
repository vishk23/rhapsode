import Foundation

/// A transcript line ready to draw.
struct UITranscriptRow: Identifiable, Equatable {
    let id: UUID
    let start: TimeInterval
    let speaker: String
    let text: String
    /// The speaker changed here, so the name is shown.
    let startsTurn: Bool
}

enum UITranscript {
    static func rows(_ segments: [TranscriptSegment]) -> [UITranscriptRow] {
        var previous: String?
        return segments.compactMap { segment in
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            defer { previous = segment.speaker }
            return UITranscriptRow(id: segment.id, start: segment.start, speaker: segment.speaker,
                                   text: text, startsTurn: segment.speaker != previous)
        }
    }

    /// The last line that has started by `time`. Rows are in time order.
    static func rowID(at time: TimeInterval, in rows: [UITranscriptRow]) -> UUID? {
        var (low, high) = (0, rows.count)
        while low < high {
            let middle = (low + high) / 2
            if rows[middle].start <= time { low = middle + 1 } else { high = middle }
        }
        return low == 0 ? nil : rows[low - 1].id
    }

    static func plainText(_ rows: [UITranscriptRow], name: (String) -> String) -> String {
        rows.map { "[\(UITimeText.clock($0.start))] \(name($0.speaker)): \($0.text)" }.joined(separator: "\n")
    }
}
