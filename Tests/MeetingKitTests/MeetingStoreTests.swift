import XCTest
@testable import MeetingKit

final class MeetingStoreTests: XCTestCase {
    private var base: URL!

    override func setUp() { base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: base) }

    func testSavesAndLoadsNewestFirst() throws {
        let store = MeetingStore(baseDirectory: base)
        let old = Meeting(title: "Old", createdAt: Date(timeIntervalSince1970: 1000))
        var new = Meeting(title: "New", createdAt: Date(timeIntervalSince1970: 2000))
        _ = try store.create(old)
        _ = try store.create(new)
        new.userNotes = "typed"
        store.save(new, after: 60)
        XCTAssertTrue(store.flush())
        XCTAssertEqual(MeetingStore(baseDirectory: base).loadAll(), [new, old])
    }

    func testOnlyTheLastOfManyEditsIsWritten() throws {
        let store = MeetingStore(baseDirectory: base)
        var meeting = Meeting(title: "m")
        _ = try store.create(meeting)
        for index in 0..<50 {
            meeting.userNotes = "\(index)"
            store.save(meeting, after: 0.05)
        }
        XCTAssertEqual(MeetingStore(baseDirectory: base).loadAll().first?.userNotes, "")
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(MeetingStore(baseDirectory: base).loadAll().first?.userNotes, "49")
    }

    func testDamagedMeetingIsKeptAndDoesNotHideOthers() throws {
        let store = MeetingStore(baseDirectory: base)
        let good = Meeting(title: "Good"), bad = Meeting(title: "Bad")
        _ = try store.create(good)
        let folder = try store.create(bad)
        let file = folder.appendingPathComponent("meeting.json")
        try Data("{\"title\":".utf8).write(to: file)
        try Data([1, 2, 3]).write(to: folder.appendingPathComponent("mic.caf"))

        let reopened = MeetingStore(baseDirectory: base)
        let loaded = reopened.loadAll()
        XCTAssertEqual(Set(loaded.map(\.id)), [good.id, bad.id])
        var recovered = try XCTUnwrap(loaded.first { $0.id == bad.id })
        guard case .failed = recovered.status else { return XCTFail("\(recovered.status)") }
        XCTAssertEqual(recovered.micAudioFile, "mic.caf")
        // Looking changes nothing; saving sets the damaged file aside first.
        XCTAssertEqual(try Data(contentsOf: file), Data("{\"title\":".utf8))
        recovered.title = "Rebuilt"
        reopened.save(recovered)
        XCTAssertTrue(reopened.flush())
        let kept = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("unreadable") }
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(kept[0])), Data("{\"title\":".utf8))
        XCTAssertEqual(MeetingStore(baseDirectory: base).loadAll().count, 2)
    }

    func testAnotherVersionsFileKeepsWhatTheUserWrote() throws {
        let id = UUID()
        let folder = base.appendingPathComponent("Meetings/\(id.uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"title":"Plan","userNotes":"mine","version":9}"#.utf8)
            .write(to: folder.appendingPathComponent("meeting.json"))
        let loaded = try XCTUnwrap(MeetingStore(baseDirectory: base).loadAll().first)
        XCTAssertEqual([loaded.title, loaded.userNotes], ["Plan", "mine"])
    }

    func testAudioWithoutDetailsIsFoundAndStrayFoldersIgnored() throws {
        for (name, file) in [(UUID().uuidString, "system.caf"), (UUID().uuidString, "note.txt"), ("junk", "mic.caf")] {
            let folder = base.appendingPathComponent("Meetings/\(name)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([1]).write(to: folder.appendingPathComponent(file))
        }
        XCTAssertEqual(MeetingStore(baseDirectory: base).loadAll().map(\.systemAudioFile), ["system.caf"])
    }

    func testAttemptsSurviveARestart() throws {
        let meeting = Meeting(title: "m")
        _ = try MeetingStore(baseDirectory: base).create(meeting)
        XCTAssertEqual(MeetingStore(baseDirectory: base).beginAttempt(meeting.id), 1)
        XCTAssertEqual(MeetingStore(baseDirectory: base).beginAttempt(meeting.id), 2)
        MeetingStore(baseDirectory: base).endAttempt(meeting.id)
        XCTAssertEqual(MeetingStore(baseDirectory: base).unfinishedAttempts(meeting.id), 0)
    }

    func testRecordingMarkerOutlivesTheApp() throws {
        let meeting = Meeting(title: "Call")
        let store = MeetingStore(baseDirectory: base)
        let folder = try store.create(meeting)
        XCTAssertNil(store.recordingMarker())
        XCTAssertNil(store.lastAudio(of: meeting.id))
        store.markRecording(.init(id: meeting.id, resumes: 2, endsWithCall: true))
        try Data([1]).write(to: folder.appendingPathComponent("mic.caf"))

        let next = MeetingStore(baseDirectory: base)
        XCTAssertEqual(next.recordingMarker(), .init(id: meeting.id, resumes: 2, endsWithCall: true))
        XCTAssertEqual(next.loadAll().map(\.id), [meeting.id])
        XCTAssertLessThan(abs(next.lastAudio(of: meeting.id)!.timeIntervalSinceNow), 5)
        next.clearRecordingMarker()
        XCTAssertNil(store.recordingMarker())
    }

    func testSearchAndExport() {
        var meeting = Meeting(title: "Café plan", userNotes: "ask José")
        meeting.segments = [TranscriptSegment(start: 3700, end: 3705, speaker: "S1", text: "Budget is fixed.")]
        meeting.speakerNames = ["S1": "Dana"]
        let text = MeetingText.searchable(meeting)
        XCTAssertTrue(MeetingText.matches(text, query: "BUDGET cafe jose"))
        XCTAssertTrue(MeetingText.matches(text, query: "dana"))
        XCTAssertFalse(MeetingText.matches(text, query: "cafe tea"))
        let export = MeetingText.markdown(meeting)
        XCTAssertTrue(export.contains("**Dana** (1:01:40): Budget is fixed."))
        XCTAssertFalse(export.contains("## Notes"))
    }
}
