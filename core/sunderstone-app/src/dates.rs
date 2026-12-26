//! Date patterns in the moment.js style daily notes are named with
//! (`YYYY-MM-DD`, `YYYY/MM/YYYY-MM-DD`, `dddd, D MMMM YYYY`, `[week] WW`): a day (or a
//! moment) formatted, and a day parsed back, as the Daily Notes plugin of
//! earlier versions did (so its vaults' names still parse).
//!
//! Tokens: `YYYY YY MMMM MMM MM M Do DD D dddd ddd dd d E HH H hh h mm m ss
//! s A a WW W`; `[text]` is literal. Names are English: the core has no
//! locale.

use sunderstone_markdown::LocalDate;

use crate::capabilities::LocalTime;

/// A day and a time of day.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Moment {
    pub date: LocalDate,
    pub hour: u8,
    pub minute: u8,
    pub second: u8,
}

impl Moment {
    /// The start of `date` (what a day formats as).
    pub fn day(date: LocalDate) -> Moment {
        Moment { date, hour: 0, minute: 0, second: 0 }
    }

    /// The runtime's clock, if its date is valid.
    pub fn local(t: &LocalTime) -> Option<Moment> {
        let date = LocalDate::new(t.year, t.month as u32, t.day as u32)?;
        Some(Moment { date, hour: t.hour, minute: t.minute, second: t.second })
    }
}

pub const MONTHS: [&str; 12] =
    ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"];
pub const MONTHS_SHORT: [&str; 12] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
/// Monday first.
pub const WEEKDAYS: [&str; 7] = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"];
pub const WEEKDAYS_SHORT: [&str; 7] = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"];
const WEEKDAYS_MIN: [&str; 7] = ["Mo", "Tu", "We", "Th", "Fr", "Sa", "Su"];

/// The tokens, in the order they are tried at a position (longest first,
/// as the plugin's pattern had them).
const TOKENS: [&str; 26] = [
    "YYYY", "YY", "MMMM", "MMM", "MM", "M", "Do", "DD", "D", "dddd", "ddd", "dd", "d", "E", "HH", "H", "hh", "h", "mm", "m",
    "ss", "s", "A", "a", "WW", "W",
];

#[derive(Clone, Debug, PartialEq, Eq)]
enum Piece {
    Text(String),
    Token(&'static str),
}

/// The pattern as literal text and tokens, left to right.
fn pieces(pattern: &str) -> Vec<Piece> {
    let mut out: Vec<Piece> = Vec::new();
    let text = |out: &mut Vec<Piece>, s: &str| match out.last_mut() {
        Some(Piece::Text(t)) => t.push_str(s),
        _ => out.push(Piece::Text(s.to_string())),
    };
    let mut i = 0;
    while i < pattern.len() {
        let rest = &pattern[i..];
        if let Some(inner) = rest.strip_prefix('[')
            && let Some(close) = inner.find(']')
        {
            text(&mut out, &inner[..close]);
            i += close + 2;
            continue;
        }
        if let Some(tok) = TOKENS.iter().find(|t| rest.starts_with(**t)) {
            out.push(Piece::Token(tok));
            i += tok.len();
            continue;
        }
        let Some(c) = rest.chars().next() else { break };
        text(&mut out, &rest[..c.len_utf8()]);
        i += c.len_utf8();
    }
    out
}

fn ordinal(n: u32) -> &'static str {
    if (11..=13).contains(&(n % 100)) {
        return "th";
    }
    match n % 10 {
        1 => "st",
        2 => "nd",
        3 => "rd",
        _ => "th",
    }
}

/// The ISO 8601 week of `d` (1…53).
pub fn iso_week(d: LocalDate) -> u32 {
    let wd = d.weekday().number() as i64;
    let Some(thursday) = d.adding_days(4 - wd) else { return 1 };
    let Some(jan1) = LocalDate::new(thursday.year(), 1, 1) else { return 1 };
    (thursday.days_since(jan1) / 7 + 1) as u32
}

