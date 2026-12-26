//! Sunderstone's Markdown model (port of the Swift `SunderstoneMarkdown` and
//! `SunderstoneHighlight` modules). Every offset is in UTF-16 code units, as in
//! the editors (`NSRange`) and the agent-facing API.
//!
//! * [`parse`] / [`parse_utf16`] turn a note into a line-oriented
//!   [`Document`]. Ranges are UTF-16 offsets into the whole text.
//! * [`tasks`] reads and edits task lines in the Obsidian Tasks format
//!   (ranges are UTF-16 offsets into the line).
//! * [`properties`] reads and edits a note's frontmatter.
//! * [`highlight`] tokenizes lines of fenced code (ranges are UTF-16 offsets
//!   into the line); [`tex`] approximates TeX with Unicode text.
//!
//! Nothing here panics on any input, valid UTF-16 or not.
//!
//! # Offsets
//!
//! * `Document`: every range (lines, content, marks, cells, …) is a UTF-16
//!   range into the whole text: `NSRange(location: r.start, length:
//!   r.end - r.start)`. `Line::range` excludes the `\n` but keeps a `\r`;
//!   every other range stops before the `\r`. There are always
//!   `count("\n") + 1` lines (the empty text has one blank line).
//! * `tasks`: ranges are into the task **line**; add `Line::range.start`.
//! * `highlight`: token ranges are into the code **line**; carry one
//!   [`HighlightState`] (start from `default()`) across the lines of a code
//!   block, and cache it per line with `to_raw`/`from_raw` to re-highlight
//!   from an edited line onward.

#![forbid(unsafe_code)]

mod block;
pub mod date;
pub mod highlight;
mod inline;
pub mod model;
pub mod outline;
pub mod properties;
pub mod tasks;
pub mod tex;
mod unicode;

pub use date::{LocalDate, Weekday};
pub use highlight::{HighlightState, HighlightToken, TokenKind, highlight_line, highlight_line_utf16};
pub use model::*;
pub use properties::{Properties, parse_properties, remove_property, set_property};
pub use tex::render_tex;

/// Parse a note into its line-oriented syntax model.
///
/// Ranges in the result are UTF-16 offsets into `text`.
pub fn parse(text: &str) -> Document {
    let units: Vec<u16> = text.encode_utf16().collect();
    parse_utf16(&units)
}

/// Parse a note given as UTF-16 code units (e.g. from an `NSString`). Lone
/// surrogates are tolerated.
pub fn parse_utf16(units: &[u16]) -> Document {
    if units.is_empty() {
        return Document { lines: vec![Line::new(0..0, LineKind::Blank, 0..0)], blocks: Vec::new() };
    }
    block::BlockParser::new(units).run()
}
