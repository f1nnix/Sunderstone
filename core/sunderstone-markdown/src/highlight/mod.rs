//! Per-line syntax highlighter for fenced code blocks (Swift
//! `SunderstoneHighlight`: `Highlight.swift`, `HighlightCode.swift`,
//! `HighlightLanguages.swift`, `HighlightFormats.swift`).
//!
//! Hand-written tokenizers: a table-driven engine for C-like and scripting
//! languages plus small dedicated scanners for data/markup formats. Tokens
//! are sorted, non-overlapping ranges of UTF-16 code units into the line,
//! so they map 1:1 onto `NSString` ranges. [`HighlightState`] carries block
//! comments, multi-line strings and open HTML tags across lines.

mod code;
mod formats;
mod languages;

use std::ops::Range;

use languages::{Lang, language};

/// What a highlighted token is; the editor maps each kind to a colour.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum TokenKind {
    Keyword,
    String,
    Comment,
    Number,
    Type,
    Function,
    Constant,
    Attribute,
    Operator,
    Punctuation,
    Property,
    Tag,
}

impl TokenKind {
    /// Every kind.
    pub const ALL: [TokenKind; 12] = [
        TokenKind::Keyword,
        TokenKind::String,
        TokenKind::Comment,
        TokenKind::Number,
        TokenKind::Type,
        TokenKind::Function,
        TokenKind::Constant,
        TokenKind::Attribute,
        TokenKind::Operator,
        TokenKind::Punctuation,
        TokenKind::Property,
        TokenKind::Tag,
    ];
}

/// One token of a highlighted line.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct HighlightToken {
    /// UTF-16 code-unit offsets relative to the start of the line (not the
    /// document): add the line's location to get an `NSString` range in the
    /// text storage.
    pub range: Range<usize>,
    pub kind: TokenKind,
}

/// Carries multi-line state (block comments, multi-line strings, open HTML
/// tags) from one line of a code block to the next.
///
/// Start every code block with `HighlightState::default()` and pass the
/// same value to each of its lines in order. The default value means
/// "nothing open".
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct HighlightState {
    /// Low byte: mode; upper bits: mode argument (comment depth, quote char).
    inner: u32,
}

impl HighlightState {
    /// The state as one number, e.g. to store per line across the FFI.
    pub fn to_raw(self) -> u32 {
        self.inner
    }

    /// A state stored with [`to_raw`](Self::to_raw).
    pub fn from_raw(raw: u32) -> Self {
        HighlightState { inner: raw }
    }

    #[inline]
    fn mode(self) -> u32 {
        self.inner & 0xff
    }

    #[inline]
    fn arg(self) -> u32 {
        self.inner >> 8
    }

    #[inline]
    fn set(&mut self, mode: u32, arg: u32) {
        self.inner = mode | (arg.min(0x00ff_ffff) << 8);
    }

    #[inline]
    fn clear(&mut self) {
        self.inner = mode::NORMAL;
    }
}

/// Tokenize one line of code.
///
/// * `line`: the line's text, without its line break.
/// * `lang`: the fence's info string (`rust`, `py`, `json`, …), matched
///   case-insensitively; unknown or empty names get a generic highlighter.
/// * `state`: multi-line state from the previous line of the same block;
///   updated for the next one.
///
/// Returns sorted, non-overlapping, non-empty tokens whose ranges are
/// UTF-16 offsets into `line`.
pub fn highlight_line(line: &str, lang: &str, state: &mut HighlightState) -> Vec<HighlightToken> {
    let units: Vec<u16> = line.encode_utf16().collect();
    highlight_line_utf16(&units, lang, state)
}

/// Tokenize one line of code given as UTF-16 code units (for example the
/// characters of an `NSString` line range). Ranges are offsets into `line`.
/// Lone surrogates are tolerated and treated as non-letters.
pub fn highlight_line_utf16(line: &[u16], lang: &str, state: &mut HighlightState) -> Vec<HighlightToken> {
    let mut out = Vec::with_capacity(line.len().min(16));
    match language(lang) {
        Lang::Code(spec) => code::code(spec, line, state, &mut out),
        Lang::Json => formats::json(line, &mut out),
        Lang::Yaml => formats::yaml(line, &mut out),
        Lang::Toml => formats::toml(line, state, &mut out),
        Lang::Markup => formats::markup(line, state, &mut out),
        Lang::Css { scss } => formats::css(line, scss, state, &mut out),
        Lang::Markdown => formats::markdown(line, &mut out),
        Lang::Diff => formats::diff(line, &mut out),
    }
    out
}