/// `pattern` filled in for `m`.
pub fn format(m: Moment, pattern: &str) -> String {
    let d = m.date;
    let wd = d.weekday().number() as usize; // 1 = Monday … 7 = Sunday
    let h12 = (m.hour as u32 + 11) % 12 + 1;
    let mut out = String::new();
    for piece in pieces(pattern) {
        let tok = match piece {
            Piece::Text(t) => {
                out.push_str(&t);
                continue;
            }
            Piece::Token(t) => t,
        };
        let s = match tok {
            "YYYY" => format!("{:04}", d.year()),
            "YY" => format!("{:02}", d.year().rem_euclid(100)),
            "MMMM" => MONTHS[(d.month() - 1) as usize].to_string(),
            "MMM" => MONTHS_SHORT[(d.month() - 1) as usize].to_string(),
            "MM" => format!("{:02}", d.month()),
            "M" => d.month().to_string(),
            "Do" => format!("{}{}", d.day(), ordinal(d.day())),
            "DD" => format!("{:02}", d.day()),
            "D" => d.day().to_string(),
            "dddd" => WEEKDAYS[wd - 1].to_string(),
            "ddd" => WEEKDAYS_SHORT[wd - 1].to_string(),
            "dd" => WEEKDAYS_MIN[wd - 1].to_string(),
            // JavaScript's getDay: Sunday is 0.
            "d" => (wd % 7).to_string(),
            "E" => wd.to_string(),
            "HH" => format!("{:02}", m.hour),
            "H" => m.hour.to_string(),
            "hh" => format!("{h12:02}"),
            "h" => h12.to_string(),
            "mm" => format!("{:02}", m.minute),
            "m" => m.minute.to_string(),
            "ss" => format!("{:02}", m.second),
            "s" => m.second.to_string(),
            "A" => if m.hour < 12 { "AM" } else { "PM" }.to_string(),
            "a" => if m.hour < 12 { "am" } else { "pm" }.to_string(),
            "WW" => format!("{:02}", iso_week(d)),
            "W" => iso_week(d).to_string(),
            other => other.to_string(),
        };
        out.push_str(&s);
    }
    out
}

/// A part of a pattern to match.
#[derive(Clone, Debug)]
enum Part {
    /// Literal text, any case.
    Text(Vec<char>),
    /// `min..=max` ASCII digits, stored in `field`; `suffix`: an optional
    /// `st|nd|rd|th` after them (`Do`).
    Digits { min: usize, max: usize, field: Option<Field>, suffix: bool },
    /// One of the names, any case; a month's sets the month.
    Names { names: &'static [&'static str], month: bool, two: bool },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Field {
    Year,
    Year2,
    Month,
    Day,
}

fn parts(pattern: &str) -> Vec<Part> {
    pieces(pattern)
        .into_iter()
        .map(|p| {
            let digits = |min, max, field| Part::Digits { min, max, field, suffix: false };
            match p {
                Piece::Text(t) => Part::Text(t.chars().collect()),
                Piece::Token(t) => match t {
                    "YYYY" => digits(4, 4, Some(Field::Year)),
                    "YY" => digits(2, 2, Some(Field::Year2)),
                    "MM" => digits(2, 2, Some(Field::Month)),
                    "M" => digits(1, 2, Some(Field::Month)),
                    "DD" => digits(2, 2, Some(Field::Day)),
                    "D" => digits(1, 2, Some(Field::Day)),
                    "Do" => Part::Digits { min: 1, max: 2, field: Some(Field::Day), suffix: true },
                    "MMMM" => Part::Names { names: &MONTHS, month: true, two: false },
                    "MMM" => Part::Names { names: &MONTHS_SHORT, month: true, two: false },
                    "dddd" => Part::Names { names: &WEEKDAYS, month: false, two: false },
                    "ddd" => Part::Names { names: &WEEKDAYS_SHORT, month: false, two: false },
                    "dd" => Part::Names { names: &WEEKDAYS_SHORT, month: false, two: true },
                    // Week numbers, weekday numbers, times (and, as in the
                    // plugin, AM/PM): one or two digits, not used.
                    _ => digits(1, 2, None),
                },
            }
        })
        .collect()
}

