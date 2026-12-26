//! Shared helpers of `HighlightTests.swift` and `FuzzTests.swift`.

#![allow(dead_code)]

use std::ops::Range;

use sunderstone_markdown::{HighlightState, HighlightToken, TokenKind, highlight_line};

pub fn u16s(s: &str) -> Vec<u16> {
    s.encode_utf16().collect()
}

/// A token as text, for readable expectations.
#[derive(Clone, Debug, PartialEq)]
pub struct Tok {
    pub text: String,
    pub kind: TokenKind,
}

pub fn t(text: &str, kind: TokenKind) -> Tok {
    Tok { text: text.into(), kind }
}

/// Why `tokens` are not sorted, non-overlapping, non-empty ranges inside
/// `units` that keep surrogate pairs whole; `None` if they are fine.
pub fn token_problem(units: &[u16], tokens: &[HighlightToken]) -> Option<String> {
    let lead = |c: u16| c & 0xFC00 == 0xD800;
    let trail = |c: u16| c & 0xFC00 == 0xDC00;
    let mut last = 0;
    for tk in tokens {
        let r = &tk.range;
        if r.start >= r.end {
            return Some(format!("empty token {r:?}"));
        }
        if r.start < last {
            return Some(format!("overlap/unsorted {r:?}"));
        }
        if r.end > units.len() {
            return Some(format!("{r:?} past the end ({})", units.len()));
        }
        for e in [r.start, r.end] {
            if e > 0 && e < units.len() && lead(units[e - 1]) && trail(units[e]) {
                return Some(format!("{r:?} splits a surrogate pair"));
            }
        }
        last = r.end;
    }
    None
}

#[track_caller]
pub fn check(line: &str, tokens: &[HighlightToken]) {
    if let Some(problem) = token_problem(&u16s(line), tokens) {
        panic!("{problem} in {line:?}");
    }
}

#[track_caller]
pub fn toks(lang: &str, line: &str, st: &mut HighlightState) -> Vec<Tok> {
    let tokens = highlight_line(line, lang, st);
    check(line, &tokens);
    let u = u16s(line);
    tokens.iter().map(|x| Tok { text: String::from_utf16_lossy(&u[x.range.clone()]), kind: x.kind }).collect()
}

#[track_caller]
pub fn one(lang: &str, line: &str) -> Vec<Tok> {
    let mut st = HighlightState::default();
    toks(lang, line, &mut st)
}

#[track_caller]
pub fn has(lang: &str, line: &str, text: &str, kind: TokenKind) -> bool {
    one(lang, line).contains(&t(text, kind))
}

/// Tokens as (UTF-16 range, kind) pairs.
#[track_caller]
pub fn ranges(lang: &str, line: &str) -> Vec<HighlightToken> {
    let mut st = HighlightState::default();
    let tokens = highlight_line(line, lang, &mut st);
    check(line, &tokens);
    tokens
}

pub fn tok(range: Range<usize>, kind: TokenKind) -> HighlightToken {
    HighlightToken { range, kind }
}

/// Small deterministic PRNG (xorshift64*).
pub struct Rng {
    pub state: u64,
}

impl Rng {
    pub fn next(&mut self) -> u64 {
        self.state ^= self.state >> 12;
        self.state ^= self.state << 25;
        self.state ^= self.state >> 27;
        self.state.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }

    pub fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }
}

pub const PIECES: &[&str] = &[
    "*", "**", "_", "__", "~", "~~", "=", "==", "`", "``", "$", "$$", "%", "%%", "[", "]", "[[", "]]", "(", ")", "!",
    "#", "^", "|", "\\", "<", ">", "-", "+", ":", ".", " ", " ", "  ", "\t", "\n", "\n", "\r", "a", "b", "word", "1",
    "x", "й", "Ж", "🎉", "é", "> ", "- ", "1. ", "```", "~~~", "---", "[!note]", "http://", "https://a.b/", "[ ]",
    "[x]", "{", "}", "/", "@", "&", "'", "\"", "<b>", "</b>", "<!--", "-->", "[^1]", "^[", "a@b.c", "..",
];

pub fn random_doc(rng: &mut Rng, max: usize) -> String {
    let len = rng.below(max) + 1;
    (0..len).map(|_| PIECES[rng.below(PIECES.len())]).collect()
}

/// Lines split at LF only.
pub fn lines(doc: &str) -> Vec<&str> {
    doc.split('\n').collect()
}
