import AVFoundation
import CoreAudio
import XCTest
@testable import MeetingKit

private func sine(_ frequency: Double, rate: Double, from start: Int = 0, count: Int, amplitude: Float = 0.5) -> [Float] {
    (start..<start + count).map { amplitude * Float(sin(2 * .pi * frequency * Double($0) / rate)) }
}

private func readFloats(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
    XCTAssertEqual(file.fileFormat.channelCount, 1)
    guard file.length > 0 else { return [] }
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: buffer)
    return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
}

final class CaptureFileTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    /// The writer is still open here, so this is the file a killed process leaves behind.
    func testFileIsReadableWhileStillBeingWritten() throws {
        let url = directory.appendingPathComponent("a.caf")
        let writer = try CaptureCAFWriter(url: url)
        XCTAssertEqual(try readFloats(url), [])
        try writer.write([0.5, -0.5, 1, -2], atFrame: 0)
        let samples = try readFloats(url)
        XCTAssertEqual(samples.count, 4)
        for (a, b) in zip(samples, [0.5, -0.5, 1, -1] as [Float]) { XCTAssertEqual(a, b, accuracy: 0.001) }

        try writer.write([0.25], atFrame: 1000)
        try writer.extend(toFrame: 2000)
        let extended = try readFloats(url)
        XCTAssertEqual(extended.count, 2000)
        XCTAssertEqual(extended[1000], 0.25, accuracy: 0.001)
        XCTAssertTrue(extended[4..<1000].allSatisfy { $0 == 0 })
    }

    func testContinuesARecordingThatWasCutShort() throws {
        let url = directory.appendingPathComponent("a.caf")
        var file: CaptureTrackFile? = try CaptureTrackFile(url: url, continuing: true)
        _ = file?.append([Float](repeating: 0.5, count: 16_000), sampleRate: 16_000, at: 0)
        file = nil

        file = try CaptureTrackFile(url: url, continuing: true)
        XCTAssertEqual(file!.duration, 1)
        let placed = file!.append([Float](repeating: 0.25, count: 16_000), sampleRate: 16_000, at: 4)
        file!.sync()
        XCTAssertEqual(placed!.time, 4)
        let samples = try readFloats(url)
        XCTAssertEqual(samples.count, 80_000)
        XCTAssertEqual(samples[15_999], 0.5, accuracy: 0.001)
        XCTAssertTrue(samples[16_000..<64_000].allSatisfy { $0 == 0 })
        XCTAssertEqual(samples[64_000], 0.25, accuracy: 0.001)
    }

    /// Half a sample can be left at the end by a process killed while writing.
    func testContinuesAfterAnOddByteAndRefusesOtherFiles() throws {
        let url = directory.appendingPathComponent("a.caf")
        try CaptureCAFWriter(url: url).write([0.5, 0.5], atFrame: 0)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([7]))
        try handle.close()
        XCTAssertEqual(try CaptureCAFWriter(continuing: url).frames, 2)

        let other = directory.appendingPathComponent("b.caf")
        try Data(repeating: 1, count: 200).write(to: other)
        XCTAssertThrowsError(try CaptureTrackFile(url: other, continuing: true))
        XCTAssertEqual(try Data(contentsOf: other), Data(repeating: 1, count: 200))
    }

    func testNeverReplacesARecording() throws {
        let url = directory.appendingPathComponent("a.caf")
        try Data("keep".utf8).write(to: url)
        XCTAssertThrowsError(try CaptureCAFWriter(url: url))
        XCTAssertEqual(try Data(contentsOf: url), Data("keep".utf8))
    }

    /// A click must land where it happened, whatever the device's rate.
    func testResamplingKeepsTime() throws {
        for rate in [16_000.0, 24_000, 44_100, 48_000, 96_000] {
            let url = directory.appendingPathComponent("\(Int(rate)).caf")
            let file = try CaptureTrackFile(url: url)
            var input = [Float](repeating: 0, count: Int(rate * 3))
            for i in 0..<Int(rate / 1000) { input[Int(rate * 1.5) + i] = 0.9 }
            var index = 0
            while index < input.count {
                let end = min(index + 4410, input.count)
                _ = file.append(Array(input[index..<end]), sampleRate: rate, at: Double(index) / rate)
                index = end
            }
            file.padSilence(to: 3)
            let samples = try readFloats(url)
            XCTAssertEqual(samples.count, 48_000, accuracy: 40)
            let peak = samples.indices.max { abs(samples[$0]) < abs(samples[$1]) }!
            XCTAssertEqual(Double(peak) / 16_000, 1.5005, accuracy: 0.003, "\(rate) Hz")
        }
    }

    /// An hour on a device whose clock is 0.01% fast, and one 0.01% slow.
    func testNoDriftOverAnHour() {
        for skew in [1.0001, 0.9999] {
            var timeline = CaptureTimeline()
            var captured = 0
            var worst = 0.0
            while Double(captured) / (16_000 * skew) < 3600 {
                let time = Double(captured) / (16_000 * skew)
                let placed = timeline.place([Float](repeating: 0.1, count: 1600), at: time)!
                worst = max(worst, abs(Double(placed.frame) / 16_000 - time))
                captured += 1600
            }
            XCTAssertLessThan(worst, 0.003)
        }
    }

    func testDriftCorrectionDoesNotDistort() {
        var timeline = CaptureTimeline()
        var output: [Float] = []
        for i in 0..<600 {
            let samples = sine(400, rate: 16_000, from: i * 1600, count: 1600)
            output += timeline.place(samples, at: Double(i) * 0.1 * 1.0005)!.samples
        }
        let steepest = zip(output, output.dropFirst()).map { abs($1 - $0) }.max()!
        XCTAssertLessThan(steepest, 0.5 * 2 * .pi * 400 / 16_000 * 1.05)
    }

    func testGapBecomesSilenceAndOverlapIsDropped() {
        var timeline = CaptureTimeline()
        let tenth = [Float](repeating: 0.5, count: 1600)
        XCTAssertEqual(timeline.place(tenth, at: 0)?.frame, 0)
        XCTAssertEqual(timeline.place(tenth, at: 5)?.frame, 80_000)
        XCTAssertEqual(timeline.place(tenth, at: 5.02)?.frame, 81_600) // eased in, not cut
        timeline.advance(to: 7)
        XCTAssertNil(timeline.place(tenth, at: 6))
        let partial = timeline.place(tenth, at: 6.94)
        XCTAssertEqual(partial?.frame, 112_000)
        XCTAssertEqual(partial?.samples.count, 640)
        timeline.advance(to: 1)
        XCTAssertEqual(timeline.position, 112_640)
    }

    /// Mic swaps from a 48 kHz device to a 24 kHz headset with 1.5 s in between, then a pause.
    func testTracksStayAlignedAcrossDeviceChangeAndPause() throws {
        let url = directory.appendingPathComponent("mic.caf")
        let file = try CaptureTrackFile(url: url)
        func feed(rate: Double, from start: Double, to end: Double) {
            var time = start
            while time < end - 0.001 {
                let count = Int(rate / 10)
                _ = file.append(sine(300, rate: rate, count: count), sampleRate: rate, at: time)
                time += 0.1
            }
            file.endStream()
        }
        feed(rate: 48_000, from: 0.3, to: 2)
        feed(rate: 24_000, from: 3.5, to: 5)
        file.padSilence(to: 9)
        feed(rate: 24_000, from: 9.2, to: 10)
        file.padSilence(to: 10)
        let samples = try readFloats(url)
        XCTAssertEqual(samples.count, 160_000, accuracy: 40)
        func loudness(_ from: Double, _ to: Double) -> Float {
            samples[Int(from * 16_000)..<Int(to * 16_000)].map(abs).max()!
        }
        XCTAssertEqual(loudness(0, 0.28), 0)
        XCTAssertGreaterThan(loudness(0.4, 1.9), 0.4)
        XCTAssertEqual(loudness(2.05, 3.45), 0)
        XCTAssertGreaterThan(loudness(3.6, 4.9), 0.4)
        XCTAssertEqual(loudness(5.05, 9.15), 0)
        XCTAssertGreaterThan(loudness(9.3, 9.9), 0.4)
    }
}

