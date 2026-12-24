import XCTest
@testable import MeetingKit

final class UIMarkdownTests: XCTestCase {
    func testHeadingsParagraphsAndRules() {
        XCTAssertEqual(UIMarkdown.parse("# One\n\nFirst line\nsecond line\n\nNext\n\n---\n### Three\n#nope"), [
            .heading(level: 1, text: "One"),
            .paragraph("First line\nsecond line"),
            .paragraph("Next"),
            .rule,
            .heading(level: 3, text: "Three"),
            .paragraph("#nope"),
        ])
    }

    func testNestedListsWithAnyIndentWidth() {
        for indent in ["  ", "    ", "\t"] {
            let blocks = UIMarkdown.parse("- a\n\(indent)- b\n\(indent)\(indent)- c\n- d")
            XCTAssertEqual(blocks, [
                .item(level: 0, marker: .bullet, text: "a"),
                .item(level: 1, marker: .bullet, text: "b"),
                .item(level: 2, marker: .bullet, text: "c"),
                .item(level: 0, marker: .bullet, text: "d"),
            ])
        }
    }

    func testNumbersChecksAndWrappedItems() {
        XCTAssertEqual(UIMarkdown.parse("1. one\n   more\n2) two\n\n- [ ] todo\n- [x] done\n- [link](x)"), [
            .item(level: 0, marker: .number("1."), text: "one\nmore"),
            .item(level: 0, marker: .number("2."), text: "two"),
            .item(level: 0, marker: .check(done: false, line: 4), text: "todo"),
            .item(level: 0, marker: .check(done: true, line: 5), text: "done"),
            .item(level: 0, marker: .bullet, text: "[link](x)"),
        ])
    }

    func testBoldLineIsNotAListAndTextAfterAListIsAParagraph() {
        XCTAssertEqual(UIMarkdown.parse("**Bold** start\n- a\n\nAfter"), [
            .paragraph("**Bold** start"), .item(level: 0, marker: .bullet, text: "a"), .paragraph("After"),
        ])
    }

    func testQuoteCodeAndTable() {
        XCTAssertEqual(UIMarkdown.parse("> a\n> b\n\n```swift\n- x\n```\n| A | B |\n|---|:-:|\n| 1 | 2 |"), [
            .quote("a\nb"), .code("- x"), .table([["A", "B"], ["1", "2"]]),
        ])
    }

    func testUnclosedCodeFenceKeepsItsText() {
        XCTAssertEqual(UIMarkdown.parse("```\nabc"), [.code("abc")])
    }

    func testToggleCheckbox() {
        let source = "# T\n  - [ ] call [x] back\n- plain"
        let ticked = UIMarkdown.togglingCheckbox(in: source, line: 1)
        XCTAssertEqual(ticked, "# T\n  - [x] call [x] back\n- plain")
        XCTAssertEqual(UIMarkdown.togglingCheckbox(in: ticked, line: 1), source)
        XCTAssertEqual(UIMarkdown.togglingCheckbox(in: source, line: 2), source)
        XCTAssertEqual(UIMarkdown.togglingCheckbox(in: source, line: 9), source)
    }

    func testContinuingALine() {
        XCTAssertEqual(UIListLine("  - text")?.continuation, "  - ")
        XCTAssertEqual(UIListLine("9. text")?.continuation, "10. ")
        XCTAssertEqual(UIListLine("* [x] text")?.continuation, "* [ ] ")
        XCTAssertEqual(UIListLine("- ")?.text, "")
        XCTAssertEqual(UIListLine("- [ ] a")?.prefix, "- [ ] ")
        XCTAssertNil(UIListLine("-text"))
        XCTAssertNil(UIListLine("2026. A year"))
    }
}
