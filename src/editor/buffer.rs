//! Text storage with line index and undo/redo history.

use std::ops::Range;
use std::time::{Duration, Instant};

/// A selection in byte offsets. `head` is where the caret is.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Selection {
    pub anchor: usize,
    pub head: usize,
}

impl Selection {
    pub fn caret(offset: usize) -> Self {
        Self { anchor: offset, head: offset }
    }

    pub fn new(anchor: usize, head: usize) -> Self {
        Self { anchor, head }
    }

    pub fn range(&self) -> Range<usize> {
        self.anchor.min(self.head)..self.anchor.max(self.head)
    }

    pub fn is_empty(&self) -> bool {
        self.anchor == self.head
    }

    pub fn reversed(&self) -> bool {
        self.head < self.anchor
    }
}

/// What kind of edit produced a transaction; consecutive typing is merged
/// into one undo step.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EditKind {
    Typing,
    Deleting,
    Other,
}

#[derive(Clone, Debug)]
struct Edit {
    /// Range in the text *before* this edit was applied.
    range: Range<usize>,
    old: String,
    new: String,
}

#[derive(Clone, Debug)]
struct Transaction {
    /// Applied in order; each range refers to the text as it was right before
    /// that edit.
    edits: Vec<Edit>,
    before: Selection,
    after: Selection,
    kind: EditKind,
    at: Instant,
}

#[derive(Default)]
pub struct Buffer {
    text: String,
    line_starts: Vec<usize>,
    version: u64,
    undo: Vec<Transaction>,
    redo: Vec<Transaction>,
    /// Version at which the text equals what is on disk.
    saved_version: u64,
}

impl Buffer {
    pub fn new(text: String) -> Self {
        let mut buffer = Self { text, ..Default::default() };
        buffer.reindex();
        buffer
    }

    pub fn text(&self) -> &str {
        &self.text
    }

    pub fn len(&self) -> usize {
        self.text.len()
    }

    pub fn version(&self) -> u64 {
        self.version
    }

    pub fn is_dirty(&self) -> bool {
        self.version != self.saved_version
    }

    pub fn mark_saved(&mut self) {
        self.saved_version = self.version;
    }

    /// Replace the whole text without recording history (used when loading).
    pub fn reset(&mut self, text: String) {
        self.text = text;
        self.undo.clear();
        self.redo.clear();
        self.version += 1;
        self.saved_version = self.version;
        self.reindex();
    }

    fn reindex(&mut self) {
        self.line_starts.clear();
        self.line_starts.push(0);
        for (i, b) in self.text.bytes().enumerate() {
            if b == b'\n' {
                self.line_starts.push(i + 1);
            }
        }
    }

    pub fn line_count(&self) -> usize {
        self.line_starts.len()
    }

    /// Line index containing `offset`.
    pub fn line_of(&self, offset: usize) -> usize {
        match self.line_starts.binary_search(&offset) {
            Ok(ix) => ix,
            Err(ix) => ix - 1,
        }
    }

    /// Byte range of a line without the newline.
    pub fn line_range(&self, line: usize) -> Range<usize> {
        let start = self.line_starts[line];
        let end = self
            .line_starts
            .get(line + 1)
            .map(|s| s - 1)
            .unwrap_or(self.text.len());
        start..end
    }

    pub fn line_text(&self, line: usize) -> &str {
        &self.text[self.line_range(line)]
    }

    pub fn slice(&self, range: Range<usize>) -> &str {
        &self.text[range]
    }

    pub fn clamp(&self, offset: usize) -> usize {
        let mut offset = offset.min(self.text.len());
        while !self.text.is_char_boundary(offset) {
            offset -= 1;
        }
        offset
    }

    /// Apply non-overlapping edits given in coordinates of the current text.
    /// Returns nothing; callers set the resulting selection explicitly.
    pub fn edit(
        &mut self,
        mut edits: Vec<(Range<usize>, String)>,
        before: Selection,
        after: Selection,
        kind: EditKind,
    ) {
        edits.retain(|(r, s)| !(r.is_empty() && s.is_empty()));
        if edits.is_empty() {
            return;
        }
        edits.sort_by_key(|(r, _)| r.start);
        // Convert to sequential edits (each in coordinates right before it).
        let mut sequential = Vec::with_capacity(edits.len());
        let mut delta: isize = 0;
        for (range, new) in edits {
            let start = (range.start as isize + delta) as usize;
            let end = (range.end as isize + delta) as usize;
            let old = self.text[start..end].to_string();
            self.text.replace_range(start..end, &new);
            delta += new.len() as isize - (end - start) as isize;
            sequential.push(Edit { range: start..end, old, new });
        }
        self.version += 1;
        self.reindex();
        self.redo.clear();

        let now = Instant::now();
        if let Some(last) = self.undo.last_mut()
            && kind != EditKind::Other
            && last.kind == kind
            && now.duration_since(last.at) < Duration::from_millis(1200)
            && last.after == before
        {
            last.edits.extend(sequential);
            last.after = after;
            last.at = now;
            return;
        }
        self.undo.push(Transaction { edits: sequential, before, after, kind, at: now });
        if self.undo.len() > 500 {
            self.undo.remove(0);
        }
    }

    /// Stop merging the next edit into the previous undo step.
    pub fn break_undo_group(&mut self) {
        if let Some(last) = self.undo.last_mut() {
            last.kind = EditKind::Other;
        }
    }

    pub fn undo(&mut self) -> Option<Selection> {
        let txn = self.undo.pop()?;
        for edit in txn.edits.iter().rev() {
            let range = edit.range.start..edit.range.start + edit.new.len();
            self.text.replace_range(range, &edit.old);
        }
        self.version += 1;
        self.reindex();
        let selection = txn.before;
        self.redo.push(txn);
        Some(selection)
    }

    pub fn redo(&mut self) -> Option<Selection> {
        let mut txn = self.redo.pop()?;
        for edit in &txn.edits {
            self.text.replace_range(edit.range.clone(), &edit.new);
        }
        self.version += 1;
        self.reindex();
        txn.kind = EditKind::Other;
        let selection = txn.after;
        self.undo.push(txn);
        Some(selection)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn edits_and_undo() {
        let mut b = Buffer::new("hello world".into());
        b.edit(
            vec![(0..5, "HELLO".into()), (6..11, "there".into())],
            Selection::caret(0),
            Selection::caret(11),
            EditKind::Other,
        );
        assert_eq!(b.text(), "HELLO there");
        b.undo();
        assert_eq!(b.text(), "hello world");
        b.redo();
        assert_eq!(b.text(), "HELLO there");
    }

    #[test]
    fn typing_merges() {
        let mut b = Buffer::new(String::new());
        b.edit(vec![(0..0, "a".into())], Selection::caret(0), Selection::caret(1), EditKind::Typing);
        b.edit(vec![(1..1, "b".into())], Selection::caret(1), Selection::caret(2), EditKind::Typing);
        assert_eq!(b.text(), "ab");
        b.undo();
        assert_eq!(b.text(), "");
    }

    #[test]
    fn lines() {
        let b = Buffer::new("a\nbc\n".into());
        assert_eq!(b.line_count(), 3);
        assert_eq!(b.line_range(1), 2..4);
        assert_eq!(b.line_range(2), 5..5);
        assert_eq!(b.line_of(3), 1);
        assert_eq!(b.line_of(5), 2);
    }
}
