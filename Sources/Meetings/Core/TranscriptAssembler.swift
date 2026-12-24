import Foundation

/// A stretch of the call track that the diarizer gave to one speaker.
struct SpeakerSpan: Equatable, Sendable {
    var speaker: String
    var start: TimeInterval
    var end: TimeInterval
}

struct SpokenPiece: Equatable {
    var speaker: String
    var word: MeetingWord
}

/// Turns timed words into the transcript people read.
enum TranscriptAssembler {
    // MARK: Speakers

    /// Labels each word "S1", "S2", ... in order of first appearance. Without usable
    /// speaker data every word is "them".
    static func assignSpeakers(to words: [MeetingWord], from spans: [SpeakerSpan]) -> [SpokenPiece] {
        guard !words.isEmpty else { return [] }
        let spans = spans.sorted { $0.start < $1.start }
        guard !spans.isEmpty else {
            return words.map { SpokenPiece(speaker: TranscriptSegment.them, word: $0) }
        }

        var labels: [String] = []
        var firstCandidate = 0
        // Spans overlap, so an early long one can still be open; this bounds the look-back.
        let longest = spans.map { $0.end - $0.start }.max() ?? 0
        for word in words {
            while firstCandidate < spans.count, spans[firstCandidate].start < word.start - longest - 2 {
                firstCandidate += 1
            }
            var overlap: [String: TimeInterval] = [:]
            var nearest: (speaker: String, distance: TimeInterval)?
            for span in spans[firstCandidate...] {
                if span.start > word.end + 2 { break }
                let shared = min(span.end, word.end) - max(span.start, word.start)
                if shared > 0 { overlap[span.speaker, default: 0] += shared }
                if nearest == nil || -shared < nearest!.distance { nearest = (span.speaker, -shared) }
            }
            let previous = labels.last
            let best = overlap.values.max() ?? 0
            if let previous, let shared = overlap[previous], shared >= best * 0.9 {
                // Two people at once: stay with whoever was already talking.
                labels.append(previous)
            } else if let speaker = overlap.filter({ $0.value == best }).keys.sorted().first {
                labels.append(speaker)
            } else {
                labels.append(nearest?.speaker ?? previous ?? spans[0].speaker)
            }
        }
        settle(&labels, words)
        absorbPhantoms(&labels, words)

        var names: [String: String] = [:]
        return zip(words, labels).map { word, label in
            let name = names[label] ?? "S\(names.count + 1)"
            names[label] = name
            return SpokenPiece(speaker: name, word: word)
        }
    }

    /// Diarizer edges are off by a few tenths of a second, which strands a word or two of
    /// a sentence with the wrong person. People change at sentence ends.
    private static func settle(_ labels: inout [String], _ words: [MeetingWord]) {
        for sentence in sentences(words) where Set(labels[sentence]).count > 1 {
            var counts: [String: Int] = [:]
            for label in labels[sentence] { counts[label, default: 0] += 1 }
            let main = counts.max { ($0.value, $1.key) < ($1.value, $0.key) }!.key
            var index = sentence.lowerBound
            while index < sentence.upperBound {
                var end = index
                while end < sentence.upperBound, labels[end] == labels[index] { end += 1 }
                if labels[index] != main, end - index <= 2 {
                    for position in index..<end { labels[position] = main }
                }
                index = end
            }
        }
    }

    /// A "speaker" heard for a second in total is a cough or a clustering slip.
    private static func absorbPhantoms(_ labels: inout [String], _ words: [MeetingWord]) {
        var spoken: [String: TimeInterval] = [:]
        for (label, word) in zip(labels, words) { spoken[label, default: 0] += word.end - word.start }
        let real = Set(spoken.filter { $0.value >= 1 }.keys)
        guard !real.isEmpty, real.count < spoken.count else { return }
        for index in labels.indices where !real.contains(labels[index]) {
            let before = labels[..<index].last { real.contains($0) }
            let after = labels[index...].first { real.contains($0) }
            labels[index] = before ?? after ?? labels[index]
        }
    }

    // MARK: Turns

    /// Merges both tracks into turns. `clean` fixes up a turn's text; an empty result drops it.
    static func turns(from pieces: [SpokenPiece], clean: (String) -> String = { $0 }) -> [TranscriptSegment] {
        var utterances: [Utterance] = []
        for (_, track) in Dictionary(grouping: pieces, by: { $0.speaker == TranscriptSegment.me }) {
            let track = track.sorted { $0.word.start < $1.word.start }
            for range in sentences(track.map(\.word)) {
                var index = range.lowerBound
                while index < range.upperBound {
                    var end = index
                    while end < range.upperBound, track[end].speaker == track[index].speaker { end += 1 }
                    utterances.append(Utterance(speaker: track[index].speaker, words: track[index..<end].map(\.word)))
                    index = end
                }
            }
        }
        // By start, so a "yeah" in the middle of a long sentence follows that sentence
        // instead of cutting it in two.
        utterances.sort { ($0.start, $0.speaker) < ($1.start, $1.speaker) }

        var turns: [Utterance] = []
        for utterance in utterances {
            if let last = turns.last, last.speaker == utterance.speaker,
               utterance.start - last.end < 6, last.words.count + utterance.words.count <= 110 {
                turns[turns.count - 1].words += utterance.words
            } else {
                turns.append(utterance)
            }
        }
        return turns.compactMap { turn in
            let text = clean(turn.words.map(\.text).joined(separator: " "))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
            return TranscriptSegment(start: turn.start, end: turn.end, speaker: turn.speaker, text: text)
        }
    }

    private struct Utterance {
        let speaker: String
        var words: [MeetingWord]
        var start: TimeInterval { words[0].start }
        var end: TimeInterval { words.map(\.end).max() ?? start }
    }

    private static func sentences(_ words: [MeetingWord]) -> [Range<Int>] {
        guard !words.isEmpty else { return [] }
        var result: [Range<Int>] = []
        var start = 0
        for index in words.indices.dropFirst() {
            let previous = words[index - 1]
            let ended = previous.text.last.map { ".?!".contains($0) } ?? false
            if ended || words[index].start - previous.end > 1 {
                result.append(start..<index)
                start = index
            }
        }
        result.append(start..<words.count)
        return result
    }
}
