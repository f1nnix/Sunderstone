//! Editing commands: caret movement, smart lists, tables, formatting.

use std::ops::Range;

use gpui::{ClipboardEntry, ClipboardItem, Context, Pixels, Window, point, px};
use safire_markdown::{InlineKind, Line, LineKind};
use unicode_segmentation::UnicodeSegmentation;

use super::buffer::{EditKind, Selection};
use super::layout::Bias;
use super::*;

/// Shift an offset through edits given in pre-edit coordinates. An offset
/// inside a replaced range moves to the end of the replacement; insertions
/// exactly at the offset push it right.
pub(super) fn map_offset(offset: usize, edits: &[(Range<usize>, String)]) -> usize {
    let mut delta: isize = 0;
    for (r, s) in edits {
        if r.end <= offset {
            delta += s.len() as isize - r.len() as isize;
        } else if r.start < offset {
            delta += r.start as isize + s.len() as isize - offset as isize;
        }
    }
    (offset as isize + delta).max(0) as usize
}

fn closing_pair(c: char) -> Option<char> {
    match c {
        '(' => Some(')'),
        '[' => Some(']'),
        '{' => Some('}'),
        _ => None,
    }
}

fn wrap_pair(c: char) -> Option<char> {
    match c {
        '*' | '_' | '~' | '=' | '`' | '"' => Some(c),
        '(' => Some(')'),
        '[' => Some(']'),
        '{' => Some('}'),
        _ => None,
    }
}

fn is_url(s: &str) -> bool {
    let s = s.trim();
    (s.starts_with("http://") || s.starts_with("https://")) && !s.contains(char::is_whitespace)
}

impl Editor {
    fn line(&self, ix: usize) -> Line {
        self.doc.lines[ix.min(self.doc.lines.len() - 1)].clone()
    }

    fn char_before(&self, offset: usize) -> Option<char> {
        self.buffer.text()[..offset].chars().next_back()
    }

    fn char_after(&self, offset: usize) -> Option<char> {
        self.buffer.text()[offset..].chars().next()
    }

    fn prev_boundary(&self, offset: usize) -> usize {
        let text = self.buffer.text();
        let start = offset.saturating_sub(64);
        let start = (0..=start).rev().find(|i| text.is_char_boundary(*i)).unwrap_or(0);
        text[start..offset]
            .grapheme_indices(true)
            .next_back()
            .map(|(i, _)| start + i)
            .unwrap_or(0)
    }

    fn next_boundary(&self, offset: usize) -> usize {
        let text = self.buffer.text();
        text[offset..]
            .grapheme_indices(true)
            .nth(1)
            .map(|(i, _)| offset + i)
            .unwrap_or(text.len())
    }

    fn word_left(&self, offset: usize) -> usize {
        let text = self.buffer.text();
        let mut last = 0;
        for (i, w) in text[..offset].split_word_bound_indices() {
            if w.chars().any(|c| c.is_alphanumeric()) {
                last = i;
            }
        }
        // Stop at the start of the line when crossing it.
        let line_start = self.buffer.line_range(self.buffer.line_of(offset)).start;
        if offset > line_start && last < line_start { line_start } else { last }
    }

    fn word_right(&self, offset: usize) -> usize {
        let text = self.buffer.text();
        let line_end = self.buffer.line_range(self.buffer.line_of(offset)).end;
        for (i, w) in text[offset..].split_word_bound_indices() {
            let end = offset + i + w.len();
            if offset + i >= line_end && offset < line_end {
                return line_end;
            }
            if w.chars().any(|c| c.is_alphanumeric()) {
                return end;
            }
        }
        text.len()
    }

    fn snap(&self, offset: usize, forward: bool) -> usize {
        match &self.layout {
            Some(layout) if self.mode == Mode::Editing => {
                layout.snap(offset, forward, self.buffer.line_of(offset))
            }
            _ => offset,
        }
    }

    fn move_to(&mut self, offset: usize, select: bool, cx: &mut Context<Self>) {
        self.goal_x = None;
        let selection = if select {
            Selection::new(self.selection.anchor, offset)
        } else {
            Selection::caret(offset)
        };
        self.set_selection(selection, cx);
    }

    fn horizontal(&mut self, forward: bool, select: bool, cx: &mut Context<Self>) {
        let sel = self.selection;
        if !select && !sel.is_empty() {
            let r = sel.range();
            self.move_to(if forward { r.end } else { r.start }, false, cx);
            return;
        }
        let target = if forward {
            self.snap(self.next_boundary(sel.head), true)
        } else {
            self.snap(self.prev_boundary(sel.head), false)
        };
        self.move_to(target, select, cx);
    }

    /// Move the caret one visual row (or `distance`) up or down, keeping the
    /// goal column. Returns `true` when moving up from the first row.
    fn vertical(&mut self, down: bool, select: bool, distance: Pixels, cx: &mut Context<Self>) -> bool {
        let Some(layout) = self.layout.clone() else { return false };
        if !select && !self.selection.is_empty() && distance == px(0.) {
            let r = self.selection.range();
            let target = if down { r.end } else { r.start };
            self.selection = Selection::caret(target);
        }
        let head = self.selection.head;
        let line_ix = self.buffer.line_of(head);
        let Some(caret) = layout.caret_bounds(line_ix, head) else { return false };
        let Some((row_top, row_bottom, box_top, box_bottom)) = layout.row_span(line_ix, head) else { return false };
        let x = self.goal_x.unwrap_or(caret.left());

        // Probe just past the current row. Padding around the text (headings,
        // callout headers, code blocks, table cells) belongs to the line we
        // are leaving, so step over it instead of landing back on this row.
        let mut y = if down { row_bottom + distance + px(0.5) } else { row_top - distance - px(0.5) };
        if let Some(current) = layout.lines.get(line_ix) {
            if !down && y < box_top && y >= current.y {
                y = current.y - px(0.5);
            } else if down && y >= box_bottom && y < current.y + current.height {
                y = current.y + current.height + px(0.5);
            }
        }
        let mut hit_top = false;
        let mut guard = layout.lines.len() + 2;
        let target = loop {
            guard = guard.saturating_sub(1);
            if y < px(0.) || guard == 0 {
                hit_top = !down;
                break 0;
            }
            if y >= layout.height {
                break self.buffer.len();
            }
            let li = layout.line_at_y(y);
            // The space between lines (above a heading, around tables, code
            // and callouts) belongs to the line below it: going up from that
            // line, step over it to the nearest line above.
            if !down && li >= line_ix && y < layout.lines[line_ix].y {
                match (0..line_ix).rev().find(|&i| layout.lines[i].height > px(0.5)) {
                    Some(above) => {
                        y = layout.lines[above].y + layout.lines[above].height - px(0.5);
                        continue;
                    }
                    None => {
                        hit_top = true;
                        break 0;
                    }
                }
            }
            let line = &layout.lines[li];
            let usable = line.text.is_some() || line.cells.iter().any(|c| c.editable);
            if !usable || line.height <= px(0.5) {
                y = if down { line.y + line.height + px(0.5) } else { line.y - px(0.5) };
                continue;
            }
            let off = layout.offset_at(point(x, y), Bias::Right);
            break off;
        };
        let selection = if select { Selection::new(self.selection.anchor, target) } else { Selection::caret(target) };
        self.set_selection(selection, cx);
        self.goal_x = Some(x);
        hit_top && distance == px(0.)
    }

