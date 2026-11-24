//! Synchronous helpers the editors call on every keystroke, outside the
//! core's event loop: code highlighting and TeX (the Markdown model is in
//! [`crate::packed`]).
//!
//! Highlighted tokens cross packed like the Markdown model: little-endian
//! `u32` words, decoded by KonijnHighlight in a tight loop.

use konijn_markdown::{HighlightState, HighlightToken, TokenKind, highlight_line, highlight_line_utf16};

use crate::packed::utf16;

/// Tokenizes one line of a fenced code block.
///
/// * `line`: the line's text, without its line break;
/// * `lang`: the fence's info string (`rust`, `py`, …), case-insensitive;
/// * `state`: the state after the block's previous line (0 for the first).
///
/// Returns `u32` words: the state for the next line, the token count, then
/// per token `start`, `end` (UTF-16 offsets into `line`) and `kind` (the
/// index in `TokenKind::ALL`: keyword, string, comment, number, type,
/// function, constant, attribute, operator, punctuation, property, tag).
#[uniffi::export]
pub fn highlight_line_packed(line: String, lang: String, state: u32) -> Vec<u8> {
    let mut st = HighlightState::from_raw(state);
    let tokens = highlight_line(&line, &lang, &mut st);
    let mut words: Vec<u32> = Vec::with_capacity(2 + tokens.len() * 3);
    push_line(&mut words, st, &tokens);
    bytes(&words)
}

/// Tokenizes consecutive lines of one code block in one call (the editor
/// styles a block's lines together; one call per line would cost more in
/// crossing than in highlighting).
///
/// * `units`: UTF-16 code units (little-endian bytes) holding the lines,
///   e.g. the block's part of the note;
/// * `lines`: `start, end` pairs of offsets into `units`, one per line, in
///   the block's order (each without its line break);
/// * `state`: the state before the first line (0 at the block's start).
///
/// Returns, per line, the words [`highlight_line_packed`] returns for it
/// (ranges relative to that line's start), one after the other.
#[uniffi::export]
pub fn highlight_lines_packed(units: Vec<u8>, lines: Vec<u32>, lang: String, state: u32) -> Vec<u8> {
    let units = utf16(&units);
    let mut st = HighlightState::from_raw(state);
    let mut words: Vec<u32> = Vec::with_capacity(lines.len() * 8);
    for [start, end] in lines.as_chunks::<2>().0 {
        let end = (*end as usize).min(units.len());
        let start = (*start as usize).min(end);
        let tokens = highlight_line_utf16(&units[start..end], &lang, &mut st);
        push_line(&mut words, st, &tokens);
    }
    bytes(&words)
}

fn push_line(words: &mut Vec<u32>, state: HighlightState, tokens: &[HighlightToken]) {
    words.push(state.to_raw());
    words.push(tokens.len() as u32);
    for t in tokens {
        words.push(t.range.start as u32);
        words.push(t.range.end as u32);
        words.push(kind_index(t.kind));
    }
}

fn bytes(words: &[u32]) -> Vec<u8> {
    words.iter().flat_map(|w| w.to_le_bytes()).collect()
}

fn kind_index(kind: TokenKind) -> u32 {
    TokenKind::ALL.iter().position(|k| *k == kind).unwrap_or(0) as u32
}

/// Pasted text as outline items `depth` tabs in, one string per item: a
/// paragraph is an item (its other lines its continuation lines), a list
/// keeps its nesting, a heading becomes an item; blank lines and rules go.
#[uniffi::export]
pub fn outline_items(text: String, depth: u32) -> Vec<String> {
    konijn_markdown::outline::as_items(&text, depth as usize)
}

/// A note made an outline (Format ▸ Convert to Outline): see
/// `konijn_markdown::outline::convert`.
#[uniffi::export]
pub fn outline_convert(text: String) -> String {
    konijn_markdown::outline::convert(&text)
}

/// Approximates a TeX math expression with Unicode text (never a newline).
#[uniffi::export]
pub fn render_tex(tex: String) -> String {
    konijn_markdown::render_tex(&tex)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn words(bytes: &[u8]) -> Vec<u32> {
        bytes.chunks(4).map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]])).collect()
    }

    #[test]
    fn tokens_and_the_next_state_are_packed() {
        let w = words(&highlight_line_packed("let x = \"a\"; /* open".into(), "rust".into(), 0));
        let (state, count) = (w[0], w[1] as usize);
        assert_ne!(state, 0, "an open block comment carries over");
        assert_eq!(w.len(), 2 + count * 3);
        // `let` is a keyword at 0..3.
        assert_eq!(&w[2..5], &[0, 3, 0]);
        // The string "a" (with its quotes).
        assert!(w[2..].chunks(3).any(|t| t == [8, 11, 1]));
        // The next line continues the comment.
        let next = words(&highlight_line_packed("still */ x".into(), "rust".into(), state));
        assert_eq!(next[0], 0);
        assert_eq!(&next[2..5], &[0, 8, 2]);
    }

    #[test]
    fn a_block_highlights_like_its_lines_one_by_one() {
        let lines = ["let s = r#\"", "still a string", "\"#; /* a", "b */ fn f() {}", ""];
        let text = lines.join("\n");
        let units: Vec<u8> = text.encode_utf16().flat_map(u16::to_le_bytes).collect();
        let mut ranges = Vec::new();
        let mut at = 0u32;
        for l in lines {
            let n = l.encode_utf16().count() as u32;
            ranges.extend([at, at + n]);
            at += n + 1;
        }
        let block = words(&highlight_lines_packed(units, ranges, "rust".into(), 0));
        let mut one_by_one = Vec::new();
        let mut state = 0;
        for l in lines {
            let w = words(&highlight_line_packed(l.into(), "rust".into(), state));
            state = w[0];
            one_by_one.extend(w);
        }
        assert_eq!(block, one_by_one);
    }

    #[test]
    fn kinds_are_numbered_in_order() {
        for (i, k) in TokenKind::ALL.iter().enumerate() {
            assert_eq!(kind_index(*k), i as u32);
        }
    }

    #[test]
    fn tex_is_rendered() {
        assert_eq!(render_tex("\\alpha + \\beta".into()), "α + β");
    }
}
