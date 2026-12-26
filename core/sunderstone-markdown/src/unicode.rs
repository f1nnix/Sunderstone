//! UTF-16 scanning helpers shared by the parsers (Swift `Unicode.swift`).
//!
//! Everything works on UTF-16 code units. Only ASCII is compared unit by
//! unit; where `char` semantics are needed (whitespace, letters,
//! punctuation) a whole Unicode scalar is decoded, so surrogate pairs (emoji,
//! rare CJK) are never split. A lone surrogate decodes as U+FFFD.

use std::ops::Range;

// ----- ASCII code units -------------------------------------------------------

pub(crate) const TAB: u16 = 0x09;
pub(crate) const LF: u16 = 0x0A;
pub(crate) const CR: u16 = 0x0D;
pub(crate) const SPACE: u16 = 0x20;
pub(crate) const BANG: u16 = 0x21; // !
pub(crate) const QUOTE: u16 = 0x22; // "
pub(crate) const HASH: u16 = 0x23; // #
pub(crate) const DOLLAR: u16 = 0x24; // $
pub(crate) const PERCENT: u16 = 0x25; // %
pub(crate) const AMP: u16 = 0x26; // &
pub(crate) const APOS: u16 = 0x27; // '
pub(crate) const LPAREN: u16 = 0x28; // (
pub(crate) const RPAREN: u16 = 0x29; // )
pub(crate) const STAR: u16 = 0x2A; // *
pub(crate) const PLUS: u16 = 0x2B; // +
pub(crate) const COMMA: u16 = 0x2C; // ,
pub(crate) const DASH: u16 = 0x2D; // -
pub(crate) const DOT: u16 = 0x2E; // .
pub(crate) const SLASH: u16 = 0x2F; // /
pub(crate) const ZERO: u16 = 0x30;
pub(crate) const NINE: u16 = 0x39;
pub(crate) const COLON: u16 = 0x3A; // :
pub(crate) const SEMICOLON: u16 = 0x3B; // ;
pub(crate) const LT: u16 = 0x3C; // <
pub(crate) const EQ: u16 = 0x3D; // =
pub(crate) const GT: u16 = 0x3E; // >
pub(crate) const QUESTION: u16 = 0x3F; // ?
pub(crate) const AT: u16 = 0x40; // @
pub(crate) const LBRACKET: u16 = 0x5B; // [
pub(crate) const BACKSLASH: u16 = 0x5C; // \
pub(crate) const RBRACKET: u16 = 0x5D; // ]
pub(crate) const CARET: u16 = 0x5E; // ^
pub(crate) const UNDERSCORE: u16 = 0x5F; // _
pub(crate) const BACKTICK: u16 = 0x60; // `
pub(crate) const LBRACE: u16 = 0x7B; // {
pub(crate) const PIPE: u16 = 0x7C; // |
pub(crate) const RBRACE: u16 = 0x7D; // }
pub(crate) const TILDE: u16 = 0x7E; // ~
pub(crate) const LOWER_H: u16 = 0x68; // h
pub(crate) const LOWER_S: u16 = 0x73; // s
pub(crate) const LOWER_X: u16 = 0x78; // x
/// Emoji variation selector.
pub(crate) const VS16: u16 = 0xFE0F;

/// `' '` or `'\t'`.
#[inline(always)]
pub(crate) fn is_ws(c: u16) -> bool {
    c == SPACE || c == TAB
}

#[inline(always)]
pub(crate) fn is_ascii_digit(c: u16) -> bool {
    (ZERO..=NINE).contains(&c)
}

#[inline(always)]
pub(crate) fn is_ascii_alpha(c: u16) -> bool {
    (0x41..=0x5A).contains(&c) || (0x61..=0x7A).contains(&c)
}

#[inline(always)]
pub(crate) fn is_ascii_alnum(c: u16) -> bool {
    is_ascii_digit(c) || is_ascii_alpha(c)
}

/// `u8::is_ascii_punctuation`.
#[inline(always)]
pub(crate) fn is_ascii_punct(c: u16) -> bool {
    (0x21..=0x2F).contains(&c) || (0x3A..=0x40).contains(&c) || (0x5B..=0x60).contains(&c) || (0x7B..=0x7E).contains(&c)
}

/// `u8::is_ascii_whitespace`: space, `\t`, `\n`, form feed, `\r`.
#[inline(always)]
pub(crate) fn is_ascii_whitespace(c: u16) -> bool {
    c == SPACE || c == TAB || c == LF || c == 0x0C || c == CR
}

