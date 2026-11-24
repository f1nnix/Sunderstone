//! Editing commands: smart lists, quotes, code, tables, formatting, lines
//! (Swift `Commands.swift`; the rules and their quirks are listed in
//! docs/spec-editor.md §4). Each one reads a [`TextModel`] and returns an
//! [`EditPlan`].

use std::ops::Range;

use konijn_markdown::tasks::TaskLine;
use konijn_markdown::{BlockKind, Document, InlineKind, LineKind, LocalDate, parse_utf16};
use unicode_segmentation::UnicodeSegmentation;

use crate::text::{
    EditKind, EditOptions, EditPlan, Selection, TextEdit, TextModel, applying_utf16, is_url, map_offset, map_selection,
};
use crate::unicode::{
    BACKSLASH, PIPE, SPACE, equiv, first_is_letter_or_number, first_is_whitespace, grapheme_is, grapheme_prefix,
    is_blank, trim_ws_nl, u16len,
};

fn closing_pair(c: char) -> Option<char> {
    match c {
        '(' => Some(')'),
        '[' => Some(']'),
        '{' => Some('}'),
        _ => None,
    }
}

/// What closes a selection wrapped by typing `c` (`c` itself for the
/// symmetric marks).
fn wrap_pair(c: char) -> Option<char> {
    match equiv(c) {
        '*' | '_' | '~' | '=' | '`' | '"' => Some(c),
        '(' => Some(')'),
        '[' => Some(']'),
        '{' => Some('}'),
        _ => None,
    }
}

/// The one scalar of `s`, if it is one (a key press, not a paste).
fn single_char(s: &str) -> Option<char> {
    let mut it = s.chars();
    match (it.next(), it.next()) {
        (Some(c), None) => Some(c),
        _ => None,
    }
}

/// Make Upper/Lower Case, Capitalize.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum CaseChange {
    Upper,
    Lower,
    Capitalize,
}

/// The table cell at an offset (Swift's `tableCell(at:)` tuple).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct TableCell {
    pub line: usize,
    pub cell: usize,
    pub cells: Vec<Range<usize>>,
}

/// The text after a table command's edits, parsed from line `first_line`
/// (at offset `offset`) on.
struct Reparsed {
    doc: Document,
    first_line: usize,
    offset: usize,
}

impl Reparsed {
    /// The caret at the start of cell `ci` of line `li` (of the edited text).
    fn cell_start(&self, li: usize, ci: usize) -> Option<usize> {
        let line = self.doc.lines.get(li.checked_sub(self.first_line)?)?;
        let LineKind::TableRow { cells, .. } = &line.kind else { return None };
        let last = cells.len().checked_sub(1)?;
        Some(cells[ci.min(last)].start + self.offset)
    }
}

impl TextModel {
    // MARK: - Tables

    pub(crate) fn cell_at(&self, offset: usize) -> Option<(usize, usize, &[Range<usize>])> {
        let li = self.line_of(offset);
        let LineKind::TableRow { cells, .. } = &self.line(li).kind else { return None };
        let ci = cells.iter().position(|c| c.start <= offset && offset <= c.end)?;
        Some((li, ci, cells))
    }

    /// The table row at `offset`: line, cell index, cells.
    pub fn table_cell(&self, offset: usize) -> Option<TableCell> {
        self.cell_at(offset).map(|(line, cell, cells)| TableCell { line, cell, cells: cells.to_vec() })
    }

    /// The table around line `li`: its lines and column count.
    fn table_block(&self, li: usize) -> Option<(Range<usize>, usize)> {
        let doc = self.doc();
        let block = doc.blocks.get(doc.lines.get(li)?.block?)?;
        let BlockKind::Table { aligns } = &block.kind else { return None };
        Some((block.lines.clone(), aligns.len()))
    }

    /// The caret is in a table (where the table commands apply).
    pub fn in_table(&self) -> bool {
        self.table_block(self.line_of(self.sel().head)).is_some()
    }

    fn empty_row(columns: usize) -> String {
        let mut s = String::with_capacity(1 + 4 * columns);
        s.push('|');
        for _ in 0..columns {
            s.push_str("   |");
        }
        s
    }

    /// Unescaped pipes of a row.
    fn row_pipes(&self, li: usize) -> Vec<usize> {
        self.line_range(li)
            .filter(|&i| self.char_at(i) == Some(PIPE) && (i == 0 || self.char_at(i - 1) != Some(BACKSLASH)))
            .collect()
    }

    /// The text after `edits` (all inside the table on lines `table`),
    /// parsed far enough to read that table's rows. Swift parses the whole
    /// text again (`TextModel(applying(edits, to: string))`); the table with
    /// the line before it parses the same: konijn-markdown reads a table from
    /// its own lines only (a header and a delimiter row at the top level, then
    /// rows while lines have pipes), the line after it is unchanged and still
    /// ends it, and the line before could only join it by becoming its header.
    /// When the edited lines don't come out as that one table, the whole text.
    fn reparse_table(&self, edits: &[TextEdit], table: Range<usize>) -> Reparsed {
        let text = applying_utf16(edits, self.text());
        let first = table.start.saturating_sub(1);
        let start = self.line_range(first).start;
        let end = map_offset(self.line_range(table.end.saturating_sub(1)).end, edits);
        #[cfg(test)]
        let region = !tests::FULL_REPARSE.get();
        #[cfg(not(test))]
        let region = true;
        if region
            && edits.iter().all(|e| e.start >= self.line_range(table.start).start)
            && start <= end
            && end <= text.len()
        {
            let doc = parse_utf16(&text[start..end]);
            let (off, n) = (table.start - first, doc.lines.len());
            let header = matches!(doc.lines.get(off).map(|l| &l.kind), Some(LineKind::TableRow { header: true, .. }));
            let alone = doc
                .lines
                .get(off)
                .and_then(|l| l.block)
                .and_then(|b| doc.blocks.get(b))
                .is_some_and(|b| matches!(b.kind, BlockKind::Table { .. }) && b.lines == (off..n));
            if header && alone {
                #[cfg(test)]
                tests::REGION_PARSES.set(tests::REGION_PARSES.get() + 1);
                return Reparsed { doc, first_line: first, offset: start };
            }
        }
        Reparsed { doc: parse_utf16(&text), first_line: 0, offset: 0 }
    }