final class CaptureRingBufferTests: XCTestCase {
    @discardableResult
    private func write(_ ring: CaptureRingBuffer, _ samples: [Float], channels: Int, at time: TimeInterval) -> Bool {
        var data = samples
        return data.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: UInt32(channels), mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            return ring.write(&list, hostTime: CaptureClock.hostTime(time))
        }
    }

    func testMixesToMonoAndWrapsAround() {
        let ring = CaptureRingBuffer(frameCapacity: 1000, blockCapacity: 8)
        for round in 0..<20 {
            let value = Float(round)
            write(ring, (0..<300).flatMap { _ in [value, value + 1] }, channels: 2, at: 100 + Double(round))
            let chunks = ring.read(sampleRate: 48_000)
            XCTAssertEqual(chunks.count, 1)
            XCTAssertEqual(chunks[0].samples, [Float](repeating: value + 0.5, count: 300))
        }
    }

    func testJoinsContinuousBlocksAndSplitsAtGaps() {
        let ring = CaptureRingBuffer(frameCapacity: 10_000, blockCapacity: 32)
        for i in 0..<5 { write(ring, [Float](repeating: 1, count: 480), channels: 1, at: 10 + Double(i) * 0.01) }
        write(ring, [Float](repeating: 1, count: 480), channels: 1, at: 11)
        XCTAssertEqual(ring.read(sampleRate: 48_000).map(\.samples.count), [2400, 480])
        XCTAssertTrue(ring.read(sampleRate: 48_000).isEmpty)
    }

    func testFullBufferDropsNewAudioThenRecovers() {
        let ring = CaptureRingBuffer(frameCapacity: 1000, blockCapacity: 8)
        let kept = (0..<4).map { write(ring, [Float](repeating: Float($0), count: 400), channels: 1, at: 10 + Double($0)) }
        XCTAssertEqual(kept, [true, true, false, false])
        XCTAssertEqual(ring.read(sampleRate: 48_000).map { $0.samples[0] }, [0, 1])
        write(ring, [9], channels: 1, at: 20)
        XCTAssertEqual(ring.read(sampleRate: 48_000).map(\.samples), [[9]])
    }

    func testProducerAndConsumerOnDifferentThreads() {
        let ring = CaptureRingBuffer(frameCapacity: 1000, blockCapacity: 12)
        let blocks = 20_000
        let done = expectation(description: "written")
        Thread.detachNewThread {
            var next = 0
            for _ in 0..<blocks {
                let samples = (next..<next + 64).map { Float($0 % 65_536) }
                next += 64
                while !self.write(ring, samples, channels: 1, at: 50) { usleep(50) }
            }
            done.fulfill()
        }
        // The very last hand-over may lose the race for the lock, with no later block to retry it.
        var expected = 0
        let deadline = Date().addingTimeInterval(20)
        while expected < (blocks - 1) * 64, Date() < deadline {
            for chunk in ring.read(sampleRate: 48_000) {
                for sample in chunk.samples {
                    if sample != Float(expected % 65_536) { return XCTFail("out of order at \(expected)") }
                    expected += 1
                }
            }
        }
        wait(for: [done], timeout: 5)
        XCTAssertGreaterThanOrEqual(expected, (blocks - 1) * 64)
    }
}

