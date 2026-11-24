//! The editor's text as the editing commands see it: the note text, its
//! parsed document and the selection (Swift `TextModel.swift`). Everything
//! here is plain values, so the commands are pure functions that tests can
//! call without a window.
//!
//! Offsets are UTF-16 code units (NSString / NSRange), like the parser's.

use std::fmt;
use std::ops::Range;
use std::sync::OnceLock;

use konijn_markdown::{Document, Line, LocalDate, parse_utf16};

use crate::unicode::{self, cluster_at, u16len};

/// `anchor` stays put when extending; `head` is the caret.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct Selection {
    pub anchor: usize,
    pub head: usize,
}

impl Selection {
    pub fn new(anchor: usize, head: usize) -> Self {
        Selection { anchor, head }
    }

    pub fn caret(at: usize) -> Self {
        Selection { anchor: at, head: at }
    }

    /// From the lower to the upper end.
    pub fn range(&self) -> Range<usize> {
        self.anchor.min(self.head)..self.anchor.max(self.head)
    }

    pub fn is_empty(&self) -> bool {
        self.anchor == self.head
    }

    /// The head is before the anchor.
    pub fn is_reversed(&self) -> bool {
        self.head < self.anchor
    }
}

impl fmt::Display for Selection {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.is_empty() { write!(f, "|{}", self.head) } else { write!(f, "{}→{}", self.anchor, self.head) }
    }
}

/// How an edit groups in undo: consecutive typing (or deleting) merges.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum EditKind {
    Typing,
    Deleting,
    Other,
}

/// One replacement of the UTF-16 range `start..end`, in pre-edit
/// coordinates.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct TextEdit {
    pub start: usize,
    pub end: usize,
    pub text: String,
}

impl TextEdit {
    pub fn new(range: Range<usize>, text: impl Into<String>) -> Self {
        TextEdit { start: range.start, end: range.end, text: text.into() }
    }

    pub fn range(&self) -> Range<usize> {
        self.start..self.end
    }

    /// The replaced length.
    pub fn len(&self) -> usize {
        self.end.saturating_sub(self.start)
    }

    /// Replaces nothing (an insertion).
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// The replacement's UTF-16 length.
    pub fn text_len(&self) -> usize {
        u16len(&self.text)
    }
}

/// What a command does: change the text (edits are non-overlapping, in
/// pre-edit coordinates; `selection` is in post-edit coordinates), or only
/// move the selection.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum EditPlan {
    Edit {
        edits: Vec<TextEdit>,
        selection: Selection,
        kind: EditKind,
    },
    Select {
        selection: Selection,
    },
    /// Nothing to do (the key is consumed).
    None,
}

impl EditPlan {
    pub(crate) fn edit(edits: Vec<TextEdit>, selection: Selection, kind: EditKind) -> Self {
        EditPlan::Edit { edits, selection, kind }
    }

    pub(crate) fn select(selection: Selection) -> Self {
        EditPlan::Select { selection }
    }
}

/// Settings and state the commands depend on.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct EditOptions {
    pub auto_pair: bool,
    /// What one level of indentation inserts: "\t", "  " or "    ".
    pub indent_unit: String,
    /// Live Preview (tables are edited cell by cell) vs Reading.
    pub editing: bool,
    /// For completing tasks (the shell's local date: the editor reads no
    /// clock).
    pub today: LocalDate,
    /// Line starts of the folded items (Return at a folded item's end adds
    /// a sibling after what is under it).
    pub folded: std::collections::BTreeSet<usize>,
    /// Line start of the focused item (Return at its end adds a first child).
    pub focus_root: Option<usize>,
    /// An outline note (a day's page, a new note, a note of list items):
    /// every new line goes into a block (see `outline.rs`).
    pub outline: bool,
}

impl EditOptions {
    /// The defaults (auto-pairing, tab indents, editing) for `today`.
    pub fn new(today: LocalDate) -> Self {
        EditOptions { auto_pair: true, indent_unit: "\t".into(), editing: true, today, folded: Default::default(), focus_root: None, outline: false }
    }
}

/// A note's text, its parse and the selection. The text is held as UTF-16
/// units; the document is parsed on first use (typing a letter needs none).
#[derive(Clone, Debug)]
pub struct TextModel {
    text: Vec<u16>,
    doc: OnceLock<Document>,
    pub selection: Selection,
}