    /// A plan whose selection Swift doesn't keep inside the edited text in
    /// every case (the views clamp it): clamped here.
    fn clamped(&self, edits: Vec<TextEdit>, selection: Selection, kind: EditKind) -> EditPlan {
        let len = edits.iter().fold(self.len(), |n, e| (n + e.text_len()).saturating_sub(e.len()));
        let selection = Selection::new(selection.anchor.min(len), selection.head.min(len));
        EditPlan::edit(edits, selection, kind)
    }

    /// Move to the next row (same column, or the first when `column` is
    /// `None`), appending a row at the end of the table.
    fn table_next_row(&self, li: usize, column: Option<usize>) -> EditPlan {
        let Some((lines, cols)) = self.table_block(li) else { return EditPlan::None };
        let doc = self.doc();
        let mut next = li + 1;
        while next < lines.end {
            if matches!(doc.lines.get(next).map(|l| &l.kind), Some(LineKind::TableRow { .. })) {
                break;
            }
            next += 1;
        }
        if next < lines.end
            && let Some(LineKind::TableRow { cells, .. }) = doc.lines.get(next).map(|l| &l.kind)
            && !cells.is_empty()
        {
            let ci = column.map_or(0, |c| c.min(cells.len() - 1));
            return EditPlan::select(Selection::caret(cells[ci].end));
        }
        let at = self.line_range(lines.end.saturating_sub(1)).end;
        let edits = vec![TextEdit::new(at..at, format!("\n{}", Self::empty_row(cols)))];
        let caret =
            self.reparse_table(&edits, lines.clone()).cell_start(lines.end, column.unwrap_or(0)).unwrap_or(at + 3);
        self.clamped(edits, Selection::caret(caret), EditKind::Other)
    }

    pub fn insert_table(&self) -> EditPlan {
        let sel = self.sel().range();
        let li = self.line_of(sel.start);
        let lr = self.line_range(li);
        let empty = is_blank(self.units(lr.clone()));
        let lead = if empty { "" } else { "\n\n" };
        let table = "| Column 1 | Column 2 |\n| -------- | -------- |\n|          |          |\n";
        let at = if empty { lr.start } else { lr.end };
        let start = at + lead.len() + 2;
        let range = if empty { lr } else { at..at };
        EditPlan::edit(
            vec![TextEdit::new(range, format!("{lead}{table}"))],
            Selection::new(start, start + 8),
            EditKind::Other,
        )
    }

    pub fn table_add_row(&self) -> EditPlan {
        let li = self.line_of(self.sel().head);
        let Some((lines, cols)) = self.table_block(li) else { return EditPlan::None };
        let mut after = li;
        if matches!(self.doc().lines[li].kind, LineKind::TableRow { header: true, .. }) && li + 1 < lines.end {
            after = li + 1;
        }
        let at = self.line_range(after).end;
        let edits = vec![TextEdit::new(at..at, format!("\n{}", Self::empty_row(cols)))];
        let caret = self.reparse_table(&edits, lines).cell_start(after + 1, 0).unwrap_or(at + 3);
        self.clamped(edits, Selection::caret(caret), EditKind::Other)
    }

    pub fn table_delete_row(&self) -> EditPlan {
        let li = self.line_of(self.sel().head);
        let Some((lines, _)) = self.table_block(li) else { return EditPlan::None };
        if li == lines.start || matches!(self.doc().lines[li].kind, LineKind::TableDelimiter) {
            return EditPlan::None;
        }
        let r = self.line_range(li);
        let start = r.start.saturating_sub(1);
        EditPlan::edit(vec![TextEdit::new(start..r.end, "")], Selection::caret(start), EditKind::Other)
    }

    fn current_column(&self) -> Option<usize> {
        self.cell_at(self.sel().head).map(|(_, ci, _)| ci)
    }

    pub fn table_add_column(&self) -> EditPlan {
        let head = self.sel().head;
        let li = self.line_of(head);
        let Some((table, _)) = self.table_block(li) else { return EditPlan::None };
        let col = self.current_column().unwrap_or(0);
        let mut edits = Vec::new();
        for l in table.clone() {
            let pipes = self.row_pipes(l);
            let Some(&p) = pipes.get(col + 1) else { continue };
            let delimiter = matches!(self.doc().lines[l].kind, LineKind::TableDelimiter);
            edits.push(TextEdit::new(p + 1..p + 1, if delimiter { " --- |" } else { "     |" }));
        }
        let caret =
            self.reparse_table(&edits, table).cell_start(li, col + 1).unwrap_or_else(|| map_offset(head, &edits));
        self.clamped(edits, Selection::caret(caret), EditKind::Other)
    }

