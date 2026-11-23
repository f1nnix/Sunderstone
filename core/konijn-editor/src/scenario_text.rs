//! Scenario text: a note with its selection marked (`a|b`, `a‸b` where "|"
//! is a table pipe, `«ab»`), as editor scenarios write it on every platform
//! (Swift `ScenarioText.swift`).

use unicode_segmentation::UnicodeSegmentation;

use crate::text::Selection;
use crate::unicode::{self, u16len};

/// `a|b` / `«ab»` → text and selection (UTF-16, anchor at the lower end).
/// `\n` and `\t` written as two characters become a newline and a tab.
pub fn unmark(s: &str) -> (String, Selection) {
    let raw = s.replace("\\n", "\n").replace("\\t", "\t");
    // Tables use "‸" for the caret, since "|" is their pipe.
    let caret = if raw.contains('‸') { "‸" } else { "|" };
    let mut out = String::with_capacity(raw.len());
    let mut n = 0;
    let (mut a, mut b) = (None, None);
    for g in raw.graphemes(true) {
        if g == caret {
            a = Some(n);
            b = a;
        } else if g == "«" {
            a = Some(n);
        } else if g == "»" {
            b = Some(n);
        } else {
            out.push_str(g);
            n += u16len(g);
        }
    }
    let x = a.unwrap_or(n);
    let y = b.unwrap_or(x);
    (out, Selection::new(x.min(y), x.max(y)))
}

/// The text with the selection marked like [`unmark`] reads it.
pub fn mark(text: &str, selection: Selection, caret: &str) -> String {
    let mut u = unicode::utf16(text);
    let r = selection.range();
    let (lo, hi) = (r.start.min(u.len()), r.end.min(u.len()));
    if lo == hi {
        u.splice(lo..lo, caret.encode_utf16());
    } else {
        u.splice(hi..hi, "»".encode_utf16());
        u.splice(lo..lo, "«".encode_utf16());
    }
    unicode::string(&u)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn marks_round_trip() {
        assert_eq!(unmark("a|b"), ("ab".into(), Selection::caret(1)));
        assert_eq!(unmark("«ab»\\nc"), ("ab\nc".into(), Selection::new(0, 2)));
        assert_eq!(unmark("| a‸ |"), ("| a |".into(), Selection::caret(3)));
        assert_eq!(unmark("👍|"), ("👍".into(), Selection::caret(2)));
        assert_eq!(mark("ab", Selection::caret(1), "|"), "a|b");
        assert_eq!(mark("ab", Selection::new(2, 0), "|"), "«ab»");
    }
}
