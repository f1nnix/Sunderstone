//! Blocks of an outline (Swift `Core/Outline.swift`): Move Block Up / Down,
//! Previous / Next Block, and Return at the end of an item that has blocks
//! under it.

use std::ops::Range;

use konijn_markdown::outline::Outline;

use crate::text::{EditKind, EditOptions, EditPlan, Selection, TextEdit, TextModel};

impl TextModel {
    pub fn outline(&self) -> Outline {
        Outline::new(self.doc(), self.text())
    }

    /// The UTF-16 range of `lines` with the line break after them (none
    /// after the text's last line).
    fn lines_range(&self, lines: Range<usize>) -> Range<usize> {
        let start = self.line_range(lines.start).start;
        let end = self.line_range(lines.end - 1).end;
        start..(end + 1).min(self.len())
    }

    /// The items the selection is in, as one run of siblings.
    fn selected_items(&self, o: &Outline) -> Option<(usize, usize)> {
        let s = self.sel().range();
        let first = o.at_or_above(self.line_of(s.start))?;
        let end_line = self.selected_lines().end - 1;
        let mut last = first;
        while let Some(next) = o.next_sibling(last).filter(|&n| o.items[n].line <= end_line) {
            last = next;
        }
        Some((first, last))
    }

    /// Move Block Up (-1) / Down (1): the caret's block (or the selected
    /// sibling blocks) with what is under it past its sibling; outside a
    /// list, the lines move.
    pub fn move_block(&self, d: i32) -> EditPlan {
        let o = self.outline();
        let Some((first, last)) = self.selected_items(&o) else {
            return if d < 0 { self.move_line_up() } else { self.move_line_down() };
        };
        let (a, b) = if d < 0 {
            let Some(prev) = o.previous_sibling(first) else { return EditPlan::None };
            (o.items[prev].line..o.items[first].line, o.items[first].line..o.items[last].end)
        } else {
            let Some(next) = o.next_sibling(last) else { return EditPlan::None };
            (o.items[first].line..o.items[next].line, o.items[next].line..o.items[next].end)
        };
        let (ra, rb) = (self.lines_range(a.clone()), self.lines_range(b.clone()));
        let mut top = self.slice(ra.clone());
        let mut bottom = self.slice(rb.clone());
        let b_len = if bottom.ends_with('\n') { rb.len() } else { rb.len() + 1 };
        if !bottom.ends_with('\n') {
            bottom.push('\n');
            if top.ends_with('\n') {
                top.pop();
            }
        }
        let s = self.sel();
        let moved = |x: usize| if d < 0 { x.saturating_sub(ra.len()) } else { x + b_len };
        EditPlan::edit(vec![TextEdit::new(ra.start..rb.end, format!("{bottom}{top}"))], Selection::new(moved(s.anchor), moved(s.head)), EditKind::Other)
    }

    /// The caret at the start of the text of the previous (-1) or next (1)
    /// block at the caret's block's level (previous: else its parent).
    pub fn step_block(&self, d: i32) -> EditPlan {
        let o = self.outline();
        let line = self.line_of(self.sel().head);
        let target = match o.at_or_above(line) {
            Some(i) if d < 0 => o.previous_sibling(i).or(o.items[i].parent),
            Some(i) => o.next_sibling(i),
            None if d < 0 => o.items.iter().rposition(|it| it.line < line && it.level == 0),
            None => o.items.iter().position(|it| it.line > line && it.level == 0),
        };
        let Some(t) = target else { return EditPlan::None };
        let l = self.line(o.items[t].line);
        EditPlan::Select { selection: Selection::caret(l.list.as_ref().map_or(l.range.start, |m| m.prefix.end)) }
    }

