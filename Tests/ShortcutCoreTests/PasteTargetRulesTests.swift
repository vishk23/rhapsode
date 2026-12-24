import XCTest
@testable import ShortcutCore

final class PasteTargetRulesTests: XCTestCase {
    private func decide(
        start: FieldKind? = .text,
        current: FieldKind = .text,
        sameApp: Bool = true,
        sameWindow: Bool? = true,
        sameElement: Bool? = false,
        alive: Bool = true
    ) -> PasteDecision {
        PasteFocusFacts(
            start: start, current: current, sameApp: sameApp, sameWindow: sameWindow,
            sameElement: sameElement, startElementAlive: alive
        ).decision
    }

    func testSameFieldPastes() {
        XCTAssertEqual(decide(sameElement: true), .pasteHere)
    }

    func testOtherAppReturnsOrKeeps() {
        XCTAssertEqual(decide(sameApp: false), .returnToStart)
        XCTAssertEqual(decide(start: .unknown, sameApp: false), .returnToStart)
        XCTAssertEqual(decide(sameApp: false, alive: false), .keepOnClipboard)
    }

    func testOtherWindowReturnsOrKeeps() {
        XCTAssertEqual(decide(current: .unknown, sameWindow: false), .returnToStart)
        XCTAssertEqual(decide(sameWindow: false, alive: false), .keepOnClipboard)
    }

    func testAnotherFieldInTheSameWindowNeedsCertainty() {
        XCTAssertEqual(decide(), .returnToStart)
        XCTAssertEqual(decide(current: .notText), .returnToStart)
        XCTAssertEqual(decide(current: .unknown), .pasteHere)
        XCTAssertEqual(decide(start: .unknown), .pasteHere)
        XCTAssertEqual(decide(sameElement: nil), .pasteHere)
        // Rebuilt by a web view: the old element is gone.
        XCTAssertEqual(decide(alive: false), .pasteHere)
    }

    func testMissingAccessibilityInfoBehavesAsBefore() {
        XCTAssertEqual(
            decide(start: .unknown, current: .unknown, sameWindow: nil, sameElement: nil, alive: false),
            .pasteHere
        )
    }

    func testStartedNowhereFollowsTheUser() {
        XCTAssertEqual(decide(start: .notText, sameApp: false), .pasteHere)
        XCTAssertEqual(decide(start: .notText, current: .notText), .keepOnClipboard)
    }

    func testNowhereToPasteKeepsTheClipboard() {
        XCTAssertEqual(decide(start: nil, current: .notText), .keepOnClipboard)
        XCTAssertEqual(decide(start: nil, current: .unknown), .pasteHere)
        XCTAssertEqual(decide(current: .notText, sameApp: false, alive: false), .keepOnClipboard)
    }

    func testClassification() {
        func kind(_ role: String?, selection: Bool = false, app: String = "com.example") -> FieldKind {
            FieldKind.classify(role: role, hasTextSelection: selection, bundleIdentifier: app)
        }
        XCTAssertEqual(kind("AXTextArea"), .text)
        XCTAssertEqual(kind("AXButton"), .notText)
        XCTAssertEqual(kind("AXButton", selection: true), .unknown)
        XCTAssertEqual(kind("AXTable"), .unknown)
        XCTAssertEqual(kind("AXWebArea"), .unknown)
        XCTAssertEqual(kind(nil), .unknown)
        XCTAssertEqual(kind("AXList", app: "com.apple.finder"), .notText)
        XCTAssertEqual(kind("AXTextField", app: "com.apple.finder"), .text)
    }
}
