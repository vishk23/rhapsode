import Foundation

/// One transcribed word with its place in the meeting.
struct MeetingWord: Equatable, Sendable {
    var text: String
    var start: TimeInterval
    var end: TimeInterval

    init(text: String, start: TimeInterval, end: TimeInterval) {
        self.text = text
        self.start = start
        // The recogniser stretches the last word before a pause up to the next word,
        // which would hide the pause.
        self.end = min(max(end, start), start + 0.4 + 0.08 * Double(text.count))
    }
}

/// On speakers, the microphone also hears the other people. Removes their words from the
/// microphone's transcript and leaves the user's.
///
/// Two things identify an echo together: the same words appear on the call track a
/// constant moment earlier, and they are as loud as the call at that moment would make
/// them. A user repeating someone is later than the echo; a user talking over someone is
/// louder than it.
enum EchoRemover {
    static func remove(
        from mic: [MeetingWord], system: [MeetingWord], micLevel: Loudness, systemLevel: Loudness
    ) -> [MeetingWord] {
        guard !mic.isEmpty, !system.isEmpty else { return mic }
        let runs = split(mic)

        // First pass: only unbroken copies, to learn this room's delay and level.
        var anchors: [Anchor] = []
        for run in runs {
            for copy in unbroken(align(mic[run], system, lag: -0.4...1.2), mic, system) {
                for match in copy {
                    let source = system[match.system]
                    let word = mic[match.mic]
                    let played = systemLevel.level(from: source.start, to: source.end)
                    guard played > 0.002 else { continue }
                    anchors.append(Anchor(
                        time: word.start, lag: word.start - source.start,
                        gain: micLevel.level(from: word.start, to: word.end) / played))
                }
            }
        }
        // One short phrase in common can be chance.
        guard anchors.count >= 6 else { return mic }
        let lag = median(anchors.map(\.lag))
        // Recogniser timestamps move in steps of 0.08 s and shift a little per window.
        let window = (lag - 0.4)...(lag + 0.4)

        var isEcho = [Bool](repeating: false, count: mic.count)
        var loudness = [Float](repeating: .infinity, count: mic.count)
        for run in runs {
            // The user may move or change the volume, so use what was learned nearby.
            let middle = mic[run.lowerBound].start
            let gain = median(
                anchors.sorted { abs($0.time - middle) < abs($1.time - middle) }.prefix(40).map(\.gain))
            let matched = Set(align(mic[run], system, lag: window).map(\.mic))
            for index in run {
                let word = mic[index]
                let played = systemLevel.level(from: word.start - lag - 0.1, to: word.end - lag + 0.1)
                // Nothing was playing, so this can only be the user.
                guard played > 0.003 else { continue }
                let ratio = micLevel.level(from: word.start, to: word.end) / max(gain * played, 0.0001)
                loudness[index] = ratio
                // A matching word must be far too loud to be the user's; one that does not
                // match may be a misheard echo, so there the level alone decides.
                isEcho[index] = ratio < (matched.contains(index) ? 3 : 1.5)
            }
            smooth(run, mic, &isEcho, loudness)
        }
        return zip(mic, isEcho).filter { !$0.1 }.map(\.0)
    }

    private struct Anchor {
        let time: TimeInterval
        let lag: TimeInterval
        let gain: Float
    }

    /// Four or more matching words in a row, at a steady delay.
    private static func unbroken(
        _ matches: [(mic: Int, system: Int)], _ mic: [MeetingWord], _ system: [MeetingWord]
    ) -> [[(mic: Int, system: Int)]] {
        var copies: [[(mic: Int, system: Int)]] = []
        for match in matches {
            if let last = copies.last?.last, match.mic - last.mic <= 2, match.system - last.system <= 2,
               abs((mic[match.mic].start - system[match.system].start)
                    - (mic[last.mic].start - system[last.system].start)) < 0.3 {
                copies[copies.count - 1].append(match)
            } else {
                copies.append([match])
            }
        }
        return copies.filter { $0.count >= 4 }
    }