// ----- state modes ------------------------------------------------------------

mod mode {
    pub(super) const NORMAL: u32 = 0;
    pub(super) const BLOCK_COMMENT: u32 = 1;
    pub(super) const TRIPLE: u32 = 2;
    pub(super) const BACKTICK: u32 = 3;
    pub(super) const DQ: u32 = 4;
    pub(super) const HTML_COMMENT: u32 = 5;
    pub(super) const HTML_TAG: u32 = 6;
}

// ----- shared scanning helpers ------------------------------------------------

/// ASCII code units the scanners compare against.
mod ch {
    pub(crate) const TAB: u16 = 0x09;
    pub(crate) const CR: u16 = 0x0D;
    pub(crate) const SPACE: u16 = 0x20;
    pub(crate) const BANG: u16 = 0x21; // !
    pub(crate) const DQUOTE: u16 = 0x22; // "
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
    pub(crate) const MINUS: u16 = 0x2D; // -
    pub(crate) const DOT: u16 = 0x2E; // .
    pub(crate) const SLASH: u16 = 0x2F; // /
    pub(crate) const ZERO: u16 = 0x30; // 0
    pub(crate) const COLON: u16 = 0x3A; // :
    pub(crate) const SEMICOLON: u16 = 0x3B; // ;
    pub(crate) const LT: u16 = 0x3C; // <
    pub(crate) const EQ: u16 = 0x3D; // =
    pub(crate) const GT: u16 = 0x3E; // >
    pub(crate) const QUESTION: u16 = 0x3F; // ?
    pub(crate) const AT: u16 = 0x40; // @
    pub(crate) const UPPER_B: u16 = 0x42; // B
    pub(crate) const UPPER_E: u16 = 0x45; // E
    pub(crate) const UPPER_O: u16 = 0x4F; // O
    pub(crate) const UPPER_X: u16 = 0x58; // X
    pub(crate) const LBRACKET: u16 = 0x5B; // [
    pub(crate) const BACKSLASH: u16 = 0x5C; // \
    pub(crate) const RBRACKET: u16 = 0x5D; // ]
    pub(crate) const CARET: u16 = 0x5E; // ^
    pub(crate) const UNDERSCORE: u16 = 0x5F; // _
    pub(crate) const BACKTICK: u16 = 0x60; // `
    pub(crate) const LOWER_A: u16 = 0x61; // a
    pub(crate) const LOWER_B: u16 = 0x62; // b
    pub(crate) const LOWER_E: u16 = 0x65; // e
    pub(crate) const LOWER_O: u16 = 0x6F; // o
    pub(crate) const LOWER_X: u16 = 0x78; // x
    pub(crate) const LBRACE: u16 = 0x7B; // {
    pub(crate) const PIPE: u16 = 0x7C; // |
    pub(crate) const RBRACE: u16 = 0x7D; // }
    pub(crate) const TILDE: u16 = 0x7E; // ~
}

/// UTF-16 code units of a string (patterns and table words).
fn units(s: &str) -> Vec<u16> {
    s.encode_utf16().collect()
}

/// Space, tab or `\r`.
#[inline(always)]
fn is_ws(c: u16) -> bool {
    c == ch::SPACE || c == ch::TAB || c == ch::CR
}

#[inline(always)]
fn is_digit(c: u16) -> bool {
    c.wrapping_sub(0x30) < 10
}

#[inline(always)]
fn is_alpha(c: u16) -> bool {
    (c | 0x20).wrapping_sub(0x61) < 26
}

#[inline(always)]
fn is_alnum(c: u16) -> bool {
    is_alpha(c) || is_digit(c)
}

#[inline(always)]
fn is_hex_digit(c: u16) -> bool {
    is_digit(c) || (c | 0x20).wrapping_sub(0x61) < 6
}