    pub fn table_delete_column(&self) -> EditPlan {
        let li = self.line_of(self.sel().head);
        let Some((table, cols)) = self.table_block(li) else { return EditPlan::None };
        if cols <= 1 {
            return EditPlan::None;
        }
        let col = self.current_column().unwrap_or(0);
        let mut edits = Vec::new();
        for l in table.clone() {
            let pipes = self.row_pipes(l);
            if col + 1 < pipes.len() {
                edits.push(TextEdit::new(pipes[col]..pipes[col + 1], ""));
            }
        }
        // (Without a cell there, the old line start, as Swift has it.)
        let caret = self
            .reparse_table(&edits, table)
            .cell_start(li, col.saturating_sub(1))
            .unwrap_or_else(|| self.line_range(li).start);
        self.clamped(edits, Selection::caret(caret), EditKind::Other)
    }

    // MARK: - Typing

    /// Type `typed` (a key press or IME commit) over the selection, with
    /// auto-pairing for single characters.
    pub fn type_text(&self, typed: &str, options: &EditOptions) -> EditPlan {
        if let Some(plan) = self.outline_type(typed, options) {
            return plan;
        }
        let sel = self.sel().range();
        // Only single ASCII characters (or what Swift holds equal to one)
        // pair, so a single scalar is all that needs looking at.
        if options.auto_pair
            && let Some(c) = single_char(typed)
        {
            let k = equiv(c);
            let next = self.scalar_after(sel.end).map(equiv);
            let prev = self.scalar_before(sel.start).map(equiv);
            let n = c.len_utf16();
            if !sel.is_empty()
                && let Some(close) = wrap_pair(c)
            {
                let inner = self.slice(sel.clone());
                return EditPlan::edit(
                    vec![TextEdit::new(sel.clone(), format!("{c}{inner}{close}"))],
                    Selection::new(sel.start + n, sel.end + n),
                    EditKind::Other,
                );
            }
            if k == '|' && options.editing && self.cell_at(sel.start).is_some() {
                return EditPlan::edit(
                    vec![TextEdit::new(sel.clone(), "\\|")],
                    Selection::caret(sel.start + 2),
                    EditKind::Typing,
                );
            }
            if sel.is_empty() && ")]}`".contains(k) && next == Some(k) {
                return EditPlan::select(Selection::caret(sel.end + 1));
            }
            let next_free = next.is_none_or(|x| x.is_whitespace() || ")]},.;:".contains(x));
            if sel.is_empty()
                && next_free
                && let Some(close) = closing_pair(k)
            {
                return EditPlan::edit(
                    vec![TextEdit::new(sel.clone(), format!("{c}{close}"))],
                    Selection::caret(sel.start + 1),
                    EditKind::Typing,
                );
            }
            if k == '`' && sel.is_empty() && next_free && prev != Some('`') {
                return EditPlan::edit(
                    vec![TextEdit::new(sel.clone(), "``")],
                    Selection::caret(sel.start + 1),
                    EditKind::Typing,
                );
            }
        }
        let t = typed.replace("\r\n", "\n");
        let caret = sel.start + u16len(&t);
        EditPlan::edit(vec![TextEdit::new(sel, t)], Selection::caret(caret), EditKind::Typing)
    }

    fn delete(&self, r: Range<usize>) -> EditPlan {
        let start = r.start;
        EditPlan::edit(vec![TextEdit::new(r, "")], Selection::caret(start), EditKind::Deleting)
    }

    // MARK: - Backspace and Delete

    pub fn backspace(&self, options: &EditOptions) -> EditPlan {
        let sel = self.sel().range();
        if !sel.is_empty() {
            return self.delete(sel);
        }
        let head = sel.start;
        if head == 0 {
            return EditPlan::None;
        }
        let li = self.line_of(head);
        let l = self.line(li);
        if let Some(plan) = self.outline_backspace(options) {
            return plan;
        }
        if let (LineKind::ListItem, Some(list)) = (&l.kind, &l.list)
            && head == list.prefix.end
        {
            return if let Some(task) = &list.task {
                self.delete(task.range.start..list.prefix.end)
            } else if !list.indent.is_empty() {
                self.outdent(li..li + 1, options)
            } else {
                self.delete(list.marker.start..list.prefix.end)
            };
        }
        if let Some(q) = &l.quote
            && head == q.range.end
            && l.list.is_none()
        {
            let replacement = if q.depth <= 1 { String::new() } else { ">".repeat(q.depth - 1) + " " };
            let caret = q.range.start + u16len(&replacement);
            return EditPlan::edit(
                vec![TextEdit::new(q.range.clone(), replacement)],
                Selection::caret(caret),
                EditKind::Deleting,
            );
        }
        if options.editing
            && let Some((_, ci, cells)) = self.cell_at(head)
            && cells[ci].start == head
        {
            return EditPlan::select(Selection::caret(head - 1)); // snapped by the view
        }
        if let (Some(p), Some(n)) = (self.scalar_before(head).map(equiv), self.scalar_after(head).map(equiv))
            && (closing_pair(p) == Some(n) || (p == '`' && n == '`'))
        {
            return self.delete(head - 1..head + 1);
        }
        self.delete(self.previous_boundary(head)..head)
    }

    pub fn delete_forward(&self, options: &EditOptions) -> EditPlan {
        let sel = self.sel().range();
        if !sel.is_empty() {
            return self.delete(sel);
        }
        let head = sel.start;
        if head >= self.len() {
            return EditPlan::None;
        }
        if options.editing
            && let Some((_, ci, cells)) = self.cell_at(head)
            && cells[ci].end == head
        {
            return EditPlan::select(Selection::caret(head + 1)); // snapped by the view
        }
        self.delete(head..self.next_boundary(head))
    }

    pub fn delete_word_left(&self) -> EditPlan {
        let sel = self.sel().range();
        if sel.is_empty() { self.delete(self.word_left(sel.start)..sel.start) } else { self.delete(sel) }
    }