    /// One stray word is far more often a slip in the measurement than one real word in
    /// the middle of someone else's sentence, or one echoed word inside the user's.
    private static func smooth(
        _ run: Range<Int>, _ words: [MeetingWord], _ isEcho: inout [Bool], _ loudness: [Float]
    ) {
        guard run.count >= 3 else { return }
        for index in (run.lowerBound + 1)..<(run.upperBound - 1)
        where isEcho[index - 1] == isEcho[index + 1] && isEcho[index] != isEcho[index - 1] {
            if isEcho[index] || loudness[index] < 3 { isEcho[index] = isEcho[index - 1] }
        }
    }

    /// Stretches without a pause, short enough to align quickly.
    private static func split(_ words: [MeetingWord]) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        var start = 0
        for index in 1..<max(words.count, 1)
        where words[index].start - words[index - 1].end > 0.7 || index - start >= 60 {
            runs.append(start..<index)
            start = index
        }
        runs.append(start..<words.count)
        return runs
    }

    /// Longest common subsequence of similar words whose delay is within `lag`.
    private static func align(
        _ mic: ArraySlice<MeetingWord>, _ system: [MeetingWord], lag: ClosedRange<TimeInterval>
    ) -> [(mic: Int, system: Int)] {
        guard let first = mic.first, let last = mic.last else { return [] }
        let low = firstIndex(in: system, startingAt: first.start - lag.upperBound)
        let high = firstIndex(in: system, startingAt: last.start - lag.lowerBound + 0.001)
        guard low < high else { return [] }
        let micWords = mic.map { normalized($0.text) }
        let systemWords = system[low..<high].map { normalized($0.text) }
        let columns = systemWords.count
        var table = [[Int32]](repeating: [Int32](repeating: 0, count: columns + 1), count: mic.count + 1)

        func matches(_ row: Int, _ column: Int) -> Bool {
            lag.contains(mic[mic.startIndex + row].start - system[low + column].start)
                && similar(micWords[row], systemWords[column])
        }
        for row in stride(from: mic.count - 1, through: 0, by: -1) {
            for column in stride(from: columns - 1, through: 0, by: -1) {
                table[row][column] = matches(row, column)
                    ? table[row + 1][column + 1] + 1
                    : max(table[row + 1][column], table[row][column + 1])
            }
        }
        var result: [(mic: Int, system: Int)] = []
        var row = 0, column = 0
        while row < mic.count, column < columns {
            if matches(row, column) {
                result.append((mic.startIndex + row, low + column))
                row += 1
                column += 1
            } else if table[row + 1][column] >= table[row][column + 1] {
                row += 1
            } else {
                column += 1
            }
        }
        return result
    }

    private static func firstIndex(in words: [MeetingWord], startingAt time: TimeInterval) -> Int {
        var low = 0, high = words.count
        while low < high {
            let middle = (low + high) / 2
            if words[middle].start < time { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private static func normalized(_ text: String) -> [Character] {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Echoes are quiet and reverberant, so the recogniser often misspells them.
    private static func similar(_ a: [Character], _ b: [Character]) -> Bool {
        if a == b { return !a.isEmpty }
        let longest = max(a.count, b.count)
        guard longest >= 4, abs(a.count - b.count) <= longest / 3 else { return false }
        var row = Array(0...b.count)
        for i in 1...max(a.count, 1) where i <= a.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...max(b.count, 1) where j <= b.count {
                let above = row[j]
                row[j] = min(above + 1, row[j - 1] + 1, diagonal + (a[i - 1] == b[j - 1] ? 0 : 1))
                diagonal = above
            }
        }
        return row[b.count] * 3 <= longest
    }

    private static func median<T: BinaryFloatingPoint>(_ values: [T]) -> T {
        guard !values.isEmpty else { return 0 }
        return values.sorted()[values.count / 2]
    }
}
