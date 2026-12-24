import XCTest
@testable import MeetingKit

final class SpeechChunkerTests: XCTestCase {
    private func tone(_ seconds: Double, level: Float = 0.1) -> [Float] {
        (0..<Int(seconds * 16_000)).map { level * Float(sin(Double($0) * 0.2)) }
    }

    private func run(_ limits: SpeechChunker.Limits, _ audio: [Float], block: Int = 1000) -> [SpeechChunk] {
        var chunker = SpeechChunker(limits: limits)
        var chunks: [SpeechChunk] = []
        for start in stride(from: 0, to: audio.count, by: block) {
            chunks += chunker.append(Array(audio[start..<min(start + block, audio.count)]), at: Double(start) / 16_000)
        }
        if let last = chunker.finish() { chunks.append(last) }
        return chunks
    }

    func testSilenceIsSkippedAndTimesAreKept() {
        let chunks = run(.live, [Float](repeating: 0, count: 160_000) + tone(3) + [Float](repeating: 0, count: 160_000))
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks[0].start, 9.7, accuracy: 0.1)
    }

    func testLiveCutsAtAPauseAfterFiveSeconds() {
        let chunks = run(.live, tone(6) + [Float](repeating: 0, count: 9600) + tone(4))
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks[0].end, 6.45, accuracy: 0.1)
    }

    func testNoSampleOfSpeechIsLostOrRepeated() {
        var audio: [Float] = []
        for index in 0..<40 {
            audio += tone(Double(index % 7) + 0.7, level: index % 3 == 0 ? 0.02 : 0.2)
            audio += [Float](repeating: 0.0005, count: 3000 + index * 200)
        }
        for limits in [SpeechChunker.Limits.live, .final] {
            let chunks = run(limits, audio)
            let loud = { (samples: [Float]) in samples.filter { abs($0) > 0.001 }.count }
            XCTAssertEqual(chunks.reduce(0) { $0 + loud($1.samples) }, loud(audio))
            for (a, b) in zip(chunks, chunks.dropFirst()) { XCTAssertLessThanOrEqual(a.end, b.start + 0.001) }
        }
    }

    func testFinalPiecesFitOneWindowWhenPeoplePause() {
        var audio: [Float] = []
        for _ in 0..<20 { audio += tone(3) + [Float](repeating: 0, count: 6400) }
        let chunks = run(.final, audio)
        XCTAssertTrue(chunks.allSatisfy { $0.samples.count <= 240_000 })
        XCTAssertLessThan(chunks.count, 8)
    }

    func testSpeechWithoutAPauseIsCutEventually() {
        XCTAssertTrue(run(.live, tone(60)).allSatisfy { $0.samples.count <= 15 * 16_000 })
        XCTAssertTrue(run(.final, tone(100)).allSatisfy { $0.samples.count <= 41 * 16_000 })
    }

    func testMissingSilenceDoesNotShiftLaterAudio() {
        var chunker = SpeechChunker(limits: .live)
        _ = chunker.append(tone(1), at: 0)
        // Ten small gaps nobody sent audio for.
        var time = 1.0
        for _ in 0..<10 {
            time += 0.1
            _ = chunker.append(tone(0.2), at: time)
            time += 0.2
        }
        XCTAssertEqual(chunker.finish()!.end, time, accuracy: 0.05)

        _ = chunker.append(tone(1), at: 20)
        let ended = chunker.append(tone(1), at: 30)
        XCTAssertEqual(ended.first!.start, 20, accuracy: 0.01)
        XCTAssertEqual(chunker.finish()!.start, 30, accuracy: 0.01)
    }

    func testLoudnessFillsGaps() {
        var loudness = Loudness()
        loudness.append(tone(1), at: 0)
        loudness.append(tone(1), at: 5)
        XCTAssertEqual(loudness.level(from: 2, to: 4), 0)
        XCTAssertGreaterThan(loudness.level(from: 5.1, to: 5.9), 0.05)
    }

    func testSilenceWatch() {
        var watch = SilenceWatch(startingAt: 0)
        watch.heard(level: 0.00005, at: 30)
        XCTAssertFalse(watch.hasHeardAnything)
        XCTAssertTrue(watch.isSilent(at: 60))
        watch.heard(level: 0.01, at: 61)
        XCTAssertFalse(watch.isSilent(at: 100))
        XCTAssertTrue(watch.isSilent(at: 121))
        watch.excuse(at: 121)
        XCTAssertFalse(watch.isSilent(at: 122))
    }
}