    pub fn delete_word_right(&self) -> EditPlan {
        let sel = self.sel().range();
        if sel.is_empty() { self.delete(sel.start..self.word_right(sel.start)) } else { self.delete(sel) }
    }

    /// ⌘⌫: to the visual row start (`row_start`, from the layout); from
    /// there, to the line start.
    pub fn delete_to_line_start(&self, row_start: usize) -> EditPlan {
        let sel = self.sel().range();
        if !sel.is_empty() {
            return self.delete(sel);
        }
        let start = if row_start == sel.start { self.line_range(self.line_of(sel.start)).start } else { row_start };
        self.delete(start.min(sel.start)..sel.start)
    }

    /// ⌘⌦ / ⌃K: to the line end; at the end, join with the next line.
    pub fn delete_to_line_end(&self) -> EditPlan {
        let sel = self.sel().range();
        if !sel.is_empty() {
            return self.delete(sel);
        }
        let mut end = self.line_range(self.line_of(sel.start)).end.max(sel.start);
        if end == sel.start {
            end = (end + 1).min(self.len());
        }
        self.delete(sel.start..end)
    }

    // MARK: - Newline

    pub fn soft_newline(&self) -> EditPlan {
        let sel = self.sel().range();
        let caret = sel.start + 1;
        EditPlan::edit(vec![TextEdit::new(sel, "\n")], Selection::caret(caret), EditKind::Other)
    }

    fn replace(&self, sel: Range<usize>, s: String) -> EditPlan {
        let caret = sel.start + u16len(&s);
        EditPlan::edit(vec![TextEdit::new(sel, s)], Selection::caret(caret), EditKind::Other)
    }

    pub fn newline(&self, options: &EditOptions) -> EditPlan {
        let sel = self.sel().range();
        let head = sel.start;
        let li = self.line_of(head);
        let l = self.line(li);
        let quote = l.quote.as_ref().map(|q| self.slice(q.range.clone())).unwrap_or_default();

        if options.editing
            && let Some((_, ci, _)) = self.cell_at(head)
        {
            return self.table_next_row(li, Some(ci));
        }
        if let Some(plan) = self.newline_at_item_end(options) {
            return plan;
        }
        if let Some(plan) = self.outline_newline(options) {
            return plan;
        }
        if let (LineKind::ListItem, Some(list)) = (&l.kind, &l.list)
            && head >= list.prefix.end
        {
            let blank = is_blank(self.units(list.prefix.end..l.range.end));
            // An outline note has no lines outside blocks: an empty item at
            // the top makes another.
            if blank && sel.end >= l.range.end && !(options.outline && list.indent.is_empty()) {
                if !list.indent.is_empty() {
                    return self.outdent(li..li + 1, options);
                }
                let start = list.marker.start;
                return EditPlan::edit(
                    vec![TextEdit::new(start..l.range.end, "")],
                    Selection::caret(start),
                    EditKind::Other,
                );
            }
            let indent = self.slice(list.indent.clone());
            let mut marker = self.slice(list.marker.clone());
            if let Some(n) = list.ordered {
                let delim = marker.chars().next_back().unwrap_or('.');
                marker = format!("{}{delim}", n.saturating_add(1));
            }
            let task = if list.task.is_some() { "[ ] " } else { "" };
            let insert = format!("\n{quote}{indent}{marker} {task}");
            let caret = sel.start + u16len(&insert);
            // The siblings after the selection (Swift renumbered from the
            // caret's line, also lines the selection replaces, which made
            // overlapping edits).
            let last = self.line_of(sel.end);
            let mut edits = vec![TextEdit::new(sel, insert)];
            if let Some(n) = list.ordered {
                edits.extend(self.renumber_edits(last, list.level, n.saturating_add(2)));
            }
            return EditPlan::edit(edits, Selection::caret(caret), EditKind::Other);
        }
        let (is_code, open_fence) = match &l.kind {
            LineKind::Code => (true, false),
            LineKind::CodeFence { open: true, .. } => (true, true),
            _ => (false, false),
        };
        if is_code && l.quote.is_none() {
            let text = self.line_text(li);
            let ws = grapheme_prefix(&text, |g| g == " " || g == "\t");
            let unclosed = l
                .block
                .and_then(|b| self.doc().blocks.get(b))
                .is_some_and(|b| matches!(b.kind, BlockKind::Code { closed: false, .. }));
            if open_fence && unclosed && head == l.range.end {
                let fence = grapheme_prefix(&text[ws.len()..], |g| grapheme_is(g, '`') || grapheme_is(g, '~'));
                let insert = format!("\n{ws}\n{ws}{fence}");
                let caret = head + 1 + u16len(ws);
                return EditPlan::edit(vec![TextEdit::new(sel, insert)], Selection::caret(caret), EditKind::Other);
            }
            return self.replace(sel, format!("\n{ws}"));
        }
        if let Some(q) = &l.quote {
            let header = matches!(l.kind, LineKind::CalloutHeader { .. });
            let empty = is_blank(self.units(l.content.clone())) && !header;
            if empty && sel.end >= l.range.end && head >= q.range.end {
                return EditPlan::edit(
                    vec![TextEdit::new(q.range.start..l.range.end, "")],
                    Selection::caret(q.range.start),
                    EditKind::Other,
                );
            }
            return self.replace(sel, format!("\n{} ", ">".repeat(q.depth)));
        }
        if l.indent_level > 0 {
            let text = self.line_text(li);
            let ws = grapheme_prefix(&text, first_is_whitespace);
            return self.replace(sel, format!("\n{ws}"));
        }
        self.replace(sel, "\n".into())
    }