fn skip_ws(b: &[u16], from: usize) -> usize {
    let mut i = from;
    while i < b.len() && is_ws(b[i]) {
        i += 1;
    }
    i
}

#[inline(always)]
fn is_lead(c: u16) -> bool {
    c & 0xFC00 == 0xD800
}

#[inline(always)]
fn is_trail(c: u16) -> bool {
    c & 0xFC00 == 0xDC00
}

/// Advance one character (one scalar: a surrogate pair counts as one) from
/// `i`.
#[inline(always)]
fn next_char(b: &[u16], i: usize) -> usize {
    if is_lead(b[i]) && i + 1 < b.len() && is_trail(b[i + 1]) { i + 2 } else { i + 1 }
}

/// The scalar starting at `i` and its width in code units. A lone surrogate
/// decodes as U+FFFD.
#[inline(always)]
fn scalar(b: &[u16], i: usize) -> (char, usize) {
    let c = b[i];
    if let Some(s) = char::from_u32(c as u32) {
        return (s, 1);
    }
    if is_lead(c) && i + 1 < b.len() && is_trail(b[i + 1]) {
        let v = 0x10000 + (((c as u32) - 0xD800) << 10) + ((b[i + 1] as u32) - 0xDC00);
        return (char::from_u32(v).unwrap_or('\u{FFFD}'), 2);
    }
    ('\u{FFFD}', 1)
}

#[inline(always)]
fn push(out: &mut Vec<HighlightToken>, start: usize, end: usize, kind: TokenKind) {
    if start < end {
        out.push(HighlightToken { range: start..end, kind });
    }
}

#[inline(always)]
fn at2(b: &[u16], i: usize, c0: u16, c1: u16) -> bool {
    i + 1 < b.len() && b[i] == c0 && b[i + 1] == c1
}

#[inline(always)]
fn at3(b: &[u16], i: usize, c0: u16, c1: u16, c2: u16) -> bool {
    i + 2 < b.len() && b[i] == c0 && b[i + 1] == c1 && b[i + 2] == c2
}

fn starts(b: &[u16], i: usize, pat: &[u16]) -> bool {
    i + pat.len() <= b.len() && &b[i..i + pat.len()] == pat
}

/// End of a quoted string starting after the opening quote, honouring `\`.
fn find_quote(b: &[u16], from: usize, q: u16) -> Option<usize> {
    let mut i = from;
    while i < b.len() {
        if b[i] == ch::BACKSLASH {
            i += 2;
            continue;
        }
        if b[i] == q {
            return Some(i + 1);
        }
        i += 1;
    }
    None
}

/// End of a `"""`-style string (after the closing triple), honouring `\`.
fn find_triple(b: &[u16], from: usize, q: u16) -> Option<usize> {
    let mut i = from;
    while i < b.len() {
        if b[i] == ch::BACKSLASH {
            i += 2;
            continue;
        }
        if b[i] == q && at3(b, i, q, q, q) {
            return Some(i + 3);
        }
        i += 1;
    }
    None
}

/// First occurrence of `pat` at or after `from`.
fn find_str(b: &[u16], from: usize, pat: &[u16]) -> Option<usize> {
    if from >= b.len() || pat.is_empty() {
        return None;
    }
    let first = pat[0];
    let mut i = from;
    while i + pat.len() <= b.len() {
        if b[i] == first && starts(b, i, pat) {
            return Some(i);
        }
        i += 1;
    }
    None
}

/// First index of `c` in `from..to`.
#[inline(always)]
fn position(b: &[u16], from: usize, to: usize, c: u16) -> Option<usize> {
    (from..to.min(b.len())).find(|&i| b[i] == c)
}

/// Skip code units matching `f` or `_`.
#[inline(always)]
fn skip_while(b: &[u16], from: usize, f: fn(u16) -> bool) -> usize {
    let mut k = from;
    while k < b.len() && (f(b[k]) || b[k] == ch::UNDERSCORE) {
        k += 1;
    }
    k
}

#[inline(always)]
fn is_radix_prefix(c: u16) -> bool {
    matches!(c, ch::LOWER_X | ch::UPPER_X | ch::LOWER_B | ch::UPPER_B | ch::LOWER_O | ch::UPPER_O)
}