#[inline(always)]
pub(crate) fn is_high_surrogate(c: u16) -> bool {
    c & 0xFC00 == 0xD800
}

#[inline(always)]
pub(crate) fn is_low_surrogate(c: u16) -> bool {
    c & 0xFC00 == 0xDC00
}

/// ASCII lowercase of one unit.
#[inline(always)]
pub(crate) fn ascii_lower(c: u16) -> u16 {
    if (0x41..=0x5A).contains(&c) { c + 0x20 } else { c }
}

// ----- scalars ------------------------------------------------------------------

/// The scalar starting at `i` (`i < end`) and its length in code units.
/// A lone surrogate decodes as U+FFFD with length 1.
#[inline(always)]
pub(crate) fn scalar_at(p: &[u16], i: usize, end: usize) -> (u32, usize) {
    let u = p[i];
    if u & 0xF800 != 0xD800 {
        return (u as u32, 1);
    }
    if is_high_surrogate(u) && i + 1 < end && is_low_surrogate(p[i + 1]) {
        return (0x10000 + (((u as u32) - 0xD800) << 10) + ((p[i + 1] as u32) - 0xDC00), 2);
    }
    (0xFFFD, 1)
}

/// The scalar ending at `i` (`i > start`) and its length in code units.
#[inline(always)]
pub(crate) fn scalar_before(p: &[u16], i: usize, start: usize) -> (u32, usize) {
    let u = p[i - 1];
    if u & 0xF800 != 0xD800 {
        return (u as u32, 1);
    }
    if is_low_surrogate(u) && i >= start + 2 && is_high_surrogate(p[i - 2]) {
        return (0x10000 + (((p[i - 2] as u32) - 0xD800) << 10) + ((u as u32) - 0xDC00), 2);
    }
    (0xFFFD, 1)
}

/// `char::from_u32`, U+FFFD for anything that is not a scalar.
#[inline(always)]
pub(crate) fn to_char(c: u32) -> char {
    char::from_u32(c).unwrap_or('\u{FFFD}')
}

/// `char::is_whitespace`: the Unicode `White_Space` property.
#[inline(always)]
pub(crate) fn is_whitespace(c: u32) -> bool {
    matches!(
        c,
        0x09..=0x0D | 0x20 | 0x85 | 0xA0 | 0x1680 | 0x2000..=0x200A | 0x2028 | 0x2029 | 0x202F | 0x205F | 0x3000
    )
}

/// `char::is_alphanumeric`: `Alphabetic` or a number (`Nd`, `Nl`, `No`).
#[inline]
pub(crate) fn is_alphanumeric(c: u32) -> bool {
    if c < 0x80 {
        return is_ascii_alnum(c as u16);
    }
    char::from_u32(c).is_some_and(char::is_alphanumeric)
}

/// `char::is_ascii_digit`.
#[inline(always)]
pub(crate) fn is_ascii_digit_scalar(c: u32) -> bool {
    (0x30..=0x39).contains(&c)
}

/// Unicode 16 `Nd` (decimal digit) ranges outside ASCII.
const DECIMAL_DIGITS: [(u32, u32); 70] = [
    (0x660, 0x669), (0x6F0, 0x6F9), (0x7C0, 0x7C9), (0x966, 0x96F), (0x9E6, 0x9EF), (0xA66, 0xA6F),
    (0xAE6, 0xAEF), (0xB66, 0xB6F), (0xBE6, 0xBEF), (0xC66, 0xC6F), (0xCE6, 0xCEF), (0xD66, 0xD6F),
    (0xDE6, 0xDEF), (0xE50, 0xE59), (0xED0, 0xED9), (0xF20, 0xF29), (0x1040, 0x1049), (0x1090, 0x1099),
    (0x17E0, 0x17E9), (0x1810, 0x1819), (0x1946, 0x194F), (0x19D0, 0x19D9), (0x1A80, 0x1A89),
    (0x1A90, 0x1A99), (0x1B50, 0x1B59), (0x1BB0, 0x1BB9), (0x1C40, 0x1C49), (0x1C50, 0x1C59),
    (0xA620, 0xA629), (0xA8D0, 0xA8D9), (0xA900, 0xA909), (0xA9D0, 0xA9D9), (0xA9F0, 0xA9F9),
    (0xAA50, 0xAA59), (0xABF0, 0xABF9), (0xFF10, 0xFF19), (0x104A0, 0x104A9), (0x10D30, 0x10D39),
    (0x10D40, 0x10D49), (0x11066, 0x1106F), (0x110F0, 0x110F9), (0x11136, 0x1113F), (0x111D0, 0x111D9),
    (0x112F0, 0x112F9), (0x11450, 0x11459), (0x114D0, 0x114D9), (0x11650, 0x11659), (0x116C0, 0x116C9),
    (0x116D0, 0x116E3), (0x11730, 0x11739), (0x118E0, 0x118E9), (0x11950, 0x11959), (0x11BF0, 0x11BF9),
    (0x11C50, 0x11C59), (0x11D50, 0x11D59), (0x11DA0, 0x11DA9), (0x11F50, 0x11F59), (0x16130, 0x16139),
    (0x16A60, 0x16A69), (0x16AC0, 0x16AC9), (0x16B50, 0x16B59), (0x16D70, 0x16D79), (0x1CCF0, 0x1CCF9),
    (0x1D7CE, 0x1D7FF), (0x1E140, 0x1E149), (0x1E2F0, 0x1E2F9), (0x1E4F0, 0x1E4F9), (0x1E5F1, 0x1E5FA),
    (0x1E950, 0x1E959), (0x1FBF0, 0x1FBF9),
];