impl TextModel {
    pub fn new(text: &str, selection: Selection) -> Self {
        Self::from_utf16(unicode::utf16(text), selection)
    }

    /// From UTF-16 units (an NSString's), lone surrogates allowed.
    pub fn from_utf16(text: Vec<u16>, selection: Selection) -> Self {
        TextModel { text, doc: OnceLock::new(), selection }
    }

    /// With a parse the caller already has (`doc` must be `parse_utf16(&text)`).
    pub fn with_document(text: Vec<u16>, doc: Document, selection: Selection) -> Self {
        // A parse always has a line; anything else can't be this text's.
        let doc = if doc.lines.is_empty() { OnceLock::new() } else { OnceLock::from(doc) };
        TextModel { text, doc, selection }
    }

    pub fn text(&self) -> &[u16] {
        &self.text
    }

    pub fn into_text(self) -> Vec<u16> {
        self.text
    }

    pub fn string(&self) -> String {
        unicode::string(&self.text)
    }

    pub fn doc(&self) -> &Document {
        self.doc.get_or_init(|| parse_utf16(&self.text))
    }

    pub fn len(&self) -> usize {
        self.text.len()
    }

    pub fn is_empty(&self) -> bool {
        self.text.is_empty()
    }

    /// The selection, clamped to the text.
    pub(crate) fn sel(&self) -> Selection {
        let n = self.text.len();
        Selection::new(self.selection.anchor.min(n), self.selection.head.min(n))
    }

    pub(crate) fn units(&self, r: Range<usize>) -> &[u16] {
        let n = self.text.len();
        let end = r.end.min(n);
        &self.text[r.start.min(end)..end]
    }

    pub fn slice(&self, r: Range<usize>) -> String {
        unicode::string(self.units(r))
    }

    // MARK: Lines

    /// The line holding `offset` (a line's end, before its "\n", belongs to it).
    pub fn line_of(&self, offset: usize) -> usize {
        let lines = &self.doc().lines;
        // The last line starting at or before `offset`.
        lines.partition_point(|l| l.range.start <= offset).saturating_sub(1)
    }

    pub fn line(&self, ix: usize) -> &Line {
        let lines = &self.doc().lines;
        &lines[ix.min(lines.len() - 1)]
    }

    pub fn line_range(&self, ix: usize) -> Range<usize> {
        self.line(ix).range.clone()
    }

    pub fn line_text(&self, ix: usize) -> String {
        self.slice(self.line_range(ix))
    }

    pub fn line_count(&self) -> usize {
        self.doc().lines.len()
    }

    // MARK: Characters

    pub fn char_at(&self, offset: usize) -> Option<u16> {
        self.text.get(offset).copied()
    }

    /// The Unicode scalar before `offset`: the last of the cluster holding
    /// `offset - 1` (whole surrogate pairs).
    pub fn scalar_before(&self, offset: usize) -> Option<char> {
        if offset == 0 || offset > self.text.len() {
            return None;
        }
        let r = cluster_at(&self.text, offset - 1);
        self.slice(r).chars().next_back()
    }

    /// The Unicode scalar after `offset`: the first of the cluster holding it.
    pub fn scalar_after(&self, offset: usize) -> Option<char> {
        if offset >= self.text.len() {
            return None;
        }
        let r = cluster_at(&self.text, offset);
        self.slice(r).chars().next()
    }

    /// The previous extended grapheme cluster boundary.
    pub fn previous_boundary(&self, offset: usize) -> usize {
        if offset == 0 {
            return 0;
        }
        cluster_at(&self.text, (offset - 1).min(self.text.len().saturating_sub(1))).start
    }

    /// The next extended grapheme cluster boundary.
    pub fn next_boundary(&self, offset: usize) -> usize {
        if offset >= self.text.len() {
            return self.text.len();
        }
        cluster_at(&self.text, offset).end
    }

    /// The nearest boundary at or before `offset` (never inside a surrogate
    /// pair or cluster).
    pub fn clamp(&self, offset: usize) -> usize {
        let o = offset.min(self.text.len());
        if o == 0 || o == self.text.len() {
            return o;
        }
        cluster_at(&self.text, o).start
    }

