//! Wiki-link completion's text side (docs/spec-editor.md §6.3, Swift
//! `LinkQuery.swift`): the query typed after `[[`, and the edit that accepts
//! a name.

use crate::text::{EditKind, EditPlan, Selection, TextEdit, TextModel};
use crate::unicode::{self, LBRACKET, u16len};

/// The note-name query being typed in a wiki link.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct LinkQuery {
    /// Where the query starts (just after `[[`).
    pub start: usize,
    pub text: String,
}

/// The first occurrence of the ASCII `token` in `u`.
fn find(u: &[u16], token: &str) -> Option<usize> {
    let t = unicode::utf16(token);
    if t.is_empty() || u.len() < t.len() {
        return None;
    }
    (0..=u.len() - t.len()).find(|&i| u[i..i + t.len()] == t[..])
}

impl TextModel {
    /// `[[` before the caret on its line, and the query after it (no `]]`,
    /// `|` or `#` yet).
    pub fn link_query(&self) -> Option<LinkQuery> {
        let sel = self.sel().range();
        if !sel.is_empty() {
            return None;
        }
        let lr = self.line_range(self.line_of(sel.start));
        let before = self.units(lr.start..sel.start);
        // The last `[[` (a backwards search).
        let open =
            (0..before.len().saturating_sub(1)).rev().find(|&i| before[i] == LBRACKET && before[i + 1] == LBRACKET)?;
        let q = &before[open + 2..];
        if find(q, "]]").is_some() || find(q, "|").is_some() || find(q, "#").is_some() {
            return None;
        }
        Some(LinkQuery { start: lr.start + open + 2, text: unicode::string(q) })
    }

    /// The name replaces the text from `start` up to the first `]]`, `|` or
    /// `#`, keeping an alias or heading and the closing brackets.
    pub fn accept_link(&self, name: &str, start: usize) -> EditPlan {
        let start = start.min(self.len());
        let line_end = self.line_range(self.line_of(start)).end.max(start);
        let rest = self.units(start..line_end);
        let mut stop: Option<(usize, &str)> = None;
        for token in ["]]", "|", "#"] {
            if let Some(f) = find(rest, token)
                && stop.is_none_or(|(s, _)| f < s)
            {
                stop = Some((f, token));
            }
        }
        let end = start + stop.map_or(rest.len(), |(f, _)| f);
        let insert = if stop.is_none() { format!("{name}]]") } else { name.to_string() };
        let caret = match stop {
            Some((_, "|" | "#")) => start + u16len(name),
            _ => start + u16len(name) + 2,
        };
        EditPlan::edit(vec![TextEdit::new(start..end, insert)], Selection::caret(caret), EditKind::Other)
    }
}