fn number_end(b: &[u16], i: usize) -> usize {
    let n = b.len();
    let mut k = i;
    if b[k] == ch::ZERO && k + 1 < n && is_radix_prefix(b[k + 1]) {
        k = skip_while(b, k + 2, is_hex_digit);
    } else {
        if b[k] == ch::DOT {
            k += 1;
        }
        k = skip_while(b, k, is_digit);
        if k + 1 < n && b[k] == ch::DOT && is_digit(b[k + 1]) {
            k = skip_while(b, k + 1, is_digit);
        }
        if k < n && (b[k] == ch::LOWER_E || b[k] == ch::UPPER_E) {
            let mut m = k + 1;
            if m < n && (b[m] == ch::PLUS || b[m] == ch::MINUS) {
                m += 1;
            }
            if m < n && is_digit(b[m]) {
                k = skip_while(b, m, is_digit);
            }
        }
    }
    while k < n && (is_alnum(b[k]) || b[k] == ch::UNDERSCORE) {
        k += 1;
    }
    k
}

fn is_ident_start(b: &[u16], i: usize, dollar: bool) -> bool {
    let c = b[i];
    if c < 0x80 {
        return is_alpha(c) || c == ch::UNDERSCORE || (dollar && c == ch::DOLLAR);
    }
    scalar(b, i).0.is_alphabetic()
}

fn ident_end(b: &[u16], i: usize, dollar: bool, dash: bool) -> usize {
    let mut k = i;
    while k < b.len() {
        let c = b[k];
        if c < 0x80 {
            if is_alnum(c) || c == ch::UNDERSCORE || (dollar && c == ch::DOLLAR) || (dash && c == ch::MINUS && k > i) {
                k += 1;
            } else {
                break;
            }
        } else {
            let (s, w) = scalar(b, k);
            if s.is_alphanumeric() {
                k += w;
            } else {
                break;
            }
        }
    }
    k
}

#[inline(always)]
fn is_operator(c: u16) -> bool {
    matches!(
        c,
        ch::PLUS
            | ch::MINUS
            | ch::STAR
            | ch::SLASH
            | ch::PERCENT
            | ch::EQ
            | ch::LT
            | ch::GT
            | ch::BANG
            | ch::AMP
            | ch::PIPE
            | ch::CARET
            | ch::TILDE
            | ch::QUESTION
            | ch::COLON
    )
}

#[inline(always)]
fn is_punctuation(c: u16) -> bool {
    matches!(
        c,
        ch::LPAREN | ch::RPAREN | ch::LBRACE | ch::RBRACE | ch::LBRACKET | ch::RBRACKET | ch::SEMICOLON | ch::COMMA | ch::DOT
    )
}

/// `char::is_whitespace` for one code unit; every White_Space scalar is in
/// the BMP.
#[inline(always)]
fn is_unicode_ws(c: u16) -> bool {
    if c < 0x80 {
        return c == ch::SPACE || (0x09..=0x0D).contains(&c);
    }
    char::from_u32(c as u32).is_some_and(char::is_whitespace)
}

/// `to` moved back over trailing Unicode whitespace (`str::trim_end`).
fn trim_end(b: &[u16], from: usize, to: usize) -> usize {
    let mut e = to;
    while e > from && is_unicode_ws(b[e - 1]) {
        e -= 1;
    }
    e
}

/// `from` moved past leading Unicode whitespace (`str::trim_start`).
fn trim_start(b: &[u16], from: usize, to: usize) -> usize {
    let mut s = from;
    while s < to && is_unicode_ws(b[s]) {
        s += 1;
    }
    s
}

/// An ASCII word of up to 16 characters packed into integers, so keyword
/// lookups compare two words instead of building a `String` per identifier.
#[derive(Clone, Copy, Default, PartialEq, Eq)]
struct WordKey {
    lo: u64,
    hi: u64,
    /// 0 only for the empty slots of a `WordTable`.
    count: u8,
}

const MAX_WORD: usize = 16;