/// `text` starts at `at` with `word`, ignoring case.
fn starts_ci(text: &[char], at: usize, word: &[char]) -> bool {
    at + word.len() <= text.len() && text[at..at + word.len()].iter().zip(word).all(|(a, b)| a.to_lowercase().eq(b.to_lowercase()))
}

/// Matches `parts[k..]` at `at` to the end of `text` (backtracking like the
/// plugin's regex: longer digit runs first, names in order).
fn matches(parts: &[Part], k: usize, text: &[char], at: usize, caps: &mut Vec<(Field, u32)>) -> bool {
    let Some(part) = parts.get(k) else { return at == text.len() };
    match part {
        Part::Text(word) => starts_ci(text, at, word) && matches(parts, k + 1, text, at + word.len(), caps),
        Part::Digits { min, max, field, suffix } => {
            let run = text[at..].iter().take(*max).take_while(|c| c.is_ascii_digit()).count();
            for len in (*min..=run).rev() {
                let value: u32 = text[at..at + len].iter().fold(0, |v, c| v * 10 + c.to_digit(10).unwrap_or(0));
                if let Some(f) = field {
                    caps.push((*f, value));
                }
                let next = at + len;
                if *suffix {
                    for s in ["st", "nd", "rd", "th"] {
                        let s: Vec<char> = s.chars().collect();
                        if starts_ci(text, next, &s) && matches(parts, k + 1, text, next + 2, caps) {
                            return true;
                        }
                    }
                }
                if matches(parts, k + 1, text, next, caps) {
                    return true;
                }
                if field.is_some() {
                    caps.pop();
                }
            }
            false
        }
        Part::Names { names, month, two } => {
            for (i, name) in names.iter().enumerate() {
                let word: Vec<char> = if *two { name.chars().take(2).collect() } else { name.chars().collect() };
                if !starts_ci(text, at, &word) {
                    continue;
                }
                if *month {
                    caps.push((Field::Month, i as u32 + 1));
                }
                if matches(parts, k + 1, text, at + word.len(), caps) {
                    return true;
                }
                if *month {
                    caps.pop();
                }
            }
            false
        }
    }
}

/// The day `text` names in `pattern` (all of it, any case), or `None`. A
/// pattern without a year takes `this_year`; without a month or day, the
/// first. Weekday names only have to be there; the day comes from the date.
pub fn parse(text: &str, pattern: &str, this_year: i32) -> Option<LocalDate> {
    let parts = parts(pattern);
    let text: Vec<char> = text.chars().collect();
    let mut caps = Vec::new();
    if !matches(&parts, 0, &text, 0, &mut caps) {
        return None;
    }
    let (mut year, mut month, mut day) = (this_year, 1u32, 1u32);
    for (field, v) in caps {
        match field {
            Field::Year => year = v as i32,
            Field::Year2 => year = 2000 + v as i32,
            Field::Month => month = v,
            Field::Day => day = v,
        }
    }
    // JavaScript's Date takes years below 100 as 19xx: the plugin found no day.
    if year < 100 {
        return None;
    }
    LocalDate::new(year, month, day)
}

