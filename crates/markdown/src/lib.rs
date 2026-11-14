//! Obsidian-flavoured Markdown syntax model for the Safire editor.
//!
//! * [`parse`] turns a note into a line-oriented [`Document`].
//! * [`highlight_line`] tokenizes one line of a fenced code block.
//! * [`render_tex`] approximates TeX math with Unicode text.
//! * [`tasks`] reads and edits task lines in the Obsidian Tasks format.
//! * [`properties`] reads and edits a note's frontmatter properties.

pub mod highlight;
pub mod math;
pub mod model;
pub mod properties;
pub mod tasks;
mod parse;

pub use highlight::{HighlightState, TokenKind, highlight_line};
pub use math::render_tex;
pub use model::*;
pub use parse::parse;
