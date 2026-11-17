// A calendar date without a time zone (chrono's `NaiveDate`), as used by task
// fields and date properties.

public import Foundation

/// A day of the week.
public enum Weekday: Int, Sendable, Hashable, CaseIterable {
    case monday = 1, tuesday, wednesday, thursday, friday, saturday, sunday
}

/// A date in the proleptic Gregorian calendar without time or time zone
/// (chrono's `NaiveDate`). Years range over -262143...262142, as in chrono.
public struct LocalDate: Sendable, Hashable, Comparable, CustomStringConvertible {
    /// The proleptic Gregorian year (`0` is 1 BCE).
    public let year: Int
    /// 1...12
    public let month: Int
    /// 1...31
    public let day: Int

    static let minYear = -262_143
    static let maxYear = 262_142

    /// A valid date, or `nil` (month 13, February 30, out-of-range year, …).
    public init?(year: Int, month: Int, day: Int) {
        guard year >= LocalDate.minYear, year <= LocalDate.maxYear, month >= 1, month <= 12, day >= 1,
            day <= LocalDate.daysIn(year: year, month: month)
        else { return nil }
        self.year = year
        self.month = month
        self.day = day
    }

    private init(unchecked year: Int, _ month: Int, _ day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    /// Parses `YYYY-MM-DD` the way chrono's
    /// `NaiveDate::parse_from_str(s, "%Y-%m-%d")` does: the year may have
    /// 1–4 digits (more with an explicit sign), month and day 1–2 digits,
    /// whitespace is skipped before each number, nothing may follow.
    public init?(_ text: some StringProtocol) {
        let u = Array(text.utf16)
        var i = 0
        func skipSpace() { i = u.trimStart(i, u.count) }
        func number(max: Int) -> Int? {
            var v = 0
            var k = 0
            while i < u.count && k < max && isAsciiDigit(u[i]) {
                let (m, o1) = v.multipliedReportingOverflow(by: 10)
                let (a, o2) = m.addingReportingOverflow(Int(u[i] - U.zero))
                if o1 || o2 { return nil }
                v = a
                i += 1
                k += 1
            }
            return k == 0 ? nil : v
        }
        func dash() -> Bool {
            guard i < u.count, u[i] == U.dash else { return false }
            i += 1
            return true
        }
        skipSpace()
        let year: Int
        if i < u.count && (u[i] == U.dash || u[i] == U.plus) {
            let negative = u[i] == U.dash
            i += 1
            guard let v = number(max: Int.max) else { return nil }
            year = negative ? -v : v
        } else {
            guard let v = number(max: 4) else { return nil }
            year = v
        }
        guard dash() else { return nil }
        skipSpace()
        guard let month = number(max: 2), dash() else { return nil }
        skipSpace()
        guard let day = number(max: 2), i == u.count else { return nil }
        self.init(year: year, month: month, day: day)
    }

    /// The Gregorian calendar in the user's time zone: task dates are always
    /// Gregorian (YYYY-MM-DD), whatever calendar the user reads.
    public static var gregorian: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .current
        return c
    }

    /// The date `date` falls on in `calendar` (Gregorian in the user's time
    /// zone by default).
    public init(_ date: Date, calendar: Calendar = LocalDate.gregorian) {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        self.init(unchecked: c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }

    /// Today in `calendar`.
    public static func today(calendar: Calendar = LocalDate.gregorian) -> LocalDate {
        LocalDate(Date(), calendar: calendar)
    }

    /// Year, month and day as date components (no calendar or time).
    public var dateComponents: DateComponents {
        DateComponents(year: year, month: month, day: day)
    }

    /// `YYYY-MM-DD` (chrono's `%Y-%m-%d`: years outside 0...9999 get a sign).
    public var description: String {
        func pad(_ v: Int, _ w: Int) -> String {
            let s = String(v)
            return s.count >= w ? s : String(repeating: "0", count: w - s.count) + s
        }
        let y: String
        if (0...9999).contains(year) {
            y = pad(year, 4)
        } else {
            y = (year < 0 ? "-" : "+") + pad(abs(year), 4)
        }
        return "\(y)-\(pad(month, 2))-\(pad(day, 2))"
    }

    /// Earlier dates first.
    public static func < (a: LocalDate, b: LocalDate) -> Bool {
        (a.year, a.month, a.day) < (b.year, b.month, b.day)
    }

    // ----- arithmetic -------------------------------------------------------

    static func isLeap(_ y: Int) -> Bool { (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 }

    static func daysIn(year: Int, month: Int) -> Int {
        switch month {
        case 2: return isLeap(year) ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    /// Days since 1970-01-01.
    var dayNumber: Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = (month + 9) % 12
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    /// The date `days` days after 1970-01-01, if in range.
    init?(dayNumber z0: Int) {
        guard z0 > -100_000_000, z0 < 100_000_000 else { return nil }
        let z = z0 + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        let y = yoe + era * 400 + (m <= 2 ? 1 : 0)
        self.init(year: y, month: m, day: d)
    }

    /// The day of the week.
    public var weekday: Weekday {
        // 1970-01-01 was a Thursday.
        let i = ((dayNumber % 7) + 7 + 3) % 7
        return Weekday(rawValue: i + 1)!
    }

    /// `days` later (earlier when negative), or `nil` out of range.
    public func adding(days: Int) -> LocalDate? {
        let (z, o) = dayNumber.addingReportingOverflow(days)
        return o ? nil : LocalDate(dayNumber: z)
    }

    /// `months` later (earlier when negative), clamped to the last day of
    /// the resulting month (chrono's `checked_add_months`), or `nil` out of
    /// range.
    public func adding(months: Int) -> LocalDate? {
        let (t, o) = (year * 12 + month - 1).addingReportingOverflow(months)
        if o { return nil }
        let y = t >= 0 ? t / 12 : (t - 11) / 12
        let m = t - y * 12 + 1
        guard y >= LocalDate.minYear, y <= LocalDate.maxYear else { return nil }
        return LocalDate(year: y, month: m, day: min(day, LocalDate.daysIn(year: y, month: m)))
    }

    /// Whole days from `other` to `self`.
    public func days(since other: LocalDate) -> Int {
        dayNumber - other.dayNumber
    }

    /// The same month on another day, clamped to the month's last day.
    func withDayClamped(_ d: Int) -> LocalDate {
        LocalDate(unchecked: year, month, min(max(d, 1), LocalDate.daysIn(year: year, month: month)))
    }
}
