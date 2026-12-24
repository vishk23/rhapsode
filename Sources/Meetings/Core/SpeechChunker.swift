import Foundation

/// A piece of one track, ready to transcribe.
struct SpeechChunk: Sendable {
    let samples: [Float]
    /// Seconds from the start of the meeting.
    let start: TimeInterval
    var end: TimeInterval { start + Double(samples.count) / SpeechChunker.sampleRate }
}

/// Cuts a stream of 16 kHz audio into pieces at pauses and skips dead silence.
///
/// Only near-digital silence is ever thrown away. Quiet audio costs a little compute;
/// a quiet voice taken for silence would cost the user words.
struct SpeechChunker {
    struct Limits {
        /// Once a piece is this long, any clear pause ends it. `nil` waits for `target`.
        var eagerCut: TimeInterval?
        /// A pause this long ends a piece of any length.
        var idlePause: TimeInterval
        /// Pieces normally end at the last pause before this. One model window is 15 s.
        var target: TimeInterval
        /// Where a piece is cut even though nobody paused.
        var maximum: TimeInterval

        /// Text soon after it was said.
        static let live = Limits(eagerCut: 5, idlePause: 1.2, target: 14.5, maximum: 14.5)
        /// Best accuracy: windows as full as possible, and a sentence spoken without a
        /// breath stays whole. Past 15 s the engine overlaps its own windows, which
        /// loses less than a cut through a word.
        static let final = Limits(eagerCut: nil, idlePause: 2, target: 14.5, maximum: 40)
    }

    static let sampleRate = 16_000.0
    static let frameSize = 480
    private static let frameSeconds = Double(frameSize) / sampleRate
    /// Below the quietest real speech seen from a working microphone (0.0023).
    static let silenceFloor: Float = 0.001
    /// Kept before the first sound so its onset is not clipped.
    private static let preRollFrames = 10

    private let limits: Limits
    private var samples: [Float] = []
    private var levels: [Float] = []
    private var start: TimeInterval = 0
    private var nextTime: TimeInterval?
    private var partialFrame: [Float] = []
    private var peak: Float = 0
    private var quietFrames = 0

    init(limits: Limits) { self.limits = limits }

    var isEmpty: Bool { samples.isEmpty && partialFrame.isEmpty }

    /// `time` is when `block` starts. Silent gaps are not delivered, so `time` can jump.
    mutating func append(_ block: [Float], at time: TimeInterval) -> [SpeechChunk] {
        var finished: [SpeechChunk] = []
        var block = block
        var time = time
        if let expected = nextTime {
            let gap = time - expected
            if abs(gap) > limits.idlePause {
                if let chunk = finish() { finished.append(chunk) }
            } else if gap > 0.02 {
                // Filled in, so the words after it keep their time and the pause is seen.
                block.insert(contentsOf: repeatElement(0, count: Int(gap * Self.sampleRate)), at: 0)
                time = expected
            }
        }
        if samples.isEmpty { start = time - Double(partialFrame.count) / Self.sampleRate }
        nextTime = time + Double(block.count) / Self.sampleRate

        var pending = partialFrame
        pending.append(contentsOf: block)
        var offset = 0
        while offset + Self.frameSize <= pending.count {
            let frame = pending[offset..<(offset + Self.frameSize)]
            offset += Self.frameSize
            if let chunk = add(frame) { finished.append(chunk) }
        }
        partialFrame = Array(pending[offset...])
        return finished
    }

    /// Whatever is left, at the end of the recording.
    mutating func finish() -> SpeechChunk? {
        samples.append(contentsOf: partialFrame)
        partialFrame = []
        nextTime = nil
        return take(frames: levels.count, wholeBuffer: true)
    }

