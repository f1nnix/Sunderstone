//! What the Swift editor gets from NSString and Swift's `Character`, on
//! UTF-16 code units: grapheme clusters (`rangeOfComposedCharacterSequence`),
//! words (`enumerateSubstrings(.byWords)`), the Foundation whitespace sets
//! and Swift's character comparisons.
//!
//! Lone surrogates decode as U+FFFD, which is one UTF-16 unit like the
//! surrogate it stands for, so offsets survive the round trip.

use std::ops::Range;

use unicode_segmentation::UnicodeSegmentation;

pub(crate) const LF: u16 = 0x0A;
pub(crate) const CR: u16 = 0x0D;
pub(crate) const SPACE: u16 = 0x20;
pub(crate) const PIPE: u16 = 0x7C;
pub(crate) const BACKSLASH: u16 = 0x5C;
pub(crate) const LBRACKET: u16 = 0x5B;

/// UTF-16 length of a string.
#[inline]
pub(crate) fn u16len(s: &str) -> usize {
    if s.is_ascii() { s.len() } else { s.encode_utf16().count() }
}

/// UTF-16 units of a string.
pub(crate) fn utf16(s: &str) -> Vec<u16> {
    s.encode_utf16().collect()
}

/// Units → String (lone surrogates become U+FFFD, as NSString → String does).
pub(crate) fn string(u: &[u16]) -> String {
    String::from_utf16_lossy(u)
}

/// Swift compares `Character`s by canonical equivalence, so the scalars
/// whose decomposition is a single ASCII character compare equal to it
/// (GREEK QUESTION MARK is ";", GREEK VARIA is "`", KELVIN SIGN is "K").
#[inline]
pub(crate) fn equiv(c: char) -> char {
    match c {
        '\u{037E}' => ';',
        '\u{1FEF}' => '`',
        '\u{212A}' => 'K',
        _ => c,
    }
}

/// Whether a grapheme is (canonically) the ASCII character `c`.
#[inline]
pub(crate) fn grapheme_is(g: &str, c: char) -> bool {
    let mut it = g.chars();
    matches!((it.next(), it.next()), (Some(x), None) if equiv(x) == c)
}

/// `CharacterSet.whitespaces`: general category Zs and tab.
#[inline]
pub(crate) fn is_ws_set(c: char) -> bool {
    matches!(c, '\t' | ' ' | '\u{00A0}' | '\u{1680}' | '\u{2000}'..='\u{200A}' | '\u{202F}' | '\u{205F}' | '\u{3000}')
}