    fn row_edge(&self, offset: usize, end: bool) -> usize {
        let line_ix = self.buffer.line_of(offset);
        let line_range = self.buffer.line_range(line_ix);
        let Some(layout) = &self.layout else {
            return if end { line_range.end } else { line_range.start };
        };
        let Some(line) = layout.lines.get(line_ix) else { return offset };
        let tb = line
            .cells
            .iter()
            .find(|c| c.contains_offset(offset))
            .or(line.text.as_ref());
        let Some(tb) = tb else {
            return if end { line_range.end } else { line_range.start };
        };
        let disp = tb.map.to_display(offset);
        let starts = tb.row_starts();
        let row = starts.iter().rposition(|s| *s <= disp).unwrap_or(0);
        if end {
            let mut d = starts.get(row + 1).copied().unwrap_or(tb.len());
            if row + 1 < starts.len() && d > 0
                && let Some(shaped) = &tb.shaped
                    && shaped.text[..d].ends_with(' ')
                {
                    d -= 1;
                }
            tb.map.to_buffer(d, Bias::Left).min(line_range.end).max(offset.min(line_range.end))
        } else {
            let start = tb.map.to_buffer(starts[row], Bias::Right).max(line_range.start);
            if self.mode == Mode::Editing
                && row == 0
                && start == offset
                && let Some(list) = &self.line(line_ix).list
            {
                // Second press: jump before the list marker.
                return list.prefix.start.max(line_range.start);
            }
            start
        }
    }

    // -- Movement actions ---------------------------------------------------

    pub(super) fn move_left(&mut self, _: &MoveLeft, _: &mut Window, cx: &mut Context<Self>) {
        self.horizontal(false, false, cx);
    }
    pub(super) fn move_right(&mut self, _: &MoveRight, _: &mut Window, cx: &mut Context<Self>) {
        self.horizontal(true, false, cx);
    }
    pub(super) fn select_left(&mut self, _: &SelectLeft, _: &mut Window, cx: &mut Context<Self>) {
        self.horizontal(false, true, cx);
    }
    pub(super) fn select_right(&mut self, _: &SelectRight, _: &mut Window, cx: &mut Context<Self>) {
        self.horizontal(true, true, cx);
    }
    /// Reading view has no caret: navigation keys scroll instead.
    fn reading_scroll(&mut self, delta: Pixels, cx: &mut Context<Self>) -> bool {
        if self.mode != Mode::Reading {
            return false;
        }
        self.scroll_y = (self.scroll_y + delta).clamp(px(0.), self.max_scroll());
        cx.notify();
        true
    }

    fn page_height(&self) -> Pixels {
        self.bounds.map(|b| b.size.height * 0.85).unwrap_or(px(400.))
    }

    pub(super) fn move_up(&mut self, _: &MoveUp, window: &mut Window, cx: &mut Context<Self>) {
        let line = self.style.line_height * 2.;
        if self.reading_scroll(-line, cx) {
            return;
        }
        if let Some(c) = &mut self.completion {
            c.selected = c.selected.checked_sub(1).unwrap_or(c.items.len() - 1);
            cx.notify();
            return;
        }
        let first_row = self.selection.is_empty() && self.at_first_row();
        let hit_top = self.vertical(false, false, px(0.), cx);
        // Up from the first row moves into the title, like Obsidian.
        if hit_top && first_row {
            self.focus_title_end(window, cx);
        }
    }

