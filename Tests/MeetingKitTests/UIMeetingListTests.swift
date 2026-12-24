import XCTest
@testable import MeetingKit

final class UIMeetingListTests: XCTestCase {
    private let locale = Locale(identifier: "en_US")
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()

    private func date(_ text: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text)!
    }

    func testGroupsByLocalDayNewestFirst() {
        let rows = ["2026-03-09 09:00", "2026-03-10 00:05", "2026-03-10 15:00", "2026-03-08 23:59"]
            .map { UIMeetingRow(Meeting(title: $0, createdAt: date($0))) }
        let days = UIMeetingDay.group(rows, now: date("2026-03-10 16:00"), calendar: calendar, locale: locale)
        XCTAssertEqual(days.map(\.title), ["Today", "Yesterday", "Sunday"])
        XCTAssertEqual(days[0].rows.map(\.title), ["2026-03-10 15:00", "2026-03-10 00:05"])
    }

    func testOlderDayTitles() {
        func title(_ day: String) -> String {
            UIMeetingDay.title(for: date(day), now: date("2026-03-10 16:00"), calendar: calendar, locale: locale)
        }
        XCTAssertEqual(title("2026-03-04 10:00"), "Wednesday")
        XCTAssertEqual(title("2026-03-03 10:00"), "Tue, March 3")
        XCTAssertEqual(title("2025-12-03 10:00"), "December 3, 2025")
    }

    func testTimes() {
        XCTAssertEqual(UITimeText.clock(247.9), "4:07")
        XCTAssertEqual(UITimeText.clock(3723), "1:02:03")
        XCTAssertEqual(UITimeText.clock(-.infinity), "0:00")
        XCTAssertEqual(UITimeText.duration(42), "42 sec")
        XCTAssertEqual(UITimeText.duration(3599), "1 hr")
        XCTAssertEqual(UITimeText.duration(3900), "1 hr 5 min")
        XCTAssertEqual(UITimeText.spoken(3661), "1 hour 1 minute 1 second")
        XCTAssertEqual(UITimeText.spoken(0), "0 seconds")
    }

    func testExportFileName() {
        let day = date("2026-03-03 10:00")
        XCTAssertEqual(UIExport.fileName(title: "Q2: plan / budget\n", date: day, calendar: calendar),
                       "2026-03-03 Q2 plan budget.md")
        XCTAssertEqual(UIExport.fileName(title: "  ", date: day, calendar: calendar), "2026-03-03 Meeting.md")
    }

    func testPanelStaysOnScreen() {
        let main = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let second = CGRect(x: 1000, y: 0, width: 500, height: 500)
        let size = CGSize(width: 200, height: 40)
        func origin(_ x: CGFloat, _ y: CGFloat, _ screens: [CGRect]) -> CGPoint {
            UIPanelPlacement.origin(saved: CGPoint(x: x, y: y), size: size, screens: screens, main: main)
        }
        XCTAssertEqual(origin(1100, 100, [main, second]), CGPoint(x: 1100, y: 100))
        XCTAssertEqual(origin(1100, 100, [main]), CGPoint(x: 800, y: 100))
        XCTAssertEqual(origin(-50, 780, [main]), CGPoint(x: 0, y: 760))
        XCTAssertTrue(main.contains(CGRect(
            origin: UIPanelPlacement.origin(saved: nil, size: size, screens: [main], main: main), size: size)))
    }
}