impl WordKey {
    /// The word `b[start..end]`, ASCII-lowercased if `lower`; `None` when
    /// it is empty, longer than 16 or not ASCII (no keyword is any of
    /// these).
    #[inline(always)]
    fn new(b: &[u16], start: usize, end: usize, lower: bool) -> Option<WordKey> {
        if end <= start || end - start > MAX_WORD || end > b.len() {
            return None;
        }
        let mut key = WordKey { lo: 0, hi: 0, count: (end - start) as u8 };
        for (k, &unit) in b[start..end].iter().enumerate() {
            let mut c = unit;
            if c >= 0x80 {
                return None;
            }
            if lower && c.wrapping_sub(0x41) < 26 {
                c |= 0x20;
            }
            if k < 8 {
                key.lo |= (c as u64) << (8 * k);
            } else {
                key.hi |= (c as u64) << (8 * (k - 8));
            }
        }
        Some(key)
    }

    /// A table word (`None` for words a scanned identifier could never
    /// match).
    fn word(w: &str, lower: bool) -> Option<WordKey> {
        let u = units(w);
        WordKey::new(&u, 0, u.len(), lower)
    }

    #[inline(always)]
    fn hash(self) -> usize {
        let h = self.lo.wrapping_mul(0x9E37_79B9_7F4A_7C15) ^ self.hi.wrapping_mul(0xC2B2_AE3D_27D4_EB4F) ^ self.count as u64;
        (h ^ (h >> 29)) as usize
    }
}

/// A fixed set of words: open addressing with linear probing, at most half
/// full, so a lookup is a multiply and one or two compares.
struct WordTable {
    slots: Vec<WordKey>,
    mask: usize,
}

impl WordTable {
    fn new(words: &[&str], lower: bool) -> WordTable {
        let mut size = 4;
        while size < words.len() * 2 {
            size *= 2;
        }
        let mut slots = vec![WordKey::default(); size];
        for w in words {
            let Some(key) = WordKey::word(w, lower) else {
                debug_assert!(false, "keyword {w} is not ASCII or longer than {MAX_WORD}");
                continue;
            };
            let mut i = key.hash() & (size - 1);
            while slots[i].count != 0 && slots[i] != key {
                i = (i + 1) & (size - 1);
            }
            slots[i] = key;
        }
        WordTable { slots, mask: size - 1 }
    }

    #[inline(always)]
    fn contains(&self, key: WordKey) -> bool {
        let mut i = key.hash() & self.mask;
        loop {
            let e = self.slots[i];
            if e == key {
                return true;
            }
            if e.count == 0 {
                return false;
            }
            i = (i + 1) & self.mask;
        }
    }
}

/// A set of ASCII code units as a 128-bit mask.
#[derive(Clone, Copy)]
struct AsciiSet {
    lo: u64,
    hi: u64,
}

impl AsciiSet {
    fn new(chars: &str) -> AsciiSet {
        let mut set = AsciiSet { lo: 0, hi: 0 };
        for c in chars.bytes().filter(u8::is_ascii) {
            if c < 64 {
                set.lo |= 1 << c;
            } else {
                set.hi |= 1 << (c - 64);
            }
        }
        set
    }

    #[inline(always)]
    fn contains(self, c: u16) -> bool {
        if c < 64 {
            return (self.lo >> c) & 1 != 0;
        }
        if c < 128 {
            return (self.hi >> (c - 64)) & 1 != 0;
        }
        false
    }
}

/// A one- or two-unit ASCII pattern (`//`, `#`, `--`, `/*`, `*/`).
#[derive(Clone, Copy)]
struct ShortPattern {
    c0: u16,
    /// 0 for a one-unit pattern.
    c1: u16,
}

impl ShortPattern {
    fn new(s: &str) -> ShortPattern {
        let u = units(s);
        debug_assert!(u.len() == 1 || u.len() == 2, "ShortPattern takes one or two units");
        ShortPattern { c0: u.first().copied().unwrap_or(0xFFFF), c1: u.get(1).copied().unwrap_or(0) }
    }

    #[inline(always)]
    fn count(self) -> usize {
        if self.c1 == 0 { 1 } else { 2 }
    }

    #[inline(always)]
    fn matches(self, b: &[u16], i: usize) -> bool {
        b[i] == self.c0 && (self.c1 == 0 || (i + 1 < b.len() && b[i + 1] == self.c1))
    }
}
