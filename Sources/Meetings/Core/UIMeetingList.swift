import CoreGraphics
import Foundation

/// What the meetings list shows. Kept apart from `Meeting` so typing notes or a growing
/// transcript doesn't redraw the list.
struct UIMeetingRow: Identifiable, Equatable {
    let id: UUID
    let title: String
    let createdAt: Date
    let duration: TimeInterval
    let sourceApp: String?
    let status: Meeting.Status

    init(_ meeting: Meeting) {
        id = meeting.id
        title = meeting.title
        createdAt = meeting.createdAt
        duration = meeting.duration
        sourceApp = meeting.sourceApp
        status = meeting.status
    }
}

struct UIMeetingDay: Identifiable, Equatable {
    /// Start of the day.
    let id: Date
    let title: String
    let rows: [UIMeetingRow]

    /// Newest day first, newest meeting first within a day.
    static func group(
        _ rows: [UIMeetingRow], now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current
    ) -> [UIMeetingDay] {
        Dictionary(grouping: rows) { calendar.startOfDay(for: $0.createdAt) }
            .map { day, rows in
                UIMeetingDay(id: day, title: title(for: day, now: now, calendar: calendar, locale: locale),
                             rows: rows.sorted { $0.createdAt > $1.createdAt })
            }
            .sorted { $0.id > $1.id }
    }

    static func title(for day: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        let today = calendar.startOfDay(for: now)
        let daysAgo = calendar.dateComponents([.day], from: calendar.startOfDay(for: day), to: today).day ?? 0
        if daysAgo == 0 { return "Today" }
        if daysAgo == 1 { return "Yesterday" }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        if (2...6).contains(daysAgo) {
            formatter.setLocalizedDateFormatFromTemplate("EEEE")
        } else if calendar.component(.year, from: day) == calendar.component(.year, from: now) {
            formatter.setLocalizedDateFormatFromTemplate("EEE d MMMM")
        } else {
            formatter.setLocalizedDateFormatFromTemplate("d MMMM yyyy")
        }
        return formatter.string(from: day)
    }
}

enum UITimeText {
    /// "4:07", "1:02:03"
    static func clock(_ seconds: TimeInterval) -> String {
        let total = whole(seconds)
        let (hours, minutes, rest) = (total / 3600, total / 60 % 60, total % 60)
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest)
            : String(format: "%d:%02d", minutes, rest)
    }

    /// "42 min", "1 hr 5 min"
    static func duration(_ seconds: TimeInterval) -> String {
        let total = whole(seconds)
        guard total >= 60 else { return "\(total) sec" }
        let minutes = Int((Double(total) / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        return minutes % 60 == 0 ? "\(minutes / 60) hr" : "\(minutes / 60) hr \(minutes % 60) min"
    }

    /// For VoiceOver, which reads "4:07" as a time of day.
    static func spoken(_ seconds: TimeInterval) -> String {
        let total = whole(seconds)
        let parts = [(total / 3600, "hour"), (total / 60 % 60, "minute"), (total % 60, "second")]
            .filter { $0.0 > 0 }
            .map { "\($0.0) \($0.1)\($0.0 == 1 ? "" : "s")" }
        return parts.isEmpty ? "0 seconds" : parts.joined(separator: " ")
    }

    private static func whole(_ seconds: TimeInterval) -> Int {
        seconds.isFinite ? max(0, Int(seconds)) : 0
    }
}

enum UIExport {
    /// A file name Finder and other systems accept.
    static func fileName(title: String, date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let day = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        let banned = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.newlines).union(.controlCharacters)
        let clean = title.components(separatedBy: banned).joined(separator: " ")
            .split(separator: " ").joined(separator: " ")
        return "\(day) \(clean.isEmpty ? "Meeting" : String(clean.prefix(80)).trimmingCharacters(in: .whitespaces)).md"
    }
}

/// Where a small floating panel goes.
enum UIPanelPlacement {
    /// The remembered spot, moved back on screen if a display was unplugged or resized.
    static func origin(saved: CGPoint?, size: CGSize, screens: [CGRect], main: CGRect) -> CGPoint {
        guard let saved else {
            // Right edge, a little above the middle: clear of the dictation overlay at the top.
            return CGPoint(x: main.maxX - size.width - 16, y: main.minY + main.height * 0.6)
        }
        let center = CGPoint(x: saved.x + size.width / 2, y: saved.y + size.height / 2)
        let screen = screens.first { $0.contains(center) } ?? main
        return CGPoint(
            x: min(max(saved.x, screen.minX), screen.maxX - size.width),
            y: min(max(saved.y, screen.minY), screen.maxY - size.height)
        )
    }
}