    fn at_first_row(&self) -> bool {
        let Some(layout) = &self.layout else { return false };
        let head = self.selection.head;
        let Some((row_top, _, _, _)) = layout.row_span(self.buffer.line_of(head), head) else { return false };
        !layout.lines.iter().any(|l| l.y + l.height <= row_top && l.height > px(0.5) && (l.text.is_some() || l.cells.iter().any(|c| c.editable)))
    }
    pub(super) fn move_down(&mut self, _: &MoveDown, _: &mut Window, cx: &mut Context<Self>) {
        let line = self.style.line_height * 2.;
        if self.reading_scroll(line, cx) {
            return;
        }
        if let Some(c) = &mut self.completion {
            c.selected = (c.selected + 1) % c.items.len();
            cx.notify();
            return;
        }
        let _ = self.vertical(true, false, px(0.), cx);
    }
    pub(super) fn select_up(&mut self, _: &SelectUp, _: &mut Window, cx: &mut Context<Self>) {
        let _ = self.vertical(false, true, px(0.), cx);
    }
    pub(super) fn select_down(&mut self, _: &SelectDown, _: &mut Window, cx: &mut Context<Self>) {
        let _ = self.vertical(true, true, px(0.), cx);
    }
    pub(super) fn page_up(&mut self, _: &PageUp, _: &mut Window, cx: &mut Context<Self>) {
        if self.reading_scroll(-self.page_height(), cx) {
            return;
        }
        let h = self.bounds.map(|b| b.size.height * 0.85).unwrap_or(px(400.));
        let _ = self.vertical(false, false, h, cx);
    }
    pub(super) fn page_down(&mut self, _: &PageDown, _: &mut Window, cx: &mut Context<Self>) {
        if self.reading_scroll(self.page_height(), cx) {
            return;
        }
        let h = self.bounds.map(|b| b.size.height * 0.85).unwrap_or(px(400.));
        let _ = self.vertical(true, false, h, cx);
    }
    pub(super) fn select_page_up(&mut self, _: &SelectPageUp, _: &mut Window, cx: &mut Context<Self>) {
        let h = self.bounds.map(|b| b.size.height * 0.85).unwrap_or(px(400.));
        let _ = self.vertical(false, true, h, cx);
    }
    pub(super) fn select_page_down(&mut self, _: &SelectPageDown, _: &mut Window, cx: &mut Context<Self>) {
        let h = self.bounds.map(|b| b.size.height * 0.85).unwrap_or(px(400.));
        let _ = self.vertical(true, true, h, cx);
    }
    pub(super) fn move_word_left(&mut self, _: &MoveWordLeft, _: &mut Window, cx: &mut Context<Self>) {
        let t = self.snap(self.word_left(self.selection.head), false);
        self.move_to(t, false, cx);
    }
    pub(super) fn move_word_right(&mut self, _: &MoveWordRight, _: &mut Window, cx: &mut Context<Self>) {
        let t = self.snap(self.word_right(self.selection.head), true);
        self.move_to(t, false, cx);
    }
    pub(super) fn select_word_left(&mut self, _: &SelectWordLeft, _: &mut Window, cx: &mut Context<Self>) {
        let t = self.word_left(self.selection.head);
        self.move_to(t, true, cx);
    }
    pub(super) fn select_word_right(&mut self, _: &SelectWordRight, _: &mut Window, cx: &mut Context<Self>) {
        let t = self.word_right(self.selection.head);
        self.move_to(t, true, cx);
    }
    pub(super) fn move_line_start(&mut self, _: &MoveLineStart, _: &mut Window, cx: &mut Context<Self>) {
        let t = self.row_edge(self.selection.head, false);
        self.move_to(t, false, cx);
    }
    pub(super) fn move_line_end(&mut self, _: &MoveLineEnd, _: &mut Window, cx: &mut Context<Self>) {
        let t = self.row_edge(self.selection.head, true);
        self.move_to(t, false, cx);
    }
    pub(super) fn select_line_start(&mut self, _: &SelectLineStart, _: &mut Window, cx: &mut Context<Self>) {
        let t = self.row_edge(self.selection.head, false);
        self.move_to(t, true, cx);
    }
    pub(super) fn select_line_end(&mut self, _: &SelectLineEnd, _: &mut Window, cx: &mut Context<Self>) {
        let t = self.row_edge(self.selection.head, true);
        self.move_to(t, true, cx);
    }
    pub(super) fn move_doc_start(&mut self, _: &MoveDocStart, _: &mut Window, cx: &mut Context<Self>) {
        if self.reading_scroll(px(-1e7), cx) {
            return;
        }
        self.move_to(0, false, cx);
    }
    pub(super) fn move_doc_end(&mut self, _: &MoveDocEnd, _: &mut Window, cx: &mut Context<Self>) {
        if self.reading_scroll(px(1e7), cx) {
            return;
        }
        let end = self.buffer.len();
        self.move_to(end, false, cx);
    }
    pub(super) fn select_doc_start(&mut self, _: &SelectDocStart, _: &mut Window, cx: &mut Context<Self>) {
        self.move_to(0, true, cx);
    }
    pub(super) fn select_doc_end(&mut self, _: &SelectDocEnd, _: &mut Window, cx: &mut Context<Self>) {
        let end = self.buffer.len();
        self.move_to(end, true, cx);
    }
    pub(super) fn select_all(&mut self, _: &SelectAll, _: &mut Window, cx: &mut Context<Self>) {
        let end = self.buffer.len();
        self.set_selection(Selection::new(0, end), cx);
    }

    // -- Typing -------------------------------------------------------------

    fn table_cell_at(&self, offset: usize) -> Option<(usize, usize, Vec<Range<usize>>)> {
        let li = self.buffer.line_of(offset);
        let line = self.doc.lines.get(li)?;
        if let LineKind::TableRow { cells, .. } = &line.kind {
            let ci = cells.iter().position(|c| c.start <= offset && offset <= c.end)?;
            return Some((li, ci, cells.clone()));
        }
        None
    }

    pub(super) fn type_text(&mut self, text: &str, _: &mut Window, cx: &mut Context<Self>) {
        let sel = self.selection.range();
        let auto_pair = crate::settings::Settings::get(cx).auto_pair;
        let mut chars = text.chars();
        if let (Some(c), None) = (chars.next(), chars.next())
            && auto_pair
        {
            let next = self.char_after(sel.end);
            let prev = self.char_before(sel.start);
            if !sel.is_empty()
                && let Some(close) = wrap_pair(c)
            {
                let inner = self.buffer.slice(sel.clone()).to_string();
                let edits = vec![(sel.clone(), format!("{c}{inner}{close}"))];
                let sel2 = Selection::new(sel.start + c.len_utf8(), sel.end + c.len_utf8());
                self.apply(edits, sel2, EditKind::Other, cx);
                return;
            }
            if c == '|' && self.mode == Mode::Editing && self.table_cell_at(sel.start).is_some() {
                self.replace(sel, "\\|", EditKind::Typing, cx);
                return;
            }
            if sel.is_empty() && matches!(c, ')' | ']' | '}' | '`') && next == Some(c) {
                self.move_to(sel.end + 1, false, cx);
                return;
            }
            let next_free = next.is_none_or(|n| n.is_whitespace() || matches!(n, ')' | ']' | '}' | ',' | '.' | ';' | ':'));
            if sel.is_empty()
                && let Some(close) = closing_pair(c)
                && next_free
            {
                self.apply(
                    vec![(sel.clone(), format!("{c}{close}"))],
                    Selection::caret(sel.start + 1),
                    EditKind::Typing,
                    cx,
                );
                return;
            }
            if c == '`' && sel.is_empty() && next_free && prev != Some('`') {
                self.apply(vec![(sel.clone(), "``".into())], Selection::caret(sel.start + 1), EditKind::Typing, cx);
                return;
            }
        }
        let text = text.replace("\r\n", "\n");
        self.replace(sel, &text, EditKind::Typing, cx);
    }

    fn delete_range(&mut self, range: Range<usize>, cx: &mut Context<Self>) {
        let start = range.start;
        self.apply(vec![(range, String::new())], Selection::caret(start), EditKind::Deleting, cx);
    }

