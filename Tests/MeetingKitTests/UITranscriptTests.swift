import XCTest
@testable import MeetingKit

final class UITranscriptTests: XCTestCase {
    private let segments = [
        TranscriptSegment(start: 1, end: 2, speaker: "me", text: " Hi "),
        TranscriptSegment(start: 3, end: 4, speaker: "me", text: "  "),
        TranscriptSegment(start: 5, end: 6, speaker: "me", text: "Still me"),
        TranscriptSegment(start: 65, end: 66, speaker: "S1", text: "Hello"),
    ]

    func testRowsMarkTurnsAndSkipEmptyLines() {
        let rows = UITranscript.rows(segments)
        XCTAssertEqual(rows.map(\.text), ["Hi", "Still me", "Hello"])
        XCTAssertEqual(rows.map(\.startsTurn), [true, false, true])
    }

    func testRowAtTime() {
        let rows = UITranscript.rows(segments)
        XCTAssertNil(UITranscript.rowID(at: 0.5, in: rows))
        XCTAssertEqual(UITranscript.rowID(at: 1, in: rows), rows[0].id)
        XCTAssertEqual(UITranscript.rowID(at: 60, in: rows), rows[1].id)
        XCTAssertEqual(UITranscript.rowID(at: 999, in: rows), rows[2].id)
        XCTAssertNil(UITranscript.rowID(at: 1, in: []))
    }

    func testPlainText() {
        let text = UITranscript.plainText(UITranscript.rows(segments)) { $0 == "me" ? "Me" : "Dana" }
        XCTAssertEqual(text, "[0:01] Me: Hi\n[0:05] Me: Still me\n[1:05] Dana: Hello")
    }
}
