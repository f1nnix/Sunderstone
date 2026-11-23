//! A calendar date without a time zone (chrono's `NaiveDate`), as used by
//! task fields and date properties (Swift `LocalDate.swift`).
//!
//! The core has no clock: "today" always comes from the shell.

use std::fmt;

use crate::unicode::{DASH, PLUS, ZERO, is_ascii_digit, trim_start};

/// A day of the week.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Weekday {
    Monday = 1,
    Tuesday,
    Wednesday,
    Thursday,
    Friday,
    Saturday,
    Sunday,
}

impl Weekday {
    /// Every day, Monday first.
    pub const ALL: [Weekday; 7] = [
        Weekday::Monday,
        Weekday::Tuesday,
        Weekday::Wednesday,
        Weekday::Thursday,
        Weekday::Friday,
        Weekday::Saturday,
        Weekday::Sunday,
    ];

    /// 1 (Monday) … 7 (Sunday), Swift's `rawValue`.
    pub fn number(self) -> u32 {
        self as u32
    }
}

/// A date in the proleptic Gregorian calendar without time or time zone
/// (chrono's `NaiveDate`). Years range over -262143...262142, as in chrono.
/// Ordered by date.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct LocalDate {
    year: i32,
    month: u32,
    day: u32,
}

const MIN_YEAR: i64 = -262_143;
const MAX_YEAR: i64 = 262_142;

fn is_leap(y: i64) -> bool {
    (y % 4 == 0 && y % 100 != 0) || y % 400 == 0
}