    /// Edits that renumber the ordered siblings after line `li`.
    pub(crate) fn renumber_edits(&self, li: usize, level: usize, start: u64) -> Vec<TextEdit> {
        let mut next = start;
        let mut edits = Vec::new();
        for l in self.doc().lines.iter().skip(li + 1) {
            if let (LineKind::ListItem, Some(m)) = (&l.kind, &l.list) {
                if m.level == level {
                    let Some(n) = m.ordered else { break };
                    if n != next {
                        let delim = self.slice(m.marker.clone()).chars().next_back().unwrap_or('.');
                        edits.push(TextEdit::new(m.marker.clone(), format!("{next}{delim}")));
                    }
                    next = next.saturating_add(1);
                    continue;
                }
                if m.level < level {
                    break;
                }
                continue;
            }
            if matches!(l.kind, LineKind::Blank) || l.indent_level > 0 {
                continue;
            }
            break;
        }
        edits
    }

    // MARK: - Indentation

    /// List items in `lines` plus the children of the last one.
    fn with_children(&self, lines: Range<usize>) -> Range<usize> {
        let doc = self.doc();
        let Some(level) = lines.end.checked_sub(1).and_then(|i| doc.lines.get(i)?.list.as_ref()).map(|m| m.level)
        else {
            return lines;
        };
        let mut end = lines.end;
        while let Some(l) = doc.lines.get(end) {
            if let Some(m) = &l.list {
                if m.level <= level {
                    break;
                }
            } else if matches!(l.kind, LineKind::Blank) || l.indent_level <= level {
                break;
            }
            end += 1;
        }
        lines.start..end
    }

    fn indent_point(&self, li: usize) -> usize {
        let l = self.line(li);
        l.quote.as_ref().map_or(l.range.start, |q| q.range.end)
    }

    fn indent(&self, lines: Range<usize>, options: &EditOptions) -> EditPlan {
        let edits: Vec<TextEdit> = lines
            .map(|li| {
                let at = self.indent_point(li);
                TextEdit::new(at..at, options.indent_unit.clone())
            })
            .collect();
        let selection = map_selection(self.sel(), &edits);
        EditPlan::edit(edits, selection, EditKind::Other)
    }

    fn outdent(&self, lines: Range<usize>, options: &EditOptions) -> EditPlan {
        let width = if options.indent_unit == "\t" { 4 } else { options.indent_unit.graphemes(true).count() };
        let mut edits = Vec::new();
        for li in lines {
            let at = self.indent_point(li);
            let rest = self.slice(at..self.line(li).range.end);
            let n = if rest.starts_with('\t') {
                1
            } else {
                rest.graphemes(true).take(width).take_while(|g| *g == " ").count()
            };
            if n > 0 {
                edits.push(TextEdit::new(at..at + n, ""));
            }
        }
        if edits.is_empty() {
            return EditPlan::None;
        }
        let selection = map_selection(self.sel(), &edits);
        EditPlan::edit(edits, selection, EditKind::Other)
    }

    pub fn tab(&self, options: &EditOptions) -> EditPlan {
        let sel = self.sel().range();
        if options.editing
            && let Some((li, ci, cells)) = self.cell_at(sel.start)
        {
            if ci + 1 < cells.len() {
                return EditPlan::select(Selection::caret(cells[ci + 1].end));
            }
            return self.table_next_row(li, None);
        }
        let lines = self.selected_lines();
        let listed = self.line(lines.start).list.is_some();
        if listed || lines.len() > 1 {
            return self.indent(if listed { self.with_children(lines) } else { lines }, options);
        }
        let t = options.indent_unit.clone();
        let caret = sel.start + u16len(&t);
        EditPlan::edit(vec![TextEdit::new(sel, t)], Selection::caret(caret), EditKind::Typing)
    }

    pub fn shift_tab(&self, options: &EditOptions) -> EditPlan {
        let sel = self.sel().range();
        if options.editing
            && let Some((li, ci, cells)) = self.cell_at(sel.start)
        {
            if ci > 0 {
                return EditPlan::select(Selection::caret(cells[ci - 1].end));
            }
            if li > 0 {
                return EditPlan::select(Selection::caret(self.line_range(li).start.saturating_sub(1))); // snapped by the view
            }
            return EditPlan::None;
        }
        let lines = self.selected_lines();
        let lines = if self.line(lines.start).list.is_some() { self.with_children(lines) } else { lines };
        self.outdent(lines, options)
    }

    // MARK: - Formatting

    /// The units at `r` are `marker` (as Swift compares strings).
    fn units_are(&self, r: Range<usize>, marker: &str) -> bool {
        let u = self.units(r.clone());
        u.len() == r.len()
            && u.iter().zip(marker.chars()).all(|(&x, m)| char::from_u32(x as u32).is_some_and(|c| equiv(c) == m))
    }

