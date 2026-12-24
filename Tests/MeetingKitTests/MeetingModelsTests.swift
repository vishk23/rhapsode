import XCTest
@testable import MeetingKit

final class MeetingModelsTests: XCTestCase {
    func testSpeakerNames() {
        let meeting = Meeting(title: "Sync", speakerNames: ["S2": "Dana"])
        XCTAssertEqual(meeting.displayName(forSpeaker: "me"), "Me")
        XCTAssertEqual(meeting.displayName(forSpeaker: "S1"), "Speaker 1")
        XCTAssertEqual(meeting.displayName(forSpeaker: "S2"), "Dana")
        XCTAssertEqual(meeting.displayName(forSpeaker: "them"), "Them")
    }

    func testMeetingRoundTripsThroughJSON() throws {
        let meeting = Meeting(title: "Sync", createdAt: Date(timeIntervalSince1970: 1), status: .failed("offline"),
                              segments: [TranscriptSegment(start: 0, end: 2, speaker: "me", text: "Hi")])
        XCTAssertEqual(try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(meeting)), meeting)
    }
}
