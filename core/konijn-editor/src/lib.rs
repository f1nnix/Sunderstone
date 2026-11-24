//! Konijn's editing rules (port of the Swift `KonijnEditor/Core`): pure
//! functions from a note's text and selection to an [`EditPlan`], for every
//! editor (the Mac's NSTextView, iOS's UITextView, later GTK) to carry out.
//!
//! * [`TextModel`] holds the text (UTF-16 units), its parse (made on first
//!   use) and the [`Selection`].
//! * The commands are methods on it (`newline`, `backspace`, `type_text`,
//!   `tab`, `bold`, `toggle_task`, `move_line_up`, `paste`, …), or one
//!   [`Command`] value through [`TextModel::run`].
//! * [`EditorCommands`] is the command table (ids, names, default
//!   shortcuts) the menus, palette and key bindings share.
//! * [`TextModel::link_query`] / [`TextModel::accept_link`]: wiki-link
//!   completion's text side.
//! * [`unmark`] / [`mark`]: the `|` caret / `«…»` selection notation of the
//!   editor scenarios.
//!
//! # Offsets
//!
//! Every offset is a UTF-16 code unit offset into the whole note (an
//! `NSRange` location). A plan's edits are non-overlapping and in pre-edit
//! coordinates; its selection is in post-edit coordinates. Out-of-range
//! selections are clamped; nothing panics on any input.

#![forbid(unsafe_code)]

mod commands;
mod editor_commands;
mod link_query;
mod outline;
mod scenario_text;
mod text;
mod unicode;

pub use commands::{CaseChange, TableCell};
pub use editor_commands::{Command, EditorCommand, EditorCommands};
pub use konijn_markdown::{Document, LocalDate};
pub use link_query::LinkQuery;
pub use scenario_text::{mark, unmark};
pub use text::{
    EditKind, EditOptions, EditPlan, Selection, TextEdit, TextModel, applying, applying_utf16, map_offset,
    map_selection,
};

/// Run `command` on `text` with `selection` (parses the text).
pub fn run(text: &str, selection: Selection, command: &Command, options: &EditOptions) -> EditPlan {
    TextModel::new(text, selection).run(command, options)
}

/// [`run`] on UTF-16 units (an NSString's).
pub fn run_utf16(text: &[u16], selection: Selection, command: &Command, options: &EditOptions) -> EditPlan {
    TextModel::from_utf16(text.to_vec(), selection).run(command, options)
}