    private mutating func add(_ frame: ArraySlice<Float>) -> SpeechChunk? {
        let level = Loudness.rms(frame)
        samples.append(contentsOf: frame)
        levels.append(level)

        if peak < Self.silenceFloor, level < Self.silenceFloor {
            let extra = levels.count - Self.preRollFrames
            if extra > 0 { discard(frames: extra) }
            return nil
        }
        peak = max(peak, level)
        quietFrames = isQuiet(level) ? quietFrames + 1 : 0

        let length = Double(levels.count) * Self.frameSeconds
        let pause = Double(quietFrames) * Self.frameSeconds
        if pause >= limits.idlePause { return take(frames: levels.count) }
        if let eagerCut = limits.eagerCut, length >= eagerCut, pause >= 0.45 {
            return take(frames: levels.count)
        }
        guard length >= limits.target else { return nil }
        if length < limits.target + Self.frameSeconds, let cut = latestPause() { return take(frames: cut) }
        if length >= limits.maximum { return take(frames: quietestRecentFrame()) }
        if limits.maximum > limits.target, pause >= 0.15 { return take(frames: levels.count) }
        return nil
    }

    /// Relative to the loudest moment of the piece, so it works for quiet and loud
    /// microphones and with room noise.
    private func isQuiet(_ level: Float) -> Bool { level < max(Self.silenceFloor, 0.15 * peak) }

    /// Middle of the last pause of 0.24 s or more in the second half of the piece.
    private func latestPause() -> Int? {
        var run = 0
        for index in stride(from: levels.count - 1, through: levels.count / 2, by: -1) {
            if isQuiet(levels[index]) {
                run += 1
            } else {
                if run >= 8 { return index + 1 + run / 2 }
                run = 0
            }
        }
        return nil
    }

    private func quietestRecentFrame() -> Int {
        let from = max(levels.count - Int(5 / Self.frameSeconds), 1)
        // Three frames together, so one zero crossing between syllables does not win.
        func loudness(around index: Int) -> Float { levels[(index - 1)...(index + 1)].reduce(0, +) }
        let candidates = from..<max(from, levels.count - 1)
        return candidates.min { loudness(around: $0) < loudness(around: $1) } ?? levels.count
    }

    private mutating func take(frames: Int, wholeBuffer: Bool = false) -> SpeechChunk? {
        let count = wholeBuffer ? samples.count : frames * Self.frameSize
        let chunk = SpeechChunk(samples: Array(samples.prefix(count)), start: start)
        let audible = peak >= Self.silenceFloor
        discard(frames: frames, samples: count)
        peak = levels.max() ?? 0
        quietFrames = levels.reversed().prefix { isQuiet($0) }.count
        return audible && !chunk.samples.isEmpty ? chunk : nil
    }

    private mutating func discard(frames: Int, samples count: Int? = nil) {
        let count = count ?? frames * Self.frameSize
        samples.removeFirst(min(count, samples.count))
        levels.removeFirst(min(frames, levels.count))
        start += Double(count) / Self.sampleRate
    }
}

/// How loud a track was over time, at 30 ms steps. An hour is under half a megabyte.
struct Loudness: Sendable {
    static let step = Double(SpeechChunker.frameSize) / SpeechChunker.sampleRate
    private var levels: [Float] = []
    private var partial: [Float] = []

    init() {}

    static func rms(_ samples: some Collection<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        return (sum / Float(samples.count)).squareRoot()
    }

    mutating func append(_ block: [Float], at time: TimeInterval) {
        let expected = Double(levels.count) * Self.step + Double(partial.count) / SpeechChunker.sampleRate
        if time - expected > 0.05 {
            partial = []
            let target = Int((time / Self.step).rounded())
            if target > levels.count {
                levels.append(contentsOf: repeatElement(0, count: target - levels.count))
            }
        }
        var pending = partial
        pending.append(contentsOf: block)
        var offset = 0
        while offset + SpeechChunker.frameSize <= pending.count {
            levels.append(Self.rms(pending[offset..<(offset + SpeechChunker.frameSize)]))
            offset += SpeechChunker.frameSize
        }
        partial = Array(pending[offset...])
    }

    /// Mean level between two times.
    func level(from start: TimeInterval, to end: TimeInterval) -> Float {
        let first = max(0, Int(start / Self.step))
        let last = min(levels.count, max(first + 1, Int((end / Self.step).rounded(.up))))
        guard first < last else { return 0 }
        var sum: Float = 0
        for level in levels[first..<last] { sum += level * level }
        return (sum / Float(last - first)).squareRoot()
    }
}