/// `CharacterSet.whitespacesAndNewlines`.
#[inline]
pub(crate) fn is_ws_nl_set(c: char) -> bool {
    is_ws_set(c) || matches!(c, '\n' | '\u{0B}' | '\u{0C}' | '\r' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// `s.trimmingCharacters(in: .whitespaces).isEmpty` on units.
pub(crate) fn is_blank(u: &[u16]) -> bool {
    // Every member of the set is in the BMP, so a surrogate is never blank.
    u.iter().all(|&x| char::from_u32(x as u32).is_some_and(is_ws_set))
}

/// `trimmingCharacters(in: .whitespacesAndNewlines)`.
pub(crate) fn trim_ws_nl(s: &str) -> &str {
    s.trim_matches(is_ws_nl_set)
}

/// Swift's `Character.isWhitespace`: the first scalar's White_Space.
#[inline]
pub(crate) fn first_is_whitespace(g: &str) -> bool {
    g.chars().next().is_some_and(char::is_whitespace)
}

/// Swift's `isLetter || isNumber`: the first scalar is Alphabetic or a number.
#[inline]
pub(crate) fn first_is_letter_or_number(g: &str) -> bool {
    g.chars().next().is_some_and(|c| c.is_alphabetic() || c.is_numeric())
}

/// The leading whole graphemes of `s` that satisfy `pred` (Swift's
/// `String(s.prefix { … })`).
pub(crate) fn grapheme_prefix(s: &str, mut pred: impl FnMut(&str) -> bool) -> &str {
    let mut end = 0;
    for (i, g) in s.grapheme_indices(true) {
        if !pred(g) {
            return &s[..i];
        }
        end = i + g.len();
    }
    &s[..end]
}

/// `s.hasPrefix(p)` for an ASCII `p`, as Swift compares: `p`'s characters
/// must be whole graphemes of `s` (no combining mark on the last one).
pub(crate) fn has_prefix(s: &str, p: &str) -> bool {
    if !s.starts_with(p) {
        return false;
    }
    if s.len() == p.len() {
        return true;
    }
    let mut cursor = unicode_segmentation::GraphemeCursor::new(p.len(), s.len(), true);
    cursor.is_boundary(s, 0).unwrap_or(true)
}

/// Whether a unit is ASCII and splits from its neighbours whatever they are
/// (anything but CR LF, and nothing before it that could join it).
#[inline]
fn is_ascii(u: u16) -> bool {
    u < 0x80
}

#[inline]
fn is_control(u: u16) -> bool {
    u < 0x20 || u == 0x7F
}

/// The grapheme cluster holding unit `i` (`i < u.len()`), as NSString's
/// `rangeOfComposedCharacterSequence(at:)`.
pub(crate) fn cluster_at(u: &[u16], i: usize) -> Range<usize> {
    let n = u.len();
    if i >= n {
        return n..n;
    }
    let c = u[i];
    if c == LF && i > 0 && u[i - 1] == CR {
        return i - 1..i + 1;
    }
    if c == CR && i + 1 < n && u[i + 1] == LF {
        return i..i + 2;
    }
    if is_ascii(c) {
        // An ASCII unit joins nothing after it unless that is a mark (never
        // ASCII), and nothing before it unless that is a Prepend (never
        // ASCII) or it is a control.
        let before = i == 0 || is_ascii(u[i - 1]) || is_control(c);
        let after = i + 1 == n || is_ascii(u[i + 1]) || is_control(c);
        if before && after {
            return i..i + 1;
        }
    }
    // Clusters never cross a line feed (other than CR LF, handled above):
    // segment the line holding `i`, its LF included.
    let ws = u[..i].iter().rposition(|&x| x == LF).map_or(0, |p| p + 1);
    let we = u[i..].iter().position(|&x| x == LF).map_or(n, |p| i + p + 1);
    let s = string(&u[ws..we]);
    let mut pos = ws;
    for g in s.graphemes(true) {
        let len = u16len(g);
        if i < pos + len {
            return pos..pos + len;
        }
        pos += len;
    }
    i..i + 1
}

/// Word ranges in `r` (UAX #29 words with a letter or digit), as
/// `enumerateSubstrings(in: r, options: .byWords)`: the range is segmented
/// on its own, so a word cut by its ends is cut too.
pub(crate) fn words(u: &[u16], r: Range<usize>) -> Vec<Range<usize>> {
    let r = r.start.min(u.len())..r.end.min(u.len());
    if r.start >= r.end {
        return Vec::new();
    }
    let s = string(&u[r.clone()]);
    let mut out = Vec::new();
    let mut byte = 0;
    let mut unit = r.start;
    for (b, w) in s.unicode_word_indices() {
        unit += u16len(&s[byte..b]);
        byte = b;
        out.push(unit..unit + u16len(w));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn clusters(s: &str) -> Vec<Range<usize>> {
        let u = utf16(s);
        let mut out = Vec::new();
        let mut i = 0;
        while i < u.len() {
            let r = cluster_at(&u, i);
            i = r.end;
            out.push(r);
        }
        out
    }

    #[test]
    fn clusters_follow_graphemes() {
        assert_eq!(clusters("ab"), vec![0..1, 1..2]);
        assert_eq!(clusters("a👍🏽b"), vec![0..1, 1..5, 5..6]);
        assert_eq!(clusters("e\u{301}x"), vec![0..2, 2..3]);
        assert_eq!(clusters("🇺🇦🇺🇦"), vec![0..4, 4..8]);
        assert_eq!(clusters("a\r\nb"), vec![0..1, 1..3, 3..4]);
        assert_eq!(cluster_at(&utf16("a\r\nb"), 2), 1..3);
        // A lone surrogate is a cluster of its own.
        assert_eq!(cluster_at(&[0x61, 0xD800, 0x62], 1), 1..2);
    }

    #[test]
    fn words_have_letters_or_digits() {
        let u = utf16("one, two 3 — ок");
        assert_eq!(words(&u, 0..u.len()), vec![0..3, 5..8, 9..10, 13..15]);
        assert_eq!(words(&u, 1..6), vec![1..3, 5..6]);
    }
}
