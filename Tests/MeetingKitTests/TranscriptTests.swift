import XCTest
@testable import MeetingKit

final class TranscriptTests: XCTestCase {
    private func words(_ text: String, at start: TimeInterval, step: TimeInterval = 0.3) -> [MeetingWord] {
        text.split(separator: " ").enumerated().map {
            MeetingWord(text: String($0.element), start: start + Double($0.offset) * step,
                        end: start + Double($0.offset + 1) * step)
        }
    }

    /// Sound at `level` under each word.
    private func loudness(_ parts: [([MeetingWord], Float)], length: TimeInterval = 60) -> Loudness {
        var samples = [Float](repeating: 0, count: Int(length * 16_000))
        for (words, level) in parts {
            for word in words {
                for index in Int(word.start * 16_000)..<Int((word.start + 0.3) * 16_000) { samples[index] += level }
            }
        }
        var result = Loudness()
        result.append(samples, at: 0)
        return result
    }

    private func text(_ words: [MeetingWord]) -> String { words.map(\.text).joined(separator: " ") }

    // MARK: Echo

    private let said = "The budget is capped at fifteen thousand until April and we need a decision soon."

    func testEchoIsRemovedEvenWhenMisheard() {
        let system = words(said, at: 5)
        let echo = words("the budget is capped at fifteen thousand until Abril and we need a decision soon", at: 5.12)
        let own = words("Okay let me check with finance.", at: 12)
        let result = EchoRemover.remove(
            from: echo + own, system: system,
            micLevel: loudness([(echo, 0.02), (own, 0.1)]), systemLevel: loudness([(system, 0.1)]))
        XCTAssertEqual(text(result), "Okay let me check with finance.")
    }

    func testUserTalkingOverTheCallIsKept() {
        let system = words(said, at: 5)
        let echo = words(String(said.prefix(37)), at: 5.1)
        let own = words("wait no sorry which budget exactly", at: echo.last!.start + 0.3)
        let result = EchoRemover.remove(
            from: echo + own, system: system,
            micLevel: loudness([(echo, 0.02), (own, 0.12)]), systemLevel: loudness([(system, 0.1)]))
        XCTAssertEqual(text(result), text(own))
    }

    func testRepeatingSomeoneIsNotEcho() {
        let system = words(said, at: 5) + words("Fifteen thousand until April.", at: 20)
        let echo = words(said, at: 5.1) + words("Fifteen thousand until April.", at: 20.1)
        let own = words("Fifteen thousand until April.", at: 22)
        let result = EchoRemover.remove(
            from: echo + own, system: system,
            micLevel: loudness([(echo, 0.02), (own, 0.05)]), systemLevel: loudness([(system, 0.1)]))
        XCTAssertEqual(text(result), text(own))
    }

    func testNothingIsRemovedWithHeadphones() {
        let system = words(said, at: 5)
        let own = words("Yeah right the budget okay", at: 6)
        let result = EchoRemover.remove(
            from: own, system: system, micLevel: loudness([(own, 0.1)]), systemLevel: loudness([(system, 0.1)]))
        XCTAssertEqual(result, own)
    }

    func testLiveTranscriptDropsEchoThatArrivedFirst() {
        let system = words(said, at: 5), echo = words(said, at: 5.1)
        let mic = loudness([(echo, 0.02)]), call = loudness([(system, 0.1)])
        var live = LiveTranscript()
        live.add(echo, track: .mic, start: 5, end: 10, micLevel: mic, systemLevel: call, clean: { $0 })
        XCTAssertEqual(live.segments.map(\.speaker), ["me"])
        live.add(system, track: .system, start: 5, end: 10, micLevel: mic, systemLevel: call, clean: { $0 })
        XCTAssertEqual(live.segments.map(\.speaker), ["them"])
        live.add(words("Earlier.", at: 1), track: .mic, start: 1, end: 2, micLevel: mic, systemLevel: call, clean: { $0 })
        XCTAssertEqual(live.segments.map(\.text), ["Earlier.", said])
    }