    pub(super) fn backspace(&mut self, _: &Backspace, _: &mut Window, cx: &mut Context<Self>) {
        let sel = self.selection.range();
        if !sel.is_empty() {
            self.delete_range(sel, cx);
            return;
        }
        let head = sel.start;
        if head == 0 {
            return;
        }
        let li = self.buffer.line_of(head);
        let line = self.line(li);
        if let (LineKind::ListItem, Some(list)) = (&line.kind, &line.list)
            && head == list.prefix.end
        {
            if let Some(task) = &list.task {
                self.delete_range(task.range.start..list.prefix.end, cx);
            } else if !list.indent.is_empty() {
                self.outdent_lines(li..li + 1, cx);
            } else {
                self.delete_range(list.marker.start..list.prefix.end, cx);
            }
            return;
        }
        if let Some(q) = &line.quote
            && head == q.range.end
            && line.list.is_none()
        {
            let depth = q.depth.saturating_sub(1) as usize;
            let replacement = if depth == 0 { String::new() } else { format!("{} ", ">".repeat(depth)) };
            let caret = q.range.start + replacement.len();
            self.apply(vec![(q.range.clone(), replacement)], Selection::caret(caret), EditKind::Deleting, cx);
            return;
        }
        if self.mode == Mode::Editing
            && let Some((_, ci, cells)) = self.table_cell_at(head)
            && cells[ci].start == head
        {
            let t = self.snap(head.saturating_sub(1), false);
            self.move_to(t, false, cx);
            return;
        }
        if let (Some(p), Some(n)) = (self.char_before(head), self.char_after(head))
            && (closing_pair(p) == Some(n) || (p == '`' && n == '`'))
        {
            self.delete_range(head - 1..head + 1, cx);
            return;
        }
        let start = self.prev_boundary(head);
        self.delete_range(start..head, cx);
    }

    pub(super) fn delete(&mut self, _: &Delete, _: &mut Window, cx: &mut Context<Self>) {
        let sel = self.selection.range();
        if !sel.is_empty() {
            self.delete_range(sel, cx);
            return;
        }
        let head = sel.start;
        if head >= self.buffer.len() {
            return;
        }
        if self.mode == Mode::Editing
            && let Some((_, ci, cells)) = self.table_cell_at(head)
            && cells[ci].end == head
        {
            let t = self.snap(head + 1, true);
            self.move_to(t, false, cx);
            return;
        }
        let end = self.next_boundary(head);
        self.delete_range(head..end, cx);
    }

    pub(super) fn delete_word_left(&mut self, _: &DeleteWordLeft, _: &mut Window, cx: &mut Context<Self>) {
        let sel = self.selection.range();
        let range = if sel.is_empty() { self.word_left(sel.start)..sel.start } else { sel };
        self.delete_range(range, cx);
    }

    pub(super) fn delete_word_right(&mut self, _: &DeleteWordRight, _: &mut Window, cx: &mut Context<Self>) {
        let sel = self.selection.range();
        let range = if sel.is_empty() { sel.start..self.word_right(sel.start) } else { sel };
        self.delete_range(range, cx);
    }

    pub(super) fn delete_to_line_start(&mut self, _: &DeleteToLineStart, _: &mut Window, cx: &mut Context<Self>) {
        let sel = self.selection.range();
        if !sel.is_empty() {
            self.delete_range(sel, cx);
            return;
        }
        let start = self.row_edge(sel.start, false);
        let start = if start == sel.start { self.buffer.line_range(self.buffer.line_of(sel.start)).start } else { start };
        self.delete_range(start..sel.start, cx);
    }

    pub(super) fn delete_to_line_end(&mut self, _: &DeleteToLineEnd, _: &mut Window, cx: &mut Context<Self>) {
        let sel = self.selection.range();
        if !sel.is_empty() {
            self.delete_range(sel, cx);
            return;
        }
        let end = self.buffer.line_range(self.buffer.line_of(sel.start)).end;
        let end = if end == sel.start { (end + 1).min(self.buffer.len()) } else { end };
        self.delete_range(sel.start..end, cx);
    }

    // -- Newline ------------------------------------------------------------

    pub(super) fn soft_newline(&mut self, _: &SoftNewline, _: &mut Window, cx: &mut Context<Self>) {
        let sel = self.selection.range();
        self.replace(sel, "\n", EditKind::Other, cx);
    }

    pub(super) fn newline(&mut self, _: &Newline, _: &mut Window, cx: &mut Context<Self>) {
        if self.accept_completion(None, cx) {
            return;
        }
        let sel = self.selection.range();
        let head = sel.start;
        let li = self.buffer.line_of(head);
        let line = self.line(li);
        let text = self.buffer.text().to_string();
        let quote = line.quote.as_ref().map(|q| text[q.range.clone()].to_string()).unwrap_or_default();

        // Tables: Enter moves to the next row (adding one at the end).
        if self.mode == Mode::Editing
            && let Some((_, ci, _)) = self.table_cell_at(head)
        {
            self.table_next_row(li, ci, cx);
            return;
        }

        match (&line.kind, &line.list) {
            (LineKind::ListItem, Some(list)) if head >= list.prefix.end => {
                let content = text[list.prefix.end..line.range.end].trim();
                if content.is_empty() && sel.end >= line.range.end {
                    if !list.indent.is_empty() {
                        self.outdent_lines(li..li + 1, cx);
                    } else {
                        let start = list.marker.start;
                        self.apply(vec![(start..line.range.end, String::new())], Selection::caret(start), EditKind::Other, cx);
                    }
                    return;
                }
                let indent = &text[list.indent.clone()];
                let marker = &text[list.marker.clone()];
                let marker = match list.ordered {
                    Some(n) => format!("{}{}", n + 1, marker.chars().last().unwrap_or('.')),
                    None => marker.to_string(),
                };
                let task = if list.task.is_some() { "[ ] " } else { "" };
                let insert = format!("\n{quote}{indent}{marker} {task}");
                let caret = sel.start + insert.len();
                let mut edits = vec![(sel.clone(), insert)];
                if let Some(n) = list.ordered {
                    edits.extend(self.renumber_edits(li, list.level, n + 2));
                }
                self.apply(edits, Selection::caret(caret), EditKind::Other, cx);
            }
            (LineKind::Code, _) | (LineKind::CodeFence { open: true, .. }, _) if line.quote.is_none() => {
                let ws: String = text[line.range.clone()].chars().take_while(|c| *c == ' ' || *c == '\t').collect();
                let unclosed = line
                    .block
                    .map(|b| matches!(&self.doc.blocks[b].kind, safire_markdown::BlockKind::Code { closed: false, .. }))
                    .unwrap_or(false);
                if matches!(line.kind, LineKind::CodeFence { .. }) && unclosed && head == line.range.end {
                    let fence: String = text[line.range.clone()].trim_start().chars().take_while(|c| *c == '`' || *c == '~').collect();
                    let insert = format!("\n{ws}\n{ws}{fence}");
                    let caret = head + 1 + ws.len();
                    self.apply(vec![(sel, insert)], Selection::caret(caret), EditKind::Other, cx);
                } else {
                    self.replace(sel, &format!("\n{ws}"), EditKind::Other, cx);
                }
            }
            _ if line.quote.is_some() => {
                let q = line.quote.as_ref().unwrap();
                let empty = text[line.content.clone()].trim().is_empty() && !matches!(line.kind, LineKind::CalloutHeader { .. });
                if empty && sel.end >= line.range.end && head >= q.range.end {
                    self.apply(vec![(q.range.start..line.range.end, String::new())], Selection::caret(q.range.start), EditKind::Other, cx);
                } else {
                    let prefix = format!("{} ", ">".repeat(q.depth as usize));
                    self.replace(sel, &format!("\n{prefix}"), EditKind::Other, cx);
                }
            }
            _ if line.indent_level > 0 => {
                let ws: String = text[line.range.clone()].chars().take_while(|c| c.is_whitespace()).collect();
                self.replace(sel, &format!("\n{ws}"), EditKind::Other, cx);
            }
            _ => self.replace(sel, "\n", EditKind::Other, cx),
        }
    }