    fn toggle_inline(&self, marker: &str, is_kind: impl Fn(&InlineKind) -> bool) -> EditPlan {
        let s = self.sel();
        let sel = s.range();
        let l = self.line(self.line_of(sel.start));
        if let Some(inline) =
            l.inlines.iter().find(|i| is_kind(&i.kind) && i.content.start <= sel.start && sel.end <= i.content.end)
        {
            let edits: Vec<TextEdit> = inline.marks.iter().map(|m| TextEdit::new(m.clone(), "")).collect();
            let selection = map_selection(s, &edits);
            return EditPlan::edit(edits, selection, EditKind::Other);
        }
        let n = marker.len();
        if sel.start >= n
            && self.units_are(sel.start - n..sel.start, marker)
            && sel.end + n <= self.len()
            && self.units_are(sel.end..sel.end + n, marker)
        {
            let edits = vec![TextEdit::new(sel.start - n..sel.start, ""), TextEdit::new(sel.end..sel.end + n, "")];
            return EditPlan::edit(edits, Selection::new(sel.start - n, sel.end - n), EditKind::Other);
        }
        let edits = vec![TextEdit::new(sel.start..sel.start, marker), TextEdit::new(sel.end..sel.end, marker)];
        let selection = if s.is_reversed() {
            Selection::new(sel.end + n, sel.start + n)
        } else {
            Selection::new(sel.start + n, sel.end + n)
        };
        EditPlan::edit(edits, selection, EditKind::Other)
    }

    pub fn bold(&self) -> EditPlan {
        self.toggle_inline("**", |k| matches!(k, InlineKind::Strong))
    }

    pub fn italic(&self) -> EditPlan {
        self.toggle_inline("*", |k| matches!(k, InlineKind::Emphasis))
    }

    pub fn strikethrough(&self) -> EditPlan {
        self.toggle_inline("~~", |k| matches!(k, InlineKind::Strike))
    }

    pub fn highlight(&self) -> EditPlan {
        self.toggle_inline("==", |k| matches!(k, InlineKind::Highlight))
    }

    pub fn inline_code(&self) -> EditPlan {
        self.toggle_inline("`", |k| matches!(k, InlineKind::Code))
    }

    pub fn insert_link(&self) -> EditPlan {
        let sel = self.sel().range();
        let selected = self.slice(sel.clone());
        if is_url(&selected) {
            let caret = sel.start + 1;
            return EditPlan::edit(
                vec![TextEdit::new(sel, format!("[]({selected})"))],
                Selection::caret(caret),
                EditKind::Other,
            );
        }
        let caret = if selected.is_empty() { sel.start + 1 } else { sel.start + u16len(&selected) + 3 };
        EditPlan::edit(vec![TextEdit::new(sel, format!("[{selected}]()"))], Selection::caret(caret), EditKind::Other)
    }

    /// Heading 1…6, or body text for level 0.
    pub fn set_heading(&self, level: usize) -> EditPlan {
        let level = level.min(6);
        let hashes = if level == 0 { String::new() } else { "#".repeat(level) + " " };
        let mut edits = Vec::new();
        for li in self.selected_lines() {
            let l = self.line(li);
            match &l.kind {
                LineKind::Heading { level: current, marker, .. } => {
                    edits.push(TextEdit::new(marker.clone(), if *current == level { "" } else { &hashes }));
                }
                LineKind::Paragraph | LineKind::Blank if level > 0 => {
                    edits.push(TextEdit::new(l.content.start..l.content.start, hashes.clone()));
                }
                _ => {}
            }
        }
        if edits.is_empty() {
            return EditPlan::None;
        }
        let selection = map_selection(self.sel(), &edits);
        EditPlan::edit(edits, selection, EditKind::Other)
    }

    /// Bulleted List: the selected lines become list items, or stop being
    /// ones when they all are.
    pub fn toggle_list(&self) -> EditPlan {
        let lines = self.selected_lines();
        let single = lines.len() == 1;
        let all_items = lines.clone().all(|li| match self.line(li).kind {
            LineKind::ListItem => true,
            LineKind::Blank => !single,
            _ => false,
        });
        let mut edits = Vec::new();
        for li in lines {
            let l = self.line(li);
            match &l.kind {
                LineKind::ListItem if all_items => {
                    if let Some(list) = &l.list {
                        edits.push(TextEdit::new(list.marker.start..list.prefix.end, ""));
                    }
                }
                LineKind::Paragraph if !all_items => {
                    edits.push(TextEdit::new(l.content.start..l.content.start, "- "));
                }
                LineKind::Blank if !all_items && single => {
                    edits.push(TextEdit::new(l.content.start..l.content.start, "- "));
                }
                _ => {}
            }
        }
        if edits.is_empty() {
            return EditPlan::None;
        }
        let selection = map_selection(self.sel(), &edits);
        EditPlan::edit(edits, selection, EditKind::Other)
    }

    // MARK: - Tasks

    /// The edit that checks off or reopens the task on line `li`. Tasks with
    /// dates or a recurrence behave as in the Obsidian Tasks plugin: they get
    /// a done date, and a recurring one gets its next occurrence above.
    pub fn toggle_task_edit(&self, li: usize, today: LocalDate) -> Option<TextEdit> {
        let r = self.line_range(li);
        let mut task = TaskLine::parse(&self.slice(r.clone()))?;
        if task.task().is_open() {
            let done = task.complete(today);
            let lines: Vec<String> = [done.next, done.line].into_iter().flatten().collect();
            return Some(TextEdit::new(r, lines.join("\n")));
        }
        task.reopen();
        Some(TextEdit::new(r, task.into_text()))
    }

    /// ⌘L / ⌘↩: toggle the task on every selected line, or make the line one.
    pub fn toggle_task(&self, options: &EditOptions) -> EditPlan {
        let mut edits = Vec::new();
        for li in self.selected_lines() {
            let l = self.line(li);
            match &l.kind {
                LineKind::ListItem => {
                    let Some(list) = &l.list else { continue };
                    if let Some(task) = &list.task {
                        if let Some(e) = self.toggle_task_edit(li, options.today) {
                            edits.push(e);
                        } else {
                            let next = if task.is_checked() { " " } else { "x" };
                            edits.push(TextEdit::new(task.range.start + 1..task.range.start + 2, next));
                        }
                    } else {
                        let at = list.marker.end;
                        let gap_empty = at == list.prefix.end;
                        let insert = if gap_empty { " [ ]" } else { "[ ] " };
                        let pos = if gap_empty { at } else { list.prefix.end };
                        edits.push(TextEdit::new(pos..pos, insert));
                    }
                }
                LineKind::Blank | LineKind::Paragraph => {
                    edits.push(TextEdit::new(l.content.start..l.content.start, "- [ ] "));
                }
                _ => {}
            }
        }
        if edits.is_empty() {
            return EditPlan::None;
        }
        let selection = map_selection(self.sel(), &edits);
        EditPlan::edit(edits, selection, EditKind::Other)
    }