fn days_in(year: i64, month: i64) -> i64 {
    match month {
        2 => {
            if is_leap(year) {
                29
            } else {
                28
            }
        }
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

impl LocalDate {
    /// A valid date, or `None` (month 13, February 30, out-of-range year, …).
    pub fn new(year: i32, month: u32, day: u32) -> Option<Self> {
        Self::checked(year as i64, month as i64, day as i64)
    }

    fn checked(year: i64, month: i64, day: i64) -> Option<Self> {
        if !(MIN_YEAR..=MAX_YEAR).contains(&year)
            || !(1..=12).contains(&month)
            || day < 1
            || day > days_in(year, month)
        {
            return None;
        }
        Some(LocalDate { year: year as i32, month: month as u32, day: day as u32 })
    }

    /// The proleptic Gregorian year (`0` is 1 BCE).
    pub fn year(self) -> i32 {
        self.year
    }

    /// 1...12
    pub fn month(self) -> u32 {
        self.month
    }

    /// 1...31
    pub fn day(self) -> u32 {
        self.day
    }

    /// Parses `YYYY-MM-DD` the way chrono's
    /// `NaiveDate::parse_from_str(s, "%Y-%m-%d")` does: the year may have
    /// 1–4 digits (more with an explicit sign), month and day 1–2 digits,
    /// whitespace is skipped before each number, nothing may follow.
    pub fn parse(text: &str) -> Option<Self> {
        let u: Vec<u16> = text.encode_utf16().collect();
        Self::parse_utf16(&u)
    }

    pub(crate) fn parse_utf16(u: &[u16]) -> Option<Self> {
        let n = u.len();
        let mut i = 0;
        let number = |i: &mut usize, max: usize| -> Option<i64> {
            let mut v: i64 = 0;
            let mut k = 0;
            while *i < n && k < max && is_ascii_digit(u[*i]) {
                v = v.checked_mul(10)?.checked_add((u[*i] - ZERO) as i64)?;
                *i += 1;
                k += 1;
            }
            if k == 0 { None } else { Some(v) }
        };
        let dash = |i: &mut usize| -> bool {
            if *i < n && u[*i] == DASH {
                *i += 1;
                true
            } else {
                false
            }
        };
        i = trim_start(u, i, n);
        let year = if i < n && (u[i] == DASH || u[i] == PLUS) {
            let negative = u[i] == DASH;
            i += 1;
            let v = number(&mut i, usize::MAX)?;
            if negative { -v } else { v }
        } else {
            number(&mut i, 4)?
        };
        if !dash(&mut i) {
            return None;
        }
        i = trim_start(u, i, n);
        let month = number(&mut i, 2)?;
        if !dash(&mut i) {
            return None;
        }
        i = trim_start(u, i, n);
        let day = number(&mut i, 2)?;
        if i != n {
            return None;
        }
        Self::checked(year, month, day)
    }

    // ----- arithmetic -------------------------------------------------------

    /// Days since 1970-01-01.
    pub fn day_number(self) -> i64 {
        let (year, month, day) = (self.year as i64, self.month as i64, self.day as i64);
        let y = if month <= 2 { year - 1 } else { year };
        let era = (if y >= 0 { y } else { y - 399 }) / 400;
        let yoe = y - era * 400;
        let mp = (month + 9) % 12;
        let doy = (153 * mp + 2) / 5 + day - 1;
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
        era * 146_097 + doe - 719_468
    }

    /// The date `days` days after 1970-01-01, if in range.
    pub fn from_day_number(z0: i64) -> Option<Self> {
        if !(-100_000_000 < z0 && z0 < 100_000_000) {
            return None;
        }
        let z = z0 + 719_468;
        let era = (if z >= 0 { z } else { z - 146_096 }) / 146_097;
        let doe = z - era * 146_097;
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        let mp = (5 * doy + 2) / 153;
        let d = doy - (153 * mp + 2) / 5 + 1;
        let m = if mp < 10 { mp + 3 } else { mp - 9 };
        let y = yoe + era * 400 + if m <= 2 { 1 } else { 0 };
        Self::checked(y, m, d)
    }

    /// The day of the week.
    pub fn weekday(self) -> Weekday {
        // 1970-01-01 was a Thursday.
        let i = ((self.day_number() % 7) + 7 + 3) % 7;
        Weekday::ALL[i as usize]
    }

    /// `days` later (earlier when negative), or `None` out of range.
    pub fn adding_days(self, days: i64) -> Option<Self> {
        Self::from_day_number(self.day_number().checked_add(days)?)
    }

    /// `months` later (earlier when negative), clamped to the last day of
    /// the resulting month (chrono's `checked_add_months`), or `None` out of
    /// range.
    pub fn adding_months(self, months: i64) -> Option<Self> {
        let t = (self.year as i64 * 12 + self.month as i64 - 1).checked_add(months)?;
        let y = if t >= 0 { t / 12 } else { (t - 11) / 12 };
        let m = t - y * 12 + 1;
        if !(MIN_YEAR..=MAX_YEAR).contains(&y) {
            return None;
        }
        Self::checked(y, m, (self.day as i64).min(days_in(y, m)))
    }

    /// Whole days from `other` to `self`.
    pub fn days_since(self, other: LocalDate) -> i64 {
        self.day_number() - other.day_number()
    }

    /// The same month on another day, clamped to the month's last day.
    pub(crate) fn with_day_clamped(self, d: i64) -> Self {
        let last = days_in(self.year as i64, self.month as i64);
        LocalDate { day: d.clamp(1, last) as u32, ..self }
    }
}

/// `YYYY-MM-DD` (chrono's `%Y-%m-%d`: years outside 0...9999 get a sign).
impl fmt::Display for LocalDate {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if (0..=9999).contains(&self.year) {
            write!(f, "{:04}", self.year)?;
        } else {
            let sign = if self.year < 0 { '-' } else { '+' };
            write!(f, "{sign}{:04}", self.year.unsigned_abs())?;
        }
        write!(f, "-{:02}-{:02}", self.month, self.day)
    }
}

impl std::str::FromStr for LocalDate {
    type Err = ();

    /// See [`LocalDate::parse`].
    fn from_str(s: &str) -> Result<Self, ()> {
        LocalDate::parse(s).ok_or(())
    }
}
