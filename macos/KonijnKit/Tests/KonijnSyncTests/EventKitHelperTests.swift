import Foundation
import KonijnMarkdown
import Testing

@testable import KonijnSync

// Ported from src/tasks/eventkit.rs tests. EventKit itself is only exercised
// by the self-test (`--reminders-selftest`), never by unit tests.

private typealias H = EventKitHelpers

private func date(_ y: Int, _ m: Int, _ d: Int) -> LocalDate { LocalDate(year: y, month: m, day: d)! }

private func zone(_ id: String) -> Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: id)!
    return c
}

@Test func dateParts() {
    #expect(H.dateFromParts(2026, 11, 13) == date(2026, 11, 13))
    #expect(H.dateFromParts(nil, 11, 13) == nil)
    #expect(H.dateFromParts(2026, nil, 13) == nil)
    #expect(H.dateFromParts(2026, 2, 30) == nil)
    #expect(H.dateFromParts(2026, -1, 3) == nil)
}

@Test func timeParts() {
    #expect(H.timeFromParts(nil, nil) == nil)
    #expect(H.timeFromParts(nil, 30) == nil)
    #expect(H.timeFromParts(9, 30) == TimeOfDay(hour: 9, minute: 30))
    #expect(H.timeFromParts(0, nil) == TimeOfDay(hour: 0, minute: 0))
    #expect(H.timeFromParts(24, 0) == nil)
    #expect(H.timeFromParts(-1, 0) == nil)
    #expect(H.timeFromParts(9, 60) == nil)
}

@Test func midnightIsStartOfLocalDay() {
    let zones = [KonijnTasks.calendar] + ["America/New_York", "Europe/Berlin", "Australia/Lord_Howe", "UTC"].map(zone)
    for calendar in zones {
        for day in [date(2026, 1, 1), date(2026, 3, 8), date(2026, 3, 29), date(2026, 9, 6), date(2026, 10, 25)] {
            let start = H.localMidnight(day, calendar: calendar)
            #expect(H.localDay(start, calendar: calendar) == day, "\(calendar.timeZone.identifier) \(day)")
            #expect(H.localDay(start - 1, calendar: calendar) == day.adding(days: -1))
        }
    }
}

@Test func midnightInADSTGapIsTheGapsEnd() {
    // São Paulo started DST at midnight in 2018: 2018-11-04 began at 01:00.
    let calendar = zone("America/Sao_Paulo")
    let start = H.localMidnight(date(2018, 11, 4), calendar: calendar)
    let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: Date(timeIntervalSince1970: start))
    #expect(c.day == 4 && c.hour == 1 && c.minute == 0)
    #expect(H.localDay(start - 1, calendar: calendar) == date(2018, 11, 3))
}

@Test func localDayOfTimestamp() {
    let now = Date()
    #expect(H.localDay(now.timeIntervalSince1970) == KonijnTasks.today())
    #expect(H.localDay(.nan) == nil)
    #expect(H.localDay(.infinity) == nil)
    // 2026-11-13 23:30 UTC is already the 14th in Berlin.
    let ts = H.localMidnight(date(2026, 11, 13), calendar: zone("UTC")) + 23.5 * 3600
    #expect(H.localDay(ts, calendar: zone("Europe/Berlin")) == date(2026, 11, 14))
    #expect(H.localDay(ts, calendar: zone("America/New_York")) == date(2026, 11, 13))
}

@Test func shiftingDaysKeepsWallClockTime() {
    for calendar in [KonijnTasks.calendar, zone("America/New_York"), zone("Europe/Berlin")] {
        func wall(_ ts: Double) -> DateComponents {
            calendar.dateComponents([.hour, .minute, .second], from: Date(timeIntervalSince1970: ts.rounded(.down)))
        }
        let start = H.localMidnight(date(2026, 3, 20), calendar: calendar) + 9.5 * 3600 + 0.25
        for days in [-40, -1, 1, 7, 40, 200] {
            let moved = H.shiftDays(start, days, calendar: calendar)
            #expect(wall(moved) == wall(start), "\(days) days")
            #expect(H.localDay(moved, calendar: calendar) == H.shiftDate(date(2026, 3, 20), days))
            #expect(moved - moved.rounded(.down) == start - start.rounded(.down))
            #expect(H.shiftDays(moved, -days, calendar: calendar) == start)
        }
        #expect(H.shiftDays(start, 0, calendar: calendar) == start)
    }
}