    /// Edits that renumber ordered siblings after line `li`.
    fn renumber_edits(&self, li: usize, level: u8, mut next: u64) -> Vec<(Range<usize>, String)> {
        let text = self.buffer.text();
        let mut edits = Vec::new();
        for line in self.doc.lines.iter().skip(li + 1) {
            match (&line.kind, &line.list) {
                (LineKind::ListItem, Some(l)) if l.level == level => {
                    let Some(n) = l.ordered else { break };
                    if n != next {
                        let marker = &text[l.marker.clone()];
                        let delim = marker.chars().last().unwrap_or('.');
                        edits.push((l.marker.clone(), format!("{next}{delim}")));
                    }
                    next += 1;
                }
                (LineKind::ListItem, Some(l)) if l.level < level => break,
                (LineKind::ListItem, _) | (LineKind::Blank, _) => {}
                _ if line.indent_level > 0 => {}
                _ => break,
            }
        }
        edits
    }

    // -- Indentation --------------------------------------------------------

    fn selected_lines(&self) -> Range<usize> {
        let sel = self.selection.range();
        let first = self.buffer.line_of(sel.start);
        let mut last = self.buffer.line_of(sel.end);
        if last > first && self.buffer.line_range(last).start == sel.end {
            last -= 1;
        }
        first..last + 1
    }

    /// Lines of list items in `lines` plus the children of the last one.
    fn with_children(&self, lines: Range<usize>) -> Range<usize> {
        let Some(level) = self.doc.lines.get(lines.end - 1).and_then(|l| l.list.as_ref()).map(|l| l.level) else {
            return lines;
        };
        let mut end = lines.end;
        while let Some(l) = self.doc.lines.get(end) {
            match &l.list {
                Some(m) if m.level > level => end += 1,
                None if l.indent_level > level && !matches!(l.kind, LineKind::Blank) => end += 1,
                _ => break,
            }
        }
        lines.start..end
    }

    fn indent_point(&self, li: usize) -> usize {
        let line = &self.doc.lines[li];
        line.quote.as_ref().map(|q| q.range.end).unwrap_or(line.range.start)
    }

    fn indent_lines(&mut self, lines: Range<usize>, cx: &mut Context<Self>) {
        let unit = crate::settings::Settings::get(cx).indent_unit();
        let edits: Vec<(Range<usize>, String)> = lines
            .map(|li| {
                let at = self.indent_point(li);
                (at..at, unit.to_string())
            })
            .collect();
        let sel = Selection::new(map_offset(self.selection.anchor, &edits), map_offset(self.selection.head, &edits));
        self.apply(edits, sel, EditKind::Other, cx);
    }

    fn outdent_lines(&mut self, lines: Range<usize>, cx: &mut Context<Self>) {
        let text = self.buffer.text();
        let mut edits = Vec::new();
        for li in lines {
            let at = self.indent_point(li);
            let rest = &text[at..self.doc.lines[li].range.end];
            let width = match crate::settings::Settings::get(cx).indent_unit() {
                "\t" => 4,
                unit => unit.len(),
            };
            let n = if rest.starts_with('\t') {
                1
            } else {
                rest.chars().take(width).take_while(|c| *c == ' ').count()
            };
            if n > 0 {
                edits.push((at..at + n, String::new()));
            }
        }
        if edits.is_empty() {
            return;
        }
        let sel = Selection::new(map_offset(self.selection.anchor, &edits), map_offset(self.selection.head, &edits));
        self.apply(edits, sel, EditKind::Other, cx);
    }

    pub(super) fn tab(&mut self, _: &Tab, window: &mut Window, cx: &mut Context<Self>) {
        if self.accept_completion(None, cx) {
            return;
        }
        let sel = self.selection.range();
        if self.mode == Mode::Editing
            && let Some((li, ci, cells)) = self.table_cell_at(sel.start)
        {
            if ci + 1 < cells.len() {
                self.set_selection(Selection::caret(cells[ci + 1].end), cx);
            } else {
                self.table_next_row(li, usize::MAX, cx);
            }
            return;
        }
        let lines = self.selected_lines();
        let first = &self.doc.lines[lines.start];
        if first.list.is_some() || (lines.len() > 1) {
            let lines = if first.list.is_some() { self.with_children(lines) } else { lines };
            self.indent_lines(lines, cx);
            return;
        }
        let unit = crate::settings::Settings::get(cx).indent_unit();
        self.type_text(unit, window, cx);
    }