/// A day written `YYYY-MM-DD`, exactly (what links and the picker pass).
pub fn day_from_str(s: &str) -> Option<LocalDate> {
    let b = s.as_bytes();
    let digits = |r: std::ops::Range<usize>| b[r].iter().all(u8::is_ascii_digit);
    if b.len() != 10 || b[4] != b'-' || b[7] != b'-' || !digits(0..4) || !digits(5..7) || !digits(8..10) {
        return None;
    }
    LocalDate::parse(s)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn day(s: &str) -> LocalDate {
        day_from_str(s).unwrap()
    }

    #[test]
    fn formats_days_like_the_plugin() {
        let d = Moment::day(day("2026-11-03"));
        assert_eq!(format(d, "YYYY-MM-DD/YYYY-MM-DD"), "2026-11-03/2026-11-03");
        assert_eq!(format(d, "dddd, D MMMM YYYY"), "Tuesday, 3 November 2026");
        assert_eq!(format(d, "ddd dd d E"), "Tue Tu 2 2");
        assert_eq!(format(d, "Do MMM YY, M/D"), "3rd Nov 26, 11/3");
        assert_eq!(format(Moment::day(day("2026-11-11")), "Do"), "11th");
        assert_eq!(format(Moment::day(day("2026-11-22")), "Do d E"), "22nd 0 7", "Sunday is 0 for d, 7 for E");
        assert_eq!(format(d, "[week] WW, W"), "week 45, 45");
        assert_eq!(format(d, "[YYYY] YYYY"), "YYYY 2026", "brackets are literal");
        assert_eq!(format(d, "[open YYYY"), "[open 2026", "an unclosed bracket is text");
        assert_eq!(format(d, "[unclosed"), "[unclo0e2", "…and what follows it tokens");
        assert_eq!(format(d, "Y Q x"), "Y Q x", "not tokens");
        let t = Moment { date: day("2026-11-03"), hour: 15, minute: 4, second: 9 };
        assert_eq!(format(t, "HH:mm:ss H:m:s"), "15:04:09 15:4:9");
        assert_eq!(format(t, "hh h A a"), "03 3 PM pm");
        let midnight = Moment { hour: 0, ..t };
        assert_eq!(format(midnight, "hh A"), "12 AM");
    }

    #[test]
    fn iso_weeks_cross_years() {
        assert_eq!(iso_week(day("2026-01-01")), 1);
        assert_eq!(iso_week(day("2027-01-01")), 53, "a Friday in 2026's last week");
        assert_eq!(iso_week(day("2024-12-30")), 1);
        assert_eq!(iso_week(day("2026-12-28")), 53);
    }

    #[test]
    fn parses_days_back() {
        assert_eq!(parse("2026-11-03/2026-11-03", "YYYY-MM-DD/YYYY-MM-DD", 2000), Some(day("2026-11-03")));
        assert_eq!(parse("2026-11-03", "YYYY-MM-DD/YYYY-MM-DD", 2000), None);
        assert_eq!(parse("2026-11-03/Untitled", "YYYY-MM-DD/YYYY-MM-DD", 2000), None);
        assert_eq!(parse("2026-02-30", "YYYY-MM-DD", 2000), None, "not a day");
        assert_eq!(parse("tuesday, 3 november 2026", "dddd, D MMMM YYYY", 2000), Some(day("2026-11-03")));
        assert_eq!(parse("Sunday, 3 November 2026", "dddd, D MMMM YYYY", 2000), Some(day("2026-11-03")), "the weekday isn't checked");
        assert_eq!(parse("3rd Nov 26", "Do MMM YY", 2000), Some(day("2026-11-03")));
        assert_eq!(parse("3 Nov 26", "Do MMM YY", 2000), Some(day("2026-11-03")));
        assert_eq!(parse("11-3", "M-D", 2031), Some(day("2031-11-03")), "this year");
        assert_eq!(parse("113", "MD", 2031), Some(day("2031-11-03")), "backtracks like the regex");
        assert_eq!(parse("Week 45 2026", "[week] W YYYY", 2000), Some(day("2026-01-01")));
        assert_eq!(parse("0026-01-01", "YYYY-MM-DD", 2000), None);
        // Later fields win, as in the plugin.
        assert_eq!(parse("2026-11-03/2026-11-04", "YYYY-MM-DD/YYYY-MM-DD", 2000), Some(day("2026-11-04")));
    }

    #[test]
    fn days_in_links_are_strict() {
        assert_eq!(day_from_str("2001-02-03").map(|d| d.to_string()).as_deref(), Some("2001-02-03"));
        assert_eq!(day_from_str("2001-2-03"), None);
        assert_eq!(day_from_str(" 2001-02-03"), None);
        assert_eq!(day_from_str("2001-02-30"), None);
        assert_eq!(day_from_str("tomorrow"), None);
    }
}