final class CaptureSignalTests: XCTestCase {
    func testChecksPermissionOnlyWhileNothingWasEverHeard() {
        var judge = CaptureSilenceJudge()
        judge.heard([0, 0])
        XCTAssertEqual((0..<40).filter { _ in judge.shouldCheck(afterSilence: 1) }, [14, 29])
        judge.heard([0, 0.0001])
        XCTAssertEqual((0..<40).filter { _ in judge.shouldCheck(afterSilence: 1) }, [])
    }

    func testMeter() {
        XCTAssertEqual(CaptureLevel.meter([]), 0)
        XCTAssertEqual(CaptureLevel.meter([Float](repeating: 0, count: 10)), 0)
        XCTAssertEqual(CaptureLevel.meter([Float](repeating: 1, count: 10)), 1)
        XCTAssertEqual(CaptureLevel.meter([Float](repeating: 0.03, count: 10)), 0.6, accuracy: 0.05)
    }

    func testBriefUseIsNotACall() {
        var calls = CaptureCallDebouncer()
        XCTAssertFalse(calls.update(activeApps: ["Slack"], now: 0))
        XCTAssertEqual(calls.nextDeadline, 5)
        XCTAssertFalse(calls.update(activeApps: [], now: 3))
        XCTAssertNil(calls.nextDeadline)
        XCTAssertFalse(calls.update(activeApps: ["Slack"], now: 4))
        XCTAssertFalse(calls.update(activeApps: ["Slack"], now: 6))
        XCTAssertTrue(calls.update(activeApps: ["Slack"], now: 9))
        XCTAssertEqual(calls.current, "Slack")
    }