    /// The cost of one more piece must not grow until a long meeting slows the Mac down.
    func testLiveTranscriptStaysQuickInAnEightHourMeeting() {
        var live = LiveTranscript()
        var mic = Loudness(), call = Loudness()
        let second = [Float](repeating: 0.1, count: 16_000)
        var slowest = 0.0
        for i in 0..<4_800 {
            let start = Double(i) * 6
            // Earlier audio only has to exist; measuring all of it would take a minute.
            for s in 0..<6 where i > 4_600 {
                mic.append(second, at: start + Double(s))
                call.append(second, at: start + Double(s))
            }
            let began = Date()
            live.add(
                words("Piece number \(i) of a very long meeting about many things.", at: start),
                track: i % 2 == 0 ? .mic : .system, start: start, end: start + 5,
                micLevel: mic, systemLevel: call, clean: { $0 })
            if i > 4_700 { slowest = max(slowest, Date().timeIntervalSince(began)) }
        }
        XCTAssertGreaterThan(live.segments.count, 4_000)
        print("slowest late piece: \(slowest * 1000) ms")
        XCTAssertLessThan(slowest, 0.25)
    }

    // MARK: Speakers

    func testSpeakersAreNumberedInOrderAndEdgesSnapToSentences() {
        let first = words("Can you send it today?", at: 0), second = words("Yes, right after this call.", at: 1.6)
        // The diarizer switches one word late.
        let spans = [SpeakerSpan(speaker: "S7", start: 0, end: 1.9), SpeakerSpan(speaker: "S2", start: 1.9, end: 4)]
        let result = TranscriptAssembler.assignSpeakers(to: first + second, from: spans)
        XCTAssertEqual(result.map(\.speaker), Array(repeating: "S1", count: 5) + Array(repeating: "S2", count: 5))
    }

    func testCoughDoesNotBecomeASpeaker() {
        let all = words("We should ship on Friday if the tests are green.", at: 0)
        let spans = [SpeakerSpan(speaker: "A", start: 0, end: 1.2), SpeakerSpan(speaker: "B", start: 1.2, end: 1.5),
                     SpeakerSpan(speaker: "A", start: 1.5, end: 5)]
        XCTAssertEqual(Set(TranscriptAssembler.assignSpeakers(to: all, from: spans).map(\.speaker)), ["S1"])
    }

    func testWithoutSpeakerDataEveryoneIsThem() {
        XCTAssertEqual(TranscriptAssembler.assignSpeakers(to: words("Hello there.", at: 0), from: []).map(\.speaker),
                       ["them", "them"])
    }

    // MARK: Turns

    func testTurnsInterleaveAndMerge() {
        let pieces = words("We could do March. Or maybe April.", at: 0).map { SpokenPiece(speaker: "S1", word: $0) }
            + words("Yeah.", at: 0.7).map { SpokenPiece(speaker: "me", word: $0) }
            + words("April works.", at: 5).map { SpokenPiece(speaker: "me", word: $0) }
        let turns = TranscriptAssembler.turns(from: pieces)
        XCTAssertEqual(turns.map(\.text), ["We could do March.", "Yeah.", "Or maybe April.", "April works."])
        XCTAssertEqual(turns.map(\.speaker), ["S1", "me", "S1", "me"])
        XCTAssertEqual(TranscriptAssembler.turns(from: Array(pieces.prefix(7))).count, 1)
    }

    func testLongMonologueIsSplitAtSentences() {
        let all = words(Array(repeating: "This is one sentence of seven words.", count: 60).joined(separator: " "), at: 0)
        let turns = TranscriptAssembler.turns(from: all.map { SpokenPiece(speaker: "S1", word: $0) })
        XCTAssertGreaterThan(turns.count, 2)
        XCTAssertTrue(turns.allSatisfy { $0.text.hasSuffix(".") })
        XCTAssertEqual(turns.reduce(0) { $0 + $1.text.split(separator: " ").count }, 420)
    }

    func testEmptyTurnsDisappear() {
        let pieces = words("Um.", at: 0).map { SpokenPiece(speaker: "me", word: $0) }
        XCTAssertTrue(TranscriptAssembler.turns(from: pieces, clean: { _ in "" }).isEmpty)
    }
}