    pub(super) fn outdent(&mut self, _: &Outdent, _: &mut Window, cx: &mut Context<Self>) {
        let sel = self.selection.range();
        if self.mode == Mode::Editing
            && let Some((li, ci, cells)) = self.table_cell_at(sel.start)
        {
            if ci > 0 {
                self.set_selection(Selection::caret(cells[ci - 1].end), cx);
            } else if li > 0 {
                let t = self.snap(self.buffer.line_range(li).start.saturating_sub(1), false);
                self.set_selection(Selection::caret(t), cx);
            }
            return;
        }
        let lines = self.selected_lines();
        let lines = if self.doc.lines[lines.start].list.is_some() { self.with_children(lines) } else { lines };
        self.outdent_lines(lines, cx);
    }

    // -- Tables -------------------------------------------------------------

    fn table_block(&self, li: usize) -> Option<(Range<usize>, usize)> {
        let line = self.doc.lines.get(li)?;
        let block = &self.doc.blocks[line.block?];
        match &block.kind {
            safire_markdown::BlockKind::Table { aligns } => Some((block.lines.clone(), aligns.len())),
            _ => None,
        }
    }

    fn empty_row(cols: usize) -> String {
        let mut s = String::from("|");
        for _ in 0..cols {
            s.push_str("   |");
        }
        s
    }

    /// Move to the next row (same column, or the first column when
    /// `col == usize::MAX`), appending a row at the end of the table.
    fn table_next_row(&mut self, li: usize, col: usize, cx: &mut Context<Self>) {
        let Some((lines, cols)) = self.table_block(li) else { return };
        let mut next = li + 1;
        while next < lines.end && !matches!(self.doc.lines[next].kind, LineKind::TableRow { .. }) {
            next += 1;
        }
        if next < lines.end {
            if let LineKind::TableRow { cells, .. } = &self.doc.lines[next].kind {
                let ci = if col == usize::MAX { 0 } else { col.min(cells.len() - 1) };
                self.set_selection(Selection::caret(cells[ci].end), cx);
            }
            return;
        }
        let at = self.doc.lines[lines.end - 1].range.end;
        let row = format!("\n{}", Self::empty_row(cols));
        self.apply(vec![(at..at, row)], Selection::caret(at + 3), EditKind::Other, cx);
        self.focus_cell(lines.end, if col == usize::MAX { 0 } else { col }, cx);
    }

    fn focus_cell(&mut self, li: usize, ci: usize, cx: &mut Context<Self>) {
        if let Some(LineKind::TableRow { cells, .. }) = self.doc.lines.get(li).map(|l| &l.kind)
            && let Some(c) = cells.get(ci.min(cells.len().saturating_sub(1)))
        {
            self.set_selection(Selection::caret(c.start), cx);
        }
    }

    pub(crate) fn in_table(&self) -> bool {
        self.table_block(self.buffer.line_of(self.selection.head)).is_some()
    }

    fn row_pipes(&self, li: usize) -> Vec<usize> {
        let r = self.doc.lines[li].range.clone();
        let text = self.buffer.text();
        let bytes = text.as_bytes();
        (r.start..r.end)
            .filter(|&i| bytes[i] == b'|' && (i == 0 || bytes[i - 1] != b'\\'))
            .collect()
    }

    pub(super) fn insert_table(&mut self, _: &InsertTable, _: &mut Window, cx: &mut Context<Self>) {
        let sel = self.selection.range();
        let li = self.buffer.line_of(sel.start);
        let line_empty = self.buffer.line_text(li).trim().is_empty();
        let lead = if line_empty { "" } else { "\n\n" };
        let table = "| Column 1 | Column 2 |\n| -------- | -------- |\n|          |          |\n";
        let insert = format!("{lead}{table}");
        let at = if line_empty { self.buffer.line_range(li).start } else { self.buffer.line_range(li).end };
        let start = at + lead.len() + 2;
        let range = if line_empty { self.buffer.line_range(li) } else { at..at };
        self.apply(vec![(range, insert)], Selection::new(start, start + 8), EditKind::Other, cx);
    }

    pub(super) fn table_add_row(&mut self, _: &TableAddRow, _: &mut Window, cx: &mut Context<Self>) {
        let li = self.buffer.line_of(self.selection.head);
        let Some((lines, cols)) = self.table_block(li) else { return };
        let mut after = li;
        if matches!(self.doc.lines[li].kind, LineKind::TableRow { header: true, .. }) && li + 1 < lines.end {
            after = li + 1;
        }
        let at = self.doc.lines[after].range.end;
        self.apply(vec![(at..at, format!("\n{}", Self::empty_row(cols)))], Selection::caret(at + 3), EditKind::Other, cx);
        self.focus_cell(after + 1, 0, cx);
    }

    pub(super) fn table_delete_row(&mut self, _: &TableDeleteRow, _: &mut Window, cx: &mut Context<Self>) {
        let li = self.buffer.line_of(self.selection.head);
        let Some((lines, _)) = self.table_block(li) else { return };
        if li == lines.start || matches!(self.doc.lines[li].kind, LineKind::TableDelimiter) {
            return;
        }
        let r = self.doc.lines[li].range.clone();
        let start = r.start.saturating_sub(1);
        self.apply(vec![(start..r.end, String::new())], Selection::caret(start), EditKind::Other, cx);
    }

    fn current_column(&self) -> Option<usize> {
        self.table_cell_at(self.selection.head).map(|(_, ci, _)| ci)
    }

    pub(super) fn table_add_column(&mut self, _: &TableAddColumn, _: &mut Window, cx: &mut Context<Self>) {
        let li = self.buffer.line_of(self.selection.head);
        let Some((lines, _)) = self.table_block(li) else { return };
        let col = self.current_column().unwrap_or(0);
        let mut edits = Vec::new();
        for l in lines.clone() {
            let pipes = self.row_pipes(l);
            if let Some(&p) = pipes.get(col + 1) {
                let cell = if matches!(self.doc.lines[l].kind, LineKind::TableDelimiter) { " --- |" } else { "     |" };
                edits.push((p + 1..p + 1, cell.to_string()));
            }
        }
        let sel = Selection::new(map_offset(self.selection.anchor, &edits), map_offset(self.selection.head, &edits));
        self.apply(edits, sel, EditKind::Other, cx);
        self.focus_cell(li, col + 1, cx);
    }