    /// Return at the end of an item's text when blocks are under it: a new
    /// first child (folded: a sibling after what is under it); the focused
    /// item gets a first child too.
    pub(crate) fn newline_at_item_end(&self, options: &EditOptions) -> Option<EditPlan> {
        let sel = self.sel().range();
        if !sel.is_empty() {
            return None;
        }
        let o = self.outline();
        let li = self.line_of(sel.start);
        let i = o.owner(li)?;
        let it = o.items[i].clone();
        let start = self.line_range(it.line).start;
        let is_root = options.focus_root == Some(start);
        if !(o.has_children(i) || is_root) || li + 1 != it.content_end || sel.start != self.line_range(li).end {
            return None;
        }
        let l = self.line(it.line).clone();
        let m = l.list.clone()?;
        if li == it.line && sel.start < m.prefix.end {
            return None;
        }
        let quote = l.quote.as_ref().map(|q| self.slice(q.range.clone())).unwrap_or_default();
        if options.folded.contains(&start) && !is_root {
            let mut marker = self.slice(m.marker.clone());
            if let Some(n) = m.ordered {
                marker = format!("{}{}", n + 1, marker.chars().next_back().unwrap_or('.'));
            }
            let task = if m.task.is_some() { "[ ] " } else { "" };
            let at = self.line_range(it.end - 1).end;
            let insert = format!("\n{quote}{}{marker} {task}", self.slice(m.indent.clone()));
            let caret = at + insert.encode_utf16().count();
            return Some(EditPlan::edit(vec![TextEdit::new(at..at, insert)], Selection::caret(caret), EditKind::Other));
        }
        if !o.has_children(i) {
            let insert = format!("\n{quote}{}{}- ", self.slice(m.indent.clone()), options.indent_unit);
            let caret = sel.start + insert.encode_utf16().count();
            return Some(EditPlan::edit(vec![TextEdit::new(sel.clone(), insert)], Selection::caret(caret), EditKind::Other));
        }
        let c = o.items[i + 1].clone();
        let cm = self.line(c.line).list.clone()?;
        let mut marker = self.slice(cm.marker.clone());
        let mut edits = Vec::new();
        if let Some(n) = cm.ordered {
            marker = format!("{n}{}", marker.chars().next_back().unwrap_or('.'));
            edits.extend(self.renumber_edits(c.line - 1, cm.level, n + 1));
        }
        let task = if cm.task.is_some() { "[ ] " } else { "" };
        let insert = format!("\n{quote}{}{marker} {task}", self.slice(cm.indent.clone()));
        let caret = sel.start + insert.encode_utf16().count();
        edits.insert(0, TextEdit::new(sel, insert));
        Some(EditPlan::edit(edits, Selection::caret(caret), EditKind::Other))
    }
}

#[cfg(test)]
mod tests {
    use crate::{EditOptions, EditPlan, LocalDate, Selection, TextModel, mark, unmark};

    fn apply(t: &str, plan: EditPlan, sel: Selection) -> String {
        match plan {
            EditPlan::Edit { edits, selection, .. } => mark(&crate::applying(&edits, t), selection, "|"),
            EditPlan::Select { selection } => mark(t, selection, "|"),
            EditPlan::None => mark(t, sel, "|"),
        }
    }

    fn opts() -> EditOptions {
        EditOptions::new(LocalDate::new(2026, 11, 24).expect("a date"))
    }

    fn run(text: &str, f: impl Fn(&TextModel, &EditOptions) -> EditPlan) -> String {
        let (t, sel) = unmark(text);
        let m = TextModel::new(&t, sel);
        apply(&t, f(&m, &opts()), sel)
    }

    #[test]
    fn blocks_move_with_what_is_under_them() {
        assert_eq!(run("- a\n\t- a1\n- b|\n\t- b1\n- c", |m, _| m.move_block(-1)), "- b|\n\t- b1\n- a\n\t- a1\n- c");
        assert_eq!(run("- a|\n\t- a1\n- b\n\t- b1", |m, _| m.move_block(1)), "- b\n\t- b1\n- a|\n\t- a1");
        assert_eq!(run("- a\n- b|", |m, _| m.move_block(-1)), "- b|\n- a");
        assert_eq!(run("- a|\n- b", |m, _| m.move_block(-1)), "- a|\n- b", "no sibling above");
        assert_eq!(run("- a\n\t- x|\n- b", |m, _| m.move_block(1)), "- a\n\t- x|\n- b", "nor below in its parent");
        assert_eq!(run("one\ntwo|", |m, _| m.move_block(-1)), "two|\none", "lines outside a list");
    }

    #[test]
    fn previous_and_next_block() {
        assert_eq!(run("- a\n\t- x\n- b|", |m, _| m.step_block(-1)), "- |a\n\t- x\n- b");
        assert_eq!(run("- a\n\t- x|\n- b", |m, _| m.step_block(-1)), "- |a\n\t- x\n- b", "its parent");
        assert_eq!(run("- a|\n\t- x\n- b", |m, _| m.step_block(1)), "- a\n\t- x\n- |b");
    }

    #[test]
    fn return_at_an_items_end_makes_a_first_child() {
        assert_eq!(run("- a|\n\t- b", |m, o| m.newline(o)), "- a\n\t- |\n\t- b");
        assert_eq!(run("- a|\n\t1. b\n\t2. c", |m, o| m.newline(o)), "- a\n\t1. |\n\t2. b\n\t3. c");
        assert_eq!(run("- a|\n- b", |m, o| m.newline(o)), "- a\n- |\n- b", "no children: a sibling");
        let mut folded = opts();
        folded.folded.insert(0);
        let (t, sel) = unmark("- a|\n\t- b\n- c");
        assert_eq!(apply(&t, TextModel::new(&t, sel).newline(&folded), sel), "- a\n\t- b\n- |\n- c");
        folded.folded.clear();
        folded.focus_root = Some(0);
        let (t, sel) = unmark("- a|");
        assert_eq!(apply(&t, TextModel::new(&t, sel).newline(&folded), sel), "- a\n\t- |", "the focused item's first child");
    }
}