    // MARK: Words

    /// Word ranges (UAX #29 words, i.e. segments with letters or digits) in `r`.
    pub(crate) fn words(&self, r: Range<usize>) -> Vec<Range<usize>> {
        unicode::words(&self.text, r)
    }

    /// The start of the last word before `offset`. Crossing the start of
    /// the line stops there; from exactly the line start it goes to the
    /// previous line's last word.
    pub fn word_left(&self, offset: usize) -> usize {
        let offset = offset.min(self.text.len());
        let li = self.line_of(offset);
        let line_start = self.line_range(li).start;
        // Line feeds always separate words, so a line can be segmented on
        // its own (Swift segments everything before the offset).
        if offset > line_start {
            return self.words(line_start..offset).last().map_or(line_start, |w| w.start);
        }
        for l in (0..li).rev() {
            if let Some(w) = self.words(self.line_range(l)).last() {
                return w.start;
            }
        }
        0
    }

    /// The end of the first word after `offset`, stopping at the line end
    /// when the next word is on a later line.
    pub fn word_right(&self, offset: usize) -> usize {
        let offset = offset.min(self.text.len());
        let li = self.line_of(offset);
        let line_end = self.line_range(li).end;
        if offset < line_end {
            return self.words(offset..line_end).first().map_or(line_end, |w| w.end);
        }
        for l in li + 1..self.line_count() {
            if let Some(w) = self.words(self.line_range(l)).first() {
                return w.end;
            }
        }
        self.text.len()
    }

    // MARK: Selected lines

    /// The lines the selection covers; a last line whose start equals the
    /// selection end is not included.
    pub fn selected_lines(&self) -> Range<usize> {
        let sel = self.sel().range();
        let first = self.line_of(sel.start);
        let mut last = self.line_of(sel.end);
        if last > first && self.line_range(last).start == sel.end {
            last -= 1;
        }
        first..last + 1
    }

    /// The selected lines and their text range (without the final "\n").
    pub(crate) fn lines_block(&self) -> (Range<usize>, Range<usize>) {
        let lines = self.selected_lines();
        let range = self.line_range(lines.start).start..self.line_range(lines.end - 1).end;
        (lines, range)
    }
}

/// Shift an offset through edits given in pre-edit coordinates. An offset
/// inside a replaced range moves to the end of the replacement; insertions
/// exactly at the offset push it right.
pub fn map_offset(offset: usize, edits: &[TextEdit]) -> usize {
    let mut delta: i64 = 0;
    let o = offset as i64;
    for e in edits {
        let len = e.text_len() as i64;
        if e.end <= offset {
            delta += len - e.len() as i64;
        } else if e.start < offset {
            delta += e.start as i64 + len - o;
        }
    }
    (o + delta).max(0) as usize
}

pub fn map_selection(s: Selection, edits: &[TextEdit]) -> Selection {
    Selection::new(map_offset(s.anchor, edits), map_offset(s.head, edits))
}

/// Apply non-overlapping edits (pre-edit coordinates) to UTF-16 text.
/// Ranges past the end are clamped.
pub fn applying_utf16(edits: &[TextEdit], text: &[u16]) -> Vec<u16> {
    let mut sorted: Vec<&TextEdit> = edits.iter().collect();
    // Stable, like Swift's sort: the later of two edits at one place is
    // applied second, so its text ends up first.
    sorted.sort_by_key(|e| std::cmp::Reverse(e.start));
    let mut out = text.to_vec();
    for e in sorted {
        let end = e.end.min(out.len());
        let start = e.start.min(end);
        out.splice(start..end, e.text.encode_utf16());
    }
    out
}

/// Apply non-overlapping edits (pre-edit coordinates) to a string.
pub fn applying(edits: &[TextEdit], text: &str) -> String {
    unicode::string(&applying_utf16(edits, &unicode::utf16(text)))
}

/// A selected text that is a web address (Swift `isURL`).
pub(crate) fn is_url(s: &str) -> bool {
    let t = unicode::trim_ws_nl(s);
    use unicode_segmentation::UnicodeSegmentation;
    (unicode::has_prefix(t, "http://") || unicode::has_prefix(t, "https://"))
        && !t.graphemes(true).any(unicode::first_is_whitespace)
}