    /// A click on the checkbox at `box_start` (the `[`).
    pub fn click_checkbox(&self, box_start: usize, options: &EditOptions) -> EditPlan {
        let li = self.line_of(box_start);
        let edit = match self.toggle_task_edit(li, options.today) {
            Some(e) => e,
            None => {
                if box_start + 1 >= self.len() {
                    return EditPlan::None;
                }
                let checked = self.char_at(box_start + 1) != Some(SPACE);
                TextEdit::new(box_start + 1..box_start + 2, if checked { " " } else { "x" })
            }
        };
        let edits = vec![edit];
        let selection = map_selection(self.sel(), &edits);
        EditPlan::edit(edits, selection, EditKind::Other)
    }

    // MARK: - Lines

    pub fn move_line_up(&self) -> EditPlan {
        let (lines, block) = self.lines_block();
        if lines.start == 0 {
            return EditPlan::None;
        }
        let prev = self.line_range(lines.start - 1);
        let shift = prev.len() + 1;
        let s = self.sel();
        let text = format!("{}\n{}", self.slice(block.clone()), self.slice(prev.clone()));
        EditPlan::edit(
            vec![TextEdit::new(prev.start..block.end, text)],
            Selection::new(s.anchor.saturating_sub(shift), s.head.saturating_sub(shift)),
            EditKind::Other,
        )
    }

    pub fn move_line_down(&self) -> EditPlan {
        let (lines, block) = self.lines_block();
        if lines.end >= self.line_count() {
            return EditPlan::None;
        }
        let next = self.line_range(lines.end);
        let shift = next.len() + 1;
        let s = self.sel();
        let text = format!("{}\n{}", self.slice(next.clone()), self.slice(block.clone()));
        // A selection ending at the next line's start would land past the
        // end when that line is the last (Swift's views clamp it there).
        self.clamped(
            vec![TextEdit::new(block.start..next.end, text)],
            Selection::new(s.anchor + shift, s.head + shift),
            EditKind::Other,
        )
    }

    pub fn duplicate_line(&self) -> EditPlan {
        let (_, block) = self.lines_block();
        let t = self.slice(block.clone());
        let shift = u16len(&t) + 1;
        let s = self.sel();
        EditPlan::edit(
            vec![TextEdit::new(block.end..block.end, format!("\n{t}"))],
            Selection::new(s.anchor + shift, s.head + shift),
            EditKind::Other,
        )
    }

    pub fn delete_line(&self) -> EditPlan {
        let (_, block) = self.lines_block();
        let len = self.len();
        let range = if block.end < len { block.start..block.end + 1 } else { block.start.saturating_sub(1)..block.end };
        let caret = range.start.min(len.saturating_sub(range.len()));
        EditPlan::edit(vec![TextEdit::new(range, "")], Selection::caret(caret), EditKind::Other)
    }

    // MARK: - Clipboard

    /// What Copy puts on the clipboard: the selection, or the current line
    /// with its newline.
    pub fn copy_text(&self) -> String {
        let sel = self.sel().range();
        if sel.is_empty() {
            return self.slice(self.line_range(self.line_of(sel.start))) + "\n";
        }
        self.slice(sel)
    }

    /// Cut: the text to copy, and the edit.
    pub fn cut(&self) -> (String, EditPlan) {
        let sel = self.sel();
        (self.copy_text(), if sel.is_empty() { self.delete_line() } else { self.delete(sel.range()) })
    }

    /// Paste text (CRLF → LF). A URL pasted over a single-line selection that
    /// isn't one makes a link; `plain` (Paste and Match Style) never does.
    pub fn paste(&self, pasted: &str, plain: bool) -> EditPlan {
        let sel = self.sel().range();
        let t = pasted.replace("\r\n", "\n");
        let selected = self.slice(sel.clone());
        if !plain && !selected.is_empty() && is_url(&t) && !is_url(&selected) && !selected.contains('\n') {
            let insert = format!("[{selected}]({})", trim_ws_nl(&t));
            return self.replace(sel, insert);
        }
        self.replace(sel, t)
    }

    // MARK: - Case

    /// Make Upper/Lower Case, Capitalize: the selection, or the word at the
    /// caret.
    pub fn change_case(&self, change: CaseChange) -> EditPlan {
        let s = self.sel();
        let mut r = s.range();
        if r.is_empty() {
            let at = r.start;
            let Some(w) =
                self.words(self.line_range(self.line_of(at))).into_iter().find(|w| w.start <= at && at <= w.end)
            else {
                return EditPlan::None;
            };
            r = w;
        }
        let src = self.slice(r.clone());
        // Scalar by scalar, as Swift's `uppercased()` (no final sigma).
        let out: String = match change {
            CaseChange::Upper => src.chars().flat_map(char::to_uppercase).collect(),
            CaseChange::Lower => src.chars().flat_map(char::to_lowercase).collect(),
            CaseChange::Capitalize => {
                let mut result = String::with_capacity(src.len());
                let mut start = true;
                for g in src.graphemes(true) {
                    if start && first_is_letter_or_number(g) {
                        result.extend(g.chars().flat_map(char::to_uppercase));
                        start = false;
                    } else {
                        result.extend(g.chars().flat_map(char::to_lowercase));
                        if first_is_whitespace(g) || g == "-" {
                            start = true;
                        }
                    }
                }
                result
            }
        };
        if out == src {
            return EditPlan::None;
        }
        let n = u16len(&out);
        let selection = if s.is_empty() {
            Selection::caret(s.head.min(r.start + n))
        } else if s.is_reversed() {
            Selection::new(r.start + n, r.start)
        } else {
            Selection::new(r.start, r.start + n)
        };
        EditPlan::edit(vec![TextEdit::new(r, out)], selection, EditKind::Other)
    }
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;