    pub(super) fn table_delete_column(&mut self, _: &TableDeleteColumn, _: &mut Window, cx: &mut Context<Self>) {
        let li = self.buffer.line_of(self.selection.head);
        let Some((lines, cols)) = self.table_block(li) else { return };
        if cols <= 1 {
            return;
        }
        let col = self.current_column().unwrap_or(0);
        let mut edits = Vec::new();
        for l in lines.clone() {
            let pipes = self.row_pipes(l);
            if let (Some(&a), Some(&b)) = (pipes.get(col), pipes.get(col + 1)) {
                edits.push((a..b, String::new()));
            }
        }
        let caret = self.doc.lines[li].range.start;
        self.apply(edits, Selection::caret(caret), EditKind::Other, cx);
        self.focus_cell(li, col.saturating_sub(1), cx);
    }

    // -- Formatting ---------------------------------------------------------

    fn toggle_inline(&mut self, marker: &str, is_kind: fn(&InlineKind) -> bool, cx: &mut Context<Self>) {
        let sel = self.selection.range();
        let li = self.buffer.line_of(sel.start);
        let line = self.line(li);
        if let Some(inline) = line
            .inlines
            .iter()
            .filter(|i| is_kind(&i.kind))
            .find(|i| i.content.start <= sel.start && sel.end <= i.content.end)
        {
            let edits: Vec<(Range<usize>, String)> = inline.marks.iter().map(|m| (m.clone(), String::new())).collect();
            let new_sel = Selection::new(map_offset(self.selection.anchor, &edits), map_offset(self.selection.head, &edits));
            self.apply(edits, new_sel, EditKind::Other, cx);
            return;
        }
        let n = marker.len();
        let text = self.buffer.text();
        if sel.start >= n && text.get(sel.start - n..sel.start) == Some(marker) && text[sel.end..].starts_with(marker) {
            let edits = vec![(sel.start - n..sel.start, String::new()), (sel.end..sel.end + n, String::new())];
            self.apply(edits, Selection::new(sel.start - n, sel.end - n), EditKind::Other, cx);
            return;
        }
        let edits = vec![(sel.start..sel.start, marker.to_string()), (sel.end..sel.end, marker.to_string())];
        let new_sel = if self.selection.reversed() {
            Selection::new(sel.end + n, sel.start + n)
        } else {
            Selection::new(sel.start + n, sel.end + n)
        };
        self.apply(edits, new_sel, EditKind::Other, cx);
    }

    pub(super) fn bold(&mut self, _: &Bold, _: &mut Window, cx: &mut Context<Self>) {
        self.toggle_inline("**", |k| matches!(k, InlineKind::Strong), cx);
    }
    pub(super) fn italic(&mut self, _: &Italic, _: &mut Window, cx: &mut Context<Self>) {
        self.toggle_inline("*", |k| matches!(k, InlineKind::Emphasis), cx);
    }
    pub(super) fn strikethrough(&mut self, _: &Strikethrough, _: &mut Window, cx: &mut Context<Self>) {
        self.toggle_inline("~~", |k| matches!(k, InlineKind::Strike), cx);
    }
    pub(super) fn highlight(&mut self, _: &Highlight, _: &mut Window, cx: &mut Context<Self>) {
        self.toggle_inline("==", |k| matches!(k, InlineKind::Highlight), cx);
    }
    pub(super) fn inline_code(&mut self, _: &InlineCode, _: &mut Window, cx: &mut Context<Self>) {
        self.toggle_inline("`", |k| matches!(k, InlineKind::Code), cx);
    }

    pub(super) fn insert_link(&mut self, _: &InsertLink, _: &mut Window, cx: &mut Context<Self>) {
        let sel = self.selection.range();
        let selected = self.buffer.slice(sel.clone()).to_string();
        if is_url(&selected) {
            let insert = format!("[]({selected})");
            self.apply(vec![(sel.clone(), insert)], Selection::caret(sel.start + 1), EditKind::Other, cx);
        } else {
            let insert = format!("[{selected}]()");
            let caret = sel.start + selected.len() + 3;
            let caret = if selected.is_empty() { sel.start + 1 } else { caret };
            self.apply(vec![(sel, insert)], Selection::caret(caret), EditKind::Other, cx);
        }
    }

    pub(super) fn toggle_task(&mut self, _: &ToggleTask, _: &mut Window, cx: &mut Context<Self>) {
        let text = self.buffer.text();
        let mut edits = Vec::new();
        for li in self.selected_lines() {
            let line = &self.doc.lines[li];
            match (&line.kind, &line.list) {
                (LineKind::ListItem, Some(list)) => match &list.task {
                    Some(task) => match self.toggle_task_edit(li) {
                        Some(edit) => edits.push(edit),
                        None => {
                            let next = if task.is_checked() { " " } else { "x" };
                            edits.push((task.range.start + 1..task.range.start + 2, next.to_string()));
                        }
                    },
                    None => {
                        let at = list.marker.end;
                        let gap = &text[at..list.prefix.end];
                        let insert = if gap.is_empty() { " [ ]" } else { "[ ] " };
                        let at = if gap.is_empty() { at } else { list.prefix.end };
                        edits.push((at..at, insert.to_string()));
                    }
                },
                (LineKind::Blank | LineKind::Paragraph, _) => {
                    let at = line.content.start;
                    edits.push((at..at, "- [ ] ".to_string()));
                }
                _ => {}
            }
        }
        let sel = Selection::new(map_offset(self.selection.anchor, &edits), map_offset(self.selection.head, &edits));
        self.apply(edits, sel, EditKind::Other, cx);
    }

    pub(super) fn set_heading(&mut self, level: u8, _: &mut Window, cx: &mut Context<Self>) {
        let mut edits = Vec::new();
        for li in self.selected_lines() {
            let line = &self.doc.lines[li];
            let hashes = if level == 0 { String::new() } else { format!("{} ", "#".repeat(level as usize)) };
            match &line.kind {
                LineKind::Heading { level: current, marker, .. } => {
                    let replacement = if *current == level { String::new() } else { hashes };
                    edits.push((marker.clone(), replacement));
                }
                LineKind::Paragraph | LineKind::Blank if level > 0 => {
                    let at = line.content.start;
                    edits.push((at..at, hashes));
                }
                _ => {}
            }
        }
        let sel = Selection::new(map_offset(self.selection.anchor, &edits), map_offset(self.selection.head, &edits));
        self.apply(edits, sel, EditKind::Other, cx);
    }