    func testMutingDoesNotEndACall() {
        var calls = CaptureCallDebouncer()
        _ = calls.update(activeApps: ["Zoom"], now: 0)
        XCTAssertTrue(calls.update(activeApps: ["Zoom"], now: 5))
        XCTAssertNil(calls.nextDeadline)
        XCTAssertFalse(calls.update(activeApps: [], now: 60))
        XCTAssertEqual(calls.nextDeadline, 70)
        XCTAssertFalse(calls.update(activeApps: ["Zoom"], now: 68))
        XCTAssertFalse(calls.update(activeApps: [], now: 100))
        XCTAssertTrue(calls.update(activeApps: [], now: 110))
        XCTAssertNil(calls.current)
    }

    func testNextCallFollowsWhenOneEnds() {
        var calls = CaptureCallDebouncer()
        _ = calls.update(activeApps: ["Zoom"], now: 0)
        _ = calls.update(activeApps: ["Zoom"], now: 5)
        XCTAssertFalse(calls.update(activeApps: ["Zoom", "Slack"], now: 6))
        XCTAssertFalse(calls.update(activeApps: ["Slack"], now: 20))
        XCTAssertTrue(calls.update(activeApps: ["Slack"], now: 30))
        XCTAssertEqual(calls.current, "Slack")
    }

    func testHelpersBelongToTheirApp() {
        XCTAssertEqual(CaptureCallApps.appPath(executable: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/1/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"),
                       "/Applications/Google Chrome.app")
        XCTAssertNil(CaptureCallApps.appPath(executable: "/opt/homebrew/bin/sox"))
        XCTAssertEqual(CaptureCallApps.systemServiceApp(executable: "/usr/libexec/avconferenced"), "FaceTime")
        XCTAssertTrue(CaptureCallApps.isSystemService(executable: "/System/Library/PrivateFrameworks/CoreSpeech.framework/corespeechd"))
        XCTAssertFalse(CaptureCallApps.isSystemService(executable: "/System/Applications/FaceTime.app/Contents/MacOS/FaceTime"))
        XCTAssertTrue(CaptureCallApps.isIgnored(bundleID: "com.vishk23.rhapsode.dev"))
        XCTAssertTrue(CaptureCallApps.isIgnored(bundleID: "com.granola.app"))
        XCTAssertFalse(CaptureCallApps.isIgnored(bundleID: "us.zoom.xos"))
    }
}


final class CaptureRateMeterTests: XCTestCase {
    private func rate(actual: Double, claimed: Double, frames: Int = 512, jitter: Double = 0, gapEvery: Int = 0) -> Double {
        var meter = CaptureRateMeter()
        var time = 10.0
        for i in 0..<200 {
            meter.add(frames: frames, at: time + (i % 2 == 0 ? jitter : -jitter))
            time += Double(frames) / actual
            if gapEvery > 0, i % gapEvery == 0 { time += 0.7 }
        }
        return meter.rate(claimed: claimed)
    }

    func testCorrectsAWrongLabel() {
        XCTAssertEqual(rate(actual: 24_000, claimed: 48_000), 24_000)
        XCTAssertEqual(rate(actual: 44_100, claimed: 48_000), 44_100)
        XCTAssertEqual(rate(actual: 48_000, claimed: 44_100, frames: 480, gapEvery: 20), 48_000)
    }

    func testLeavesACorrectLabelAlone() {
        XCTAssertEqual(rate(actual: 48_000, claimed: 48_000), 48_000)
        XCTAssertEqual(rate(actual: 47_980, claimed: 48_000, gapEvery: 5), 48_000)
        // Too unsteady to say anything.
        XCTAssertEqual(rate(actual: 44_100, claimed: 48_000, jitter: 0.004), 48_000)
        XCTAssertEqual(CaptureRateMeter().rate(claimed: 48_000), 48_000)
    }
}