/// `\d` in the `regex` crate: a Unicode decimal digit (`Nd`).
pub(crate) fn is_decimal_digit(c: u32) -> bool {
    if c < 0x80 {
        return is_ascii_digit_scalar(c);
    }
    let i = DECIMAL_DIGITS.partition_point(|&(_, hi)| hi < c);
    i < DECIMAL_DIGITS.len() && DECIMAL_DIGITS[i].0 <= c
}

// ----- strings ------------------------------------------------------------------

/// A `String` from `p[from..to]` (lone surrogates become U+FFFD).
#[inline]
pub(crate) fn string(p: &[u16], from: usize, to: usize) -> String {
    String::from_utf16_lossy(&p[from..to])
}

/// The UTF-16 code units of `s`.
#[inline]
pub(crate) fn utf16(s: &str) -> Vec<u16> {
    s.encode_utf16().collect()
}

/// Start of `p[s..e]` with leading Unicode whitespace removed (`trim_start`).
pub(crate) fn trim_start(p: &[u16], s: usize, e: usize) -> usize {
    let mut i = s;
    while i < e {
        let (c, l) = scalar_at(p, i, e);
        if !is_whitespace(c) {
            break;
        }
        i += l;
    }
    i
}

/// End of `p[s..e]` with trailing Unicode whitespace removed (`trim_end`).
pub(crate) fn trim_end(p: &[u16], s: usize, e: usize) -> usize {
    let mut i = e;
    while i > s {
        let (c, l) = scalar_before(p, i, s);
        if !is_whitespace(c) {
            break;
        }
        i -= l;
    }
    i
}

/// `p[s..e]` trimmed on both sides (`str::trim`).
pub(crate) fn trim(p: &[u16], s: usize, e: usize) -> Range<usize> {
    let a = trim_start(p, s, e);
    a..trim_end(p, a, e)
}

/// `str::split_whitespace().collect::<Vec<_>>().join(" ")` on code units.
pub(crate) fn collapse_whitespace(u: &[u16]) -> Vec<u16> {
    let mut out = Vec::with_capacity(u.len());
    let n = u.len();
    let mut i = 0;
    let mut pending = false;
    while i < n {
        let (c, l) = scalar_at(u, i, n);
        if is_whitespace(c) {
            pending = !out.is_empty();
        } else {
            if pending {
                out.push(SPACE);
                pending = false;
            }
            out.extend_from_slice(&u[i..i + l]);
        }
        i += l;
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decimal_digits_table() {
        assert!(is_decimal_digit('7' as u32));
        assert!(is_decimal_digit('٣' as u32));
        assert!(is_decimal_digit(0x1D7CE));
        assert!(is_decimal_digit(0x1FBF9));
        assert!(!is_decimal_digit('²' as u32));
        assert!(!is_decimal_digit('a' as u32));
        assert!(!is_decimal_digit(0x65F));
        assert!(!is_decimal_digit(0x1FBFA));
        for w in DECIMAL_DIGITS.windows(2) {
            assert!(w[0].1 < w[1].0);
        }
    }

    #[test]
    fn whitespace_matches_std() {
        for c in 0..0x3100u32 {
            if let Some(ch) = char::from_u32(c) {
                assert_eq!(is_whitespace(c), ch.is_whitespace(), "{c:#x}");
            }
        }
    }
}
