import XCTest
@testable import Transcription

final class TranscriptionRaceTests: XCTestCase {
    private struct Down: Error {}

    private func after(_ seconds: Double, _ text: String) -> @Sendable () async throws -> String {
        { try await Task.sleep(nanoseconds: UInt64(seconds * 1e9)); return text }
    }

    func testPromptCloudWinsOverFasterLocal() async throws {
        let r = try await TranscriptionRace.run(cloudGrace: 1, localDelay: 0, cloud: after(0.2, "cloud"), local: after(0.01, "local"))
        XCTAssertEqual(r, .init(text: "cloud", source: .cloud, cloudFailed: false))
    }

    func testSlowCloudLosesOnceGraceEnds() async throws {
        let start = Date()
        let r = try await TranscriptionRace.run(cloudGrace: 0.2, localDelay: 0, cloud: after(5, "cloud"), local: after(0.01, "local"))
        XCTAssertEqual(r, .init(text: "local", source: .local, cloudFailed: false))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
    }

    func testCloudFailureUsesLocalWithoutWaitingOutDelayOrGrace() async throws {
        let start = Date()
        let r = try await TranscriptionRace.run(cloudGrace: 5, localDelay: 5, cloud: { throw Down() }, local: after(0.05, "local"))
        XCTAssertEqual(r, .init(text: "local", source: .local, cloudFailed: true))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
    }

    func testLocalFailureStillWaitsForCloud() async throws {
        let r = try await TranscriptionRace.run(cloudGrace: 0.05, localDelay: 0, cloud: after(0.3, "cloud"), local: { throw Down() })
        XCTAssertEqual(r.source, .cloud)
    }

    func testEmptyLocalResultDoesNotBeatPendingCloud() async throws {
        let r = try await TranscriptionRace.run(cloudGrace: 0.05, localDelay: 0, cloud: after(0.3, "cloud"), local: { "" })
        XCTAssertEqual(r.text, "cloud")
    }

    func testBothFailingThrowsTheCloudError() async {
        do {
            _ = try await TranscriptionRace.run(cloudGrace: 1, localDelay: 0, cloud: { throw Down() }, local: { throw CocoaError(.fileNoSuchFile) })
            XCTFail("expected an error")
        } catch { XCTAssertTrue(error is Down) }
    }

    func testUninterruptibleLocalDoesNotDelayCloudResult() async throws {
        let start = Date()
        let r = try await TranscriptionRace.run(cloudGrace: 5, localDelay: 0, cloud: after(0.1, "cloud"), local: {
            await withCheckedContinuation { c in DispatchQueue.global().asyncAfter(deadline: .now() + 3) { c.resume() } }
            return "local"
        })
        XCTAssertEqual(r.source, .cloud)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
    }

    func testCancellingTheDictationStopsTheRace() async {
        let start = Date()
        let task = Task { try await TranscriptionRace.run(cloudGrace: 5, localDelay: 5, cloud: self.after(5, "cloud"), local: self.after(5, "local")) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
    }

    func testGraceGrowsWithClipLengthButIsCapped() {
        XCTAssertEqual(TranscriptionRace.cloudGrace(audioSeconds: 0), 1.2, accuracy: 0.001)
        XCTAssertEqual(TranscriptionRace.cloudGrace(audioSeconds: 10), 1.5, accuracy: 0.001)
        XCTAssertEqual(TranscriptionRace.cloudGrace(audioSeconds: 600), 3, accuracy: 0.001)
    }

    func testBoundedWaitReturnsPromptValue() async {
        let task = Task<Int?, Never> { 7 }
        let value = await BoundedWait.value(of: task, within: 1)
        XCTAssertEqual(value, 7)
    }

    func testBoundedWaitGivesUpAndCancels() async {
        let task = Task<Int?, Never> { try? await Task.sleep(nanoseconds: 5_000_000_000); return Task.isCancelled ? nil : 7 }
        let start = Date()
        let value = await BoundedWait.value(of: task, within: 0.1)
        XCTAssertNil(value)
        XCTAssertTrue(task.isCancelled)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
    }
}