    use super::*;
    use crate::{Command, EditOptions};

    thread_local! {
        /// Parse the whole edited text, as Swift does.
        pub(super) static FULL_REPARSE: Cell<bool> = const { Cell::new(false) };
        /// How often the table alone was parsed.
        pub(super) static REGION_PARSES: Cell<usize> = const { Cell::new(0) };
    }

    /// Table commands plan the same with the table parsed alone as with the
    /// whole text parsed again, wherever the table stands.
    #[test]
    fn a_table_reparses_alone_as_in_the_whole_text() {
        let tables = [
            "| a | b |\n| - | - |\n| c | d |",
            "| a | b |\n|:-:|--:|",
            "a | b\n--|--\nc | d\ne",
            "| x \\| y | z |\n| --- | --- |\n| %% | $$ |\n| %%a | b$$ |",
            "| 😀 | e\u{301} |\r\n| - | - |\r\n| \u{FFFD} | 🇺🇦 |",
            "|a|\n|-|\n|b|\n|c|",
            "| a | b |\n| - | - |\n| c |\n| d | e | f |",
        ];
        let around = [
            ("", ""),
            ("text\n", "\nafter"),
            ("text\n\n", "\n\n- item"),
            ("- item\n", "\n"),
            ("- item\n  ", "\n  more"),
            ("> quote\n", "\n> again"),
            ("%% open\n", "\nclose %%"),
            ("$$\nx\n$$\n", ""),
            ("```\ncode\n```\n", "\n```"),
            ("---\ntags: [a]\n---\n", "\n| not | a |"),
            ("# H\n", "\nx | y"),
            ("1. a\n", "\n2. b"),
        ];
        let options = EditOptions::new(LocalDate::new(2026, 11, 16).expect("a date"));
        let commands = [
            Command::Newline,
            Command::Indent,
            Command::Outdent,
            Command::TableAddRow,
            Command::TableAddColumn,
            Command::TableDeleteColumn,
        ];
        let mut checked = 0;
        for t in tables {
            for (before, after) in around {
                let text = format!("{before}{t}{after}");
                // U+FFFD stands for a lone surrogate.
                let units: Vec<u16> = text.encode_utf16().map(|u| if u == 0xFFFD { 0xD83D } else { u }).collect();
                let start = before.encode_utf16().count();
                for at in start..=start + t.encode_utf16().count() {
                    let model = TextModel::from_utf16(units.clone(), Selection::caret(at));
                    for c in &commands {
                        FULL_REPARSE.set(false);
                        let alone = model.run(c, &options);
                        FULL_REPARSE.set(true);
                        let whole = model.run(c, &options);
                        FULL_REPARSE.set(false);
                        assert_eq!(alone, whole, "{c:?} at {at} in {text:?}");
                        checked += 1;
                    }
                }
            }
        }
        // And mutated tables: pipes, dashes, colons, escapes, spaces and line
        // breaks dropped in at random.
        let mut seed: u64 =
            std::env::var("KONIJN_FUZZ_SEED").ok().and_then(|s| s.parse().ok()).unwrap_or(0x2545_F491_4F6C_DD1D);
        let mut next = move |n: usize| {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            (seed % n.max(1) as u64) as usize
        };
        let bits = [
            "|", "-", ":", "\\", " ", "\n", "\n\n", "x", "%%", "$$", "```", "> ", "- ", "#", "| - |", "---", "=", "\t",
            "\r",
        ];
        let rounds = std::env::var("KONIJN_FUZZ_ROUNDS").ok().and_then(|s| s.parse().ok()).unwrap_or(4000);
        for _ in 0..rounds {
            let (before, after) = around[next(around.len())];
            let mut t: Vec<u16> = tables[next(tables.len())].encode_utf16().collect();
            for _ in 0..next(4) {
                let at = next(t.len() + 1);
                let bit: Vec<u16> = bits[next(bits.len())].encode_utf16().collect();
                t.splice(at..at, bit);
            }
            let mut units: Vec<u16> = before.encode_utf16().collect();
            let start = units.len();
            units.extend(&t);
            units.extend(after.encode_utf16());
            let at = start + next(t.len() + 1);
            let model = TextModel::from_utf16(units.clone(), Selection::caret(at));
            let c = &commands[next(commands.len())];
            FULL_REPARSE.set(false);
            let alone = model.run(c, &options);
            FULL_REPARSE.set(true);
            let whole = model.run(c, &options);
            FULL_REPARSE.set(false);
            assert_eq!(alone, whole, "{c:?} at {at} in {:?}", String::from_utf16_lossy(&units));
            checked += 1;
        }
        assert!(checked > 1000);
        // Most edits were checked against a table parsed alone.
        assert!(REGION_PARSES.get() > checked / 4, "{} of {checked}", REGION_PARSES.get());
    }
}