@Test func shiftingIntoADSTGapFallsBackToWholeDays() {
    // 2026-03-08 02:30 doesn't exist in New York.
    let calendar = zone("America/New_York")
    let start = H.localMidnight(date(2026, 3, 7), calendar: calendar) + 2.5 * 3600
    #expect(H.shiftDays(start, 1, calendar: calendar) == start + 86_400)
}

@Test func shiftingIntoARepeatedHourTakesTheEarlierOne() {
    // 2026-11-01 01:30 happens twice in New York: EDT first.
    let calendar = zone("America/New_York")
    let start = H.localMidnight(date(2026, 10, 31), calendar: calendar) + 1.5 * 3600
    let moved = H.shiftDays(start, 1, calendar: calendar)
    #expect(moved == start + 86_400)
    #expect(calendar.timeZone.isDaylightSavingTime(for: Date(timeIntervalSince1970: moved)))
}

@Test func dateShift() {
    #expect(H.shiftDate(date(2026, 2, 27), 2) == date(2026, 3, 1))
    #expect(H.shiftDate(date(2026, 1, 1), -1) == date(2025, 12, 31))
    #expect(H.shiftDate(date(2026, 1, 1), Int.max) == nil)
}

@Test func overlap() {
    #expect(H.overlaps(5, 15, 10, 20))
    #expect(H.overlaps(15, 25, 10, 20))
    #expect(H.overlaps(10, 10, 10, 20))
    #expect(!H.overlaps(0, 10, 10, 20))
    #expect(!H.overlaps(20, 30, 10, 20))
    #expect(!H.overlaps(20, 20, 10, 20))
}

@Test func patchValidation() {
    #expect(throws: Never.self) { try H.validate(ReminderPatch(priority: 0)) }
    #expect(throws: Never.self) { try H.validate(ReminderPatch(priority: 9)) }
    #expect(throws: SyncError("Invalid priority 10 (expected 0-9)")) { try H.validate(ReminderPatch(priority: 10)) }
    #expect(throws: Never.self) { try H.validate(ReminderPatch()) }
}

@Test func colourComponents() {
    #expect(H.unit(0.5) == 0.5)
    #expect(H.unit(-0.1) == 0)
    #expect(H.unit(1.2) == 1)
    #expect(H.unit(.nan) == 0)
}

// The EventKit-free parts of the bridge.

@Test func movedComponentsKeepTheTimeOfDay() {
    var old = DateComponents()
    old.year = 2026
    old.month = 11
    old.day = 13
    old.hour = 9
    old.timeZone = TimeZone(identifier: "Europe/Berlin")
    let moved = EventKitBridge.movedComponents(old, date(2026, 12, 1))
    #expect(moved.calendar?.identifier == .gregorian)
    #expect(moved.year == 2026 && moved.month == 12 && moved.day == 1)
    #expect(moved.hour == 9 && moved.minute == 0)
    #expect(moved.timeZone == TimeZone(identifier: "Europe/Berlin"))
    // Date-only stays date-only (floating).
    let floating = EventKitBridge.movedComponents(DateComponents(year: 2026, month: 1, day: 1), date(2026, 1, 2))
    #expect(floating.hour == nil && floating.minute == nil && floating.timeZone == nil)
    #expect(EventKitBridge.movedComponents(nil, date(2026, 1, 2)).day == 2)
    #expect(EventKitBridge.componentsDay(moved) == date(2026, 12, 1))
    #expect(EventKitBridge.componentsDay(DateComponents(month: 1, day: 1)) == nil)
}

@Test func patchURLs() throws {
    func change(_ url: String??) throws -> String {
        switch try EventKitBridge.parseURL(ReminderPatch(url: url)) {
        case .keep: "keep"
        case .clear: "clear"
        case .set(let u): u.absoluteString
        }
    }
    #expect(try change(nil) == "keep")
    #expect(try change(.some(nil)) == "clear")
    #expect(try change(.some(" ")) == "clear")
    #expect(try change(.some("konijn://task/k3x9qa")) == "konijn://task/k3x9qa")
    #expect(throws: SyncError.self) { try change(.some("ht tp://bad url")) }
    #expect(EventKitBridge.nonEmpty("") == nil && EventKitBridge.nonEmpty(nil) == nil)
    #expect(EventKitBridge.nonEmpty("x") == "x")
}

@Test func accessNames() {
    #expect([Access.notDetermined, .restricted, .denied, .writeOnly, .full].map(\.description) == [
        "NotDetermined", "Restricted", "Denied", "WriteOnly", "Full",
    ])
}
