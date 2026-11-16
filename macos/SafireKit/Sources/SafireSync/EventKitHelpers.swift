// Pure conversions for the EventKit bridge, kept apart from the EventKit
// calls so they can be unit tested (Rust `eventkit.rs` `helpers`).

import Foundation
import SafireMarkdown

enum EventKitHelpers {
    /// A date from date-component values; `nil` if any is undefined or out
    /// of range.
    static func dateFromParts(_ year: Int?, _ month: Int?, _ day: Int?) -> LocalDate? {
        guard let year, let month, let day else { return nil }
        return LocalDate(year: year, month: month, day: day)
    }

    /// Hour and minute from date-component values; `nil` when the hour is
    /// undefined (a date-only due date). An undefined minute counts as 0.
    static func timeFromParts(_ hour: Int?, _ minute: Int?) -> TimeOfDay? {
        guard let hour else { return nil }
        let minute = minute ?? 0
        guard (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        return TimeOfDay(hour: hour, minute: minute)
    }

    /// The local calendar day containing `timestamp` (seconds since 1970).
    static func localDay(_ timestamp: Double, calendar: Calendar = SafireTasks.calendar) -> LocalDate? {
        guard timestamp.isFinite else { return nil }
        return LocalDate(Date(timeIntervalSince1970: timestamp.rounded(.down)), calendar: calendar)
    }

    /// Seconds since 1970 of the first local instant of `day` (00:00, or the
    /// end of a DST gap that swallows midnight).
    static func localMidnight(_ day: LocalDate, calendar: Calendar = SafireTasks.calendar) -> Double {
        var noon = day.dateComponents
        noon.hour = 12
        guard let date = calendar.date(from: noon) else {
            // Out of the calendar's range: midnight UTC, as Rust falls back to.
            return Double(day.days(since: LocalDate(year: 1970, month: 1, day: 1)!)) * 86_400
        }
        return calendar.startOfDay(for: date).timeIntervalSince1970
    }

    /// `day` moved by `days` calendar days.
    static func shiftDate(_ day: LocalDate, _ days: Int) -> LocalDate? {
        day.adding(days: days)
    }

    /// Move `timestamp` by `days` calendar days, keeping its local
    /// wall-clock time across DST changes (falling back to whole 24 h days
    /// when that wall-clock time does not exist).
    static func shiftDays(_ timestamp: Double, _ days: Int, calendar: Calendar = SafireTasks.calendar) -> Double {
        if days == 0 || !timestamp.isFinite { return timestamp }
        let fixed = timestamp + Double(days) * 86_400
        let seconds = timestamp.rounded(.down)
        let units: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute, .second]
        var wall = calendar.dateComponents(units, from: Date(timeIntervalSince1970: seconds))
        guard let y = wall.year, let m = wall.month, let d = wall.day,
            let moved = LocalDate(year: y, month: m, day: d)?.adding(days: days)
        else { return fixed }
        wall.year = moved.year
        wall.month = moved.month
        wall.day = moved.day
        guard var t = calendar.date(from: wall) else { return fixed }
        func same(_ date: Date) -> Bool {
            let c = calendar.dateComponents(units, from: date)
            return c.year == wall.year && c.month == wall.month && c.day == wall.day && c.hour == wall.hour
                && c.minute == wall.minute && c.second == wall.second
        }
        // A wall-clock time in a DST gap doesn't exist (Foundation would move it).
        guard same(t) else { return fixed }
        // A repeated wall-clock time (DST ends): the earlier one.
        let earlier = t.addingTimeInterval(-3600)
        if same(earlier) { t = earlier }
        return t.timeIntervalSince1970 + (timestamp - seconds)
    }

    /// Whether an event `[start, end)` overlaps the range `[from, to)`; a
    /// zero-length event counts when it starts inside the range.
    static func overlaps(_ start: Double, _ end: Double, _ from: Double, _ to: Double) -> Bool {
        start < to && (end > from || start >= from)
    }

    /// Reject patches EventKit would refuse to save, before anything is modified.
    static func validate(_ patch: ReminderPatch) throws {
        if let p = patch.priority, p > 9 || p < 0 {
            throw SyncError("Invalid priority \(p) (expected 0-9)")
        }
    }

    /// Clamp a colour component to 0…1.
    static func unit(_ component: Double) -> Double {
        component.isFinite ? min(max(component, 0), 1) : 0
    }
}