    // -- Lines --------------------------------------------------------------

    fn lines_block(&self) -> (Range<usize>, Range<usize>) {
        let lines = self.selected_lines();
        let start = self.buffer.line_range(lines.start).start;
        let end = self.buffer.line_range(lines.end - 1).end;
        (lines, start..end)
    }

    pub(super) fn move_line_up(&mut self, _: &MoveLineUp, _: &mut Window, cx: &mut Context<Self>) {
        let (lines, block) = self.lines_block();
        if lines.start == 0 {
            return;
        }
        let prev = self.buffer.line_range(lines.start - 1);
        let block_text = self.buffer.slice(block.clone()).to_string();
        let prev_text = self.buffer.slice(prev.clone()).to_string();
        let shift = prev.len() + 1;
        let sel = Selection::new(self.selection.anchor - shift, self.selection.head - shift);
        self.apply(vec![(prev.start..block.end, format!("{block_text}\n{prev_text}"))], sel, EditKind::Other, cx);
    }

    pub(super) fn move_line_down(&mut self, _: &MoveLineDown, _: &mut Window, cx: &mut Context<Self>) {
        let (lines, block) = self.lines_block();
        if lines.end >= self.buffer.line_count() {
            return;
        }
        let next = self.buffer.line_range(lines.end);
        let block_text = self.buffer.slice(block.clone()).to_string();
        let next_text = self.buffer.slice(next.clone()).to_string();
        let shift = next.len() + 1;
        let sel = Selection::new(self.selection.anchor + shift, self.selection.head + shift);
        self.apply(vec![(block.start..next.end, format!("{next_text}\n{block_text}"))], sel, EditKind::Other, cx);
    }

    pub(super) fn duplicate_line(&mut self, _: &DuplicateLine, _: &mut Window, cx: &mut Context<Self>) {
        let (_, block) = self.lines_block();
        let text = self.buffer.slice(block.clone()).to_string();
        let shift = text.len() + 1;
        let sel = Selection::new(self.selection.anchor + shift, self.selection.head + shift);
        self.apply(vec![(block.end..block.end, format!("\n{text}"))], sel, EditKind::Other, cx);
    }

    pub(super) fn delete_line(&mut self, _: &DeleteLine, _: &mut Window, cx: &mut Context<Self>) {
        let (_, block) = self.lines_block();
        let range = if block.end < self.buffer.len() {
            block.start..block.end + 1
        } else {
            block.start.saturating_sub(1)..block.end
        };
        let caret = range.start.min(self.buffer.len() - range.len());
        self.apply(vec![(range, String::new())], Selection::caret(caret), EditKind::Other, cx);
    }

    // -- Clipboard ----------------------------------------------------------

    pub(super) fn copy(&mut self, _: &Copy, _: &mut Window, cx: &mut Context<Self>) {
        let sel = self.selection.range();
        let text = if sel.is_empty() {
            let r = self.buffer.line_range(self.buffer.line_of(sel.start));
            format!("{}\n", self.buffer.slice(r))
        } else {
            self.buffer.slice(sel).to_string()
        };
        cx.write_to_clipboard(ClipboardItem::new_string(text));
    }

    pub(super) fn cut(&mut self, _: &Cut, w: &mut Window, cx: &mut Context<Self>) {
        self.copy(&Copy, w, cx);
        let sel = self.selection.range();
        if sel.is_empty() {
            self.delete_line(&DeleteLine, w, cx);
        } else {
            self.delete_range(sel, cx);
        }
    }

    pub(super) fn paste(&mut self, _: &Paste, _: &mut Window, cx: &mut Context<Self>) {
        let Some(item) = cx.read_from_clipboard() else { return };
        let sel = self.selection.range();
        for entry in item.entries() {
            if let ClipboardEntry::Image(image) = entry
                && let Some(name) = self.index.save_attachment(&image.bytes, image.format.extension())
            {
                self.replace(sel, &format!("![[{name}]]"), EditKind::Other, cx);
                return;
            }
        }
        let Some(text) = item.text() else { return };
        let text = text.replace("\r\n", "\n");
        let selected = self.buffer.slice(sel.clone()).to_string();
        if !selected.is_empty() && is_url(&text) && !is_url(&selected) && !selected.contains('\n') {
            let insert = format!("[{selected}]({})", text.trim());
            self.replace(sel, &insert, EditKind::Other, cx);
            return;
        }
        self.replace(sel, &text, EditKind::Other, cx);
    }

    // -- History and modes --------------------------------------------------

    pub(super) fn undo(&mut self, _: &Undo, _: &mut Window, cx: &mut Context<Self>) {
        if let Some(sel) = self.buffer.undo() {
            self.after_history(sel, cx);
        }
    }

    pub(super) fn redo(&mut self, _: &Redo, _: &mut Window, cx: &mut Context<Self>) {
        if let Some(sel) = self.buffer.redo() {
            self.after_history(sel, cx);
        }
    }

    fn after_history(&mut self, sel: Selection, cx: &mut Context<Self>) {
        self.doc = std::rc::Rc::new(safire_markdown::parse(self.buffer.text()));
        self.selection = Selection::new(self.buffer.clamp(sel.anchor), self.buffer.clamp(sel.head));
        self.completion = None;
        self.autoscroll = true;
        self.schedule_save(cx);
        cx.emit(EditorEvent::Edited);
        cx.notify();
    }

    pub(super) fn cancel(&mut self, _: &Cancel, _: &mut Window, cx: &mut Context<Self>) {
        if self.completion.take().is_some() {
            cx.notify();
            return;
        }
        if !self.selection.is_empty() {
            let head = self.selection.head;
            self.set_selection(Selection::caret(head), cx);
        }
    }

    pub(super) fn show_character_palette(&mut self, _: &ShowCharacterPalette, window: &mut Window, _: &mut Context<Self>) {
        window.show_character_palette();
    }
}

#[cfg(test)]
mod tests {
    use super::map_offset;

    #[test]
    fn offsets_shift_through_edits() {
        let edits = vec![(0..0, "\t".to_string()), (10..10, "\t".to_string())];
        assert_eq!(map_offset(5, &edits), 6);
        assert_eq!(map_offset(12, &edits), 14);
        let edits = vec![(2..4, String::new())];
        assert_eq!(map_offset(6, &edits), 4);
        assert_eq!(map_offset(3, &edits), 2);
    }
}
