//! Blocks of an outline (Swift `Core/Outline.swift`): Move Block Up / Down,
//! Previous / Next Block, and Return at the end of an item that has blocks
//! under it.

use std::ops::Range;

use konijn_markdown::outline::Outline;

use konijn_markdown::LineKind;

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

// ----- outline notes ---------------------------------------------------------------

impl TextModel {
    /// Every line after the frontmatter is part of a block (an item, its
    /// continuation lines, what is under it) or blank: an outline note.
    pub fn is_outline_shaped(&self) -> bool {
        let o = self.outline();
        let doc = self.doc();
        let start = doc
            .blocks
            .first()
            .filter(|b| matches!(b.kind, konijn_markdown::BlockKind::Frontmatter) && b.lines.start == 0)
            .map_or(0, |b| b.lines.end);
        doc.lines.iter().enumerate().skip(start).all(|(li, l)| matches!(l.kind, LineKind::Blank) || o.owner(li).is_some())
    }

    /// Convert to Outline (`konijn_markdown::outline::convert`): the note
    /// as blocks, the caret on its line, as far from the line's end.
    pub fn convert_to_outline(&self) -> EditPlan {
        let before = self.text();
        let text = String::from_utf16_lossy(before);
        let converted = konijn_markdown::outline::convert(&text);
        if converted == text {
            return EditPlan::None;
        }
        let after: Vec<u16> = converted.encode_utf16().collect();
        let head = self.sel().head;
        let li = self.line_of(head);
        let from_end = self.line(li).range.end.saturating_sub(head);
        let model = TextModel::from_utf16(after.clone(), Selection::caret(0));
        let caret = match model.doc().lines.get(li) {
            Some(l) => l.range.end.saturating_sub(from_end).max(l.range.start),
            None => after.len(),
        };
        EditPlan::edit(vec![difference(before, &after)], Selection::caret(caret), EditKind::Other)
    }

    /// Outline notes: what is typed on a blank line starts a block there.
    pub(crate) fn outline_type(&self, typed: &str, options: &EditOptions) -> Option<EditPlan> {
        let sel = self.sel().range();
        // (A marker typed by hand starts the item itself.)
        if !options.outline || !sel.is_empty() || typed.trim().is_empty() || typed.contains('\n') || matches!(typed, "-" | "*" | "+") {
            return None;
        }
        // An empty line (one of spaces is a block's line, after ⇧Return).
        let l = self.line(self.line_of(sel.start));
        if !l.range.is_empty() || l.quote.is_some() || l.block.is_some() {
            return None;
        }
        // The marker first, then what typing does after it (pairs and all).
        let marker = TextEdit::new(sel.clone(), "- ");
        let before = self.text();
        let with = crate::text::applying_utf16(std::slice::from_ref(&marker), before);
        let after = TextModel::from_utf16(with.clone(), Selection::caret(sel.start + 2));
        let typing = EditOptions { outline: false, ..options.clone() };
        let (text, selection) = match after.type_text(typed, &typing) {
            EditPlan::Edit { edits, selection, .. } => (crate::text::applying_utf16(&edits, &with), selection),
            _ => {
                let insert = format!("- {typed}");
                let caret = sel.start + insert.encode_utf16().count();
                return Some(EditPlan::edit(vec![TextEdit::new(sel, insert)], Selection::caret(caret), EditKind::Typing));
            }
        };
        Some(EditPlan::edit(vec![difference(before, &text)], selection, EditKind::Typing))
    }

    /// Outline notes: Return makes a block wherever it is (outside code and
    /// tables): after a block's continuation line, its item's sibling; on
    /// text outside the blocks, a new item.
    pub(crate) fn outline_newline(&self, options: &EditOptions) -> Option<EditPlan> {
        let sel = self.sel().range();
        if !options.outline {
            return None;
        }
        let li = self.line_of(sel.start);
        let l = self.line(li).clone();
        if l.list.is_some() || l.block.is_some() || l.quote.is_some() {
            return None;
        }
        let insert = if l.indent_level > 0 {
            let o = self.outline();
            let i = o.owner(li)?;
            let m = self.line(o.items[i].line).list.clone()?;
            format!("\n{}- ", self.slice(m.indent.clone()))
        } else {
            "\n- ".to_string()
        };
        let caret = sel.start + insert.encode_utf16().count();
        Some(EditPlan::edit(vec![TextEdit::new(sel, insert)], Selection::caret(caret), EditKind::Other))
    }

    /// Outline notes: ⇧Return in a block adds a line to it (its item's
    /// indentation and two spaces).
    pub fn soft_newline_in(&self, options: &EditOptions) -> EditPlan {
        let sel = self.sel().range();
        if options.outline {
            let li = self.line_of(sel.start);
            let o = self.outline();
            if let Some(i) = o.owner(li)
                && let Some(m) = self.line(o.items[i].line).list.clone()
                && self.line(li).block.is_none()
            {
                let insert = format!("\n{}  ", self.slice(m.indent.clone()));
                let caret = sel.start + insert.encode_utf16().count();
                return EditPlan::edit(vec![TextEdit::new(sel, insert)], Selection::caret(caret), EditKind::Other);
            }
        }
        self.soft_newline()
    }

    /// Outline notes: ⌫ at the start of a top-level item's text joins it to
    /// the line above (an empty item goes); at the note's first block,
    /// nothing.
    pub(crate) fn outline_backspace(&self, options: &EditOptions) -> Option<EditPlan> {
        let sel = self.sel().range();
        if !options.outline || !sel.is_empty() {
            return None;
        }
        let li = self.line_of(sel.start);
        let l = self.line(li).clone();
        let m = l.list.clone()?;
        if sel.start != m.prefix.end || m.task.is_some() || !m.indent.is_empty() || l.quote.is_some() {
            return None;
        }
        let doc = self.doc();
        let above = (0..li).rev().find(|&k| !matches!(doc.lines[k].kind, LineKind::Blank) && !matches!(doc.lines[k].kind, LineKind::FrontmatterFence | LineKind::Frontmatter { .. }));
        let Some(p) = above else { return Some(EditPlan::None) };
        let prev = self.line(p).clone();
        let end = prev.range.end;
        let empty = is_blank_units(self.units(m.prefix.end..l.range.end));
        if prev.block.is_some() && !empty {
            // Not into code or a table: the caret goes there.
            return Some(EditPlan::Select { selection: Selection::caret(end) });
        }
        if self.outline().owner(p).is_none() && !empty {
            // Not into a title above the blocks.
            return Some(EditPlan::None);
        }
        Some(EditPlan::edit(vec![TextEdit::new(end..m.prefix.end, "")], Selection::caret(end), EditKind::Deleting))
    }

    /// Outline notes: pasted paragraphs and lists become blocks (the first
    /// goes where the caret is).
    pub fn paste_in(&self, pasted: &str, plain: bool, options: &EditOptions) -> EditPlan {
        let t = pasted.replace("\r\n", "\n");
        let sel = self.sel().range();
        let li = self.line_of(sel.start);
        let l = self.line(li).clone();
        let multi = t.trim_end_matches('\n').contains('\n');
        if !options.outline || !multi || l.block.is_some() || l.quote.is_some() || self.line_of(sel.end) != li {
            return self.paste(pasted, plain);
        }
        // The item's own indentation (its tabs: the depth of new items).
        let (tabs, inline) = match &l.list {
            Some(m) if sel.start >= m.prefix.end => (self.slice(m.indent.clone()), true),
            Some(_) => return self.paste(pasted, plain),
            None if matches!(l.kind, LineKind::Blank) => (String::new(), false),
            None => return self.paste(pasted, plain),
        };
        let level = if tabs.bytes().all(|b| b == b'\t') { tabs.len() } else { l.list.as_ref().map_or(0, |m| m.level) };
        if is_code_like(&t) {
            // Code without fences: its lines as the block's, as they are.
            let body = t.trim_end_matches('\n');
            let mut lines = body.split('\n');
            let mut insert = if inline { String::new() } else { format!("{tabs}- ") };
            insert.push_str(lines.next().unwrap_or(""));
            for l in lines {
                insert.push('\n');
                if !l.trim().is_empty() {
                    insert.push_str(&format!("{tabs}  {l}"));
                }
            }
            let caret = sel.start + insert.encode_utf16().count();
            return EditPlan::edit(vec![TextEdit::new(sel, insert)], Selection::caret(caret), EditKind::Other);
        }
        let items = konijn_markdown::outline::as_items(&t, level);
        let Some((first, rest)) = items.split_first() else { return self.paste(pasted, plain) };
        let mut insert = if inline {
            let body = first.trim_start_matches('\t');
            body.split_once(' ').map_or("", |(_, b)| b).to_string()
        } else {
            first.clone()
        };
        for r in rest {
            insert.push('\n');
            insert.push_str(r);
        }
        let caret = sel.start + insert.encode_utf16().count();
        EditPlan::edit(vec![TextEdit::new(sel, insert)], Selection::caret(caret), EditKind::Other)
    }
}

/// Lines indented that aren't list items (and no fences): code, say.
fn is_code_like(text: &str) -> bool {
    let fenced = text.lines().any(|l| l.trim_start().starts_with("```") || l.trim_start().starts_with("~~~"));
    !fenced && text.lines().any(|l| l.starts_with([' ', '\t']) && !l.trim().is_empty() && !is_list_line(l.trim_start()))
}

fn is_list_line(t: &str) -> bool {
    if t.starts_with("- ") || t.starts_with("* ") || t.starts_with("+ ") || matches!(t, "-" | "*" | "+") {
        return true;
    }
    let digits = t.bytes().take_while(u8::is_ascii_digit).count();
    digits > 0 && (t[digits..].starts_with(". ") || t[digits..].starts_with(") "))
}

/// One edit that turns `a` into `b`.
fn difference(a: &[u16], b: &[u16]) -> TextEdit {
    let head = a.iter().zip(b).take_while(|(x, y)| x == y).count();
    let tail = a[head..].iter().rev().zip(b[head..].iter().rev()).take_while(|(x, y)| x == y).count();
    TextEdit::new(head..a.len() - tail, String::from_utf16_lossy(&b[head..b.len() - tail]))
}

fn is_blank_units(u: &[u16]) -> bool {
    u.iter().all(|&c| c == b' ' as u16 || c == b'\t' as u16)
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

    fn outline_opts() -> EditOptions {
        let mut o = opts();
        o.outline = true;
        o
    }

    fn run_outline(text: &str, f: impl Fn(&TextModel, &EditOptions) -> EditPlan) -> String {
        let (t, sel) = unmark(text);
        let m = TextModel::new(&t, sel);
        apply(&t, f(&m, &outline_opts()), sel)
    }

    #[test]
    fn outline_notes_keep_every_line_in_a_block() {
        // Shapes.
        assert!(TextModel::new("", Selection::caret(0)).is_outline_shaped());
        assert!(TextModel::new("---\na: 1\n---\n- a\n  more\n\t- b\n\n- c\n  | x |\n  |---|\n", Selection::caret(0)).is_outline_shaped());
        assert!(!TextModel::new("- a\nplain\n", Selection::caret(0)).is_outline_shaped());
        assert!(TextModel::new("- a\n\t  > b\n\t  >\n\t  > c\n", Selection::caret(0)).is_outline_shaped());
        // Typing on a blank line starts a block.
        assert_eq!(run_outline("|", |m, o| m.type_text("h", o)), "- h|");
        assert_eq!(run_outline("- a\n|", |m, o| m.type_text("b", o)), "- a\n- b|");
        assert_eq!(run_outline("|", |m, o| m.type_text("(", o)), "- (|)", "pairs as ever");
        // Return: an empty top-level item makes another; text outside blocks
        // and continuation lines make blocks.
        assert_eq!(run_outline("- a\n- |", |m, o| m.newline(o)), "- a\n- \n- |");
        assert_eq!(run_outline("plain|", |m, o| m.newline(o)), "plain\n- |");
        assert_eq!(run_outline("\t- a\n\t  more|", |m, o| m.newline(o)), "\t- a\n\t  more\n\t- |");
        // ⇧Return adds a line to the block.
        assert_eq!(run_outline("\t- a|", |m, o| m.soft_newline_in(o)), "\t- a\n\t  |");
        assert_eq!(run_outline("plain|", |m, o| m.soft_newline_in(o)), "plain\n|");
        // ⌫ at a top-level item's start joins it to the line above.
        assert_eq!(run_outline("- a\n\t- b\n- |c", |m, o| m.backspace(o)), "- a\n\t- b|c");
        assert_eq!(run_outline("- a\n- |", |m, o| m.backspace(o)), "- a|");
        assert_eq!(run_outline("- |a", |m, o| m.backspace(o)), "- |a", "the first block stays");
        assert_eq!(run_outline("# T\n- |a", |m, o| m.backspace(o)), "# T\n- |a", "not into a title");
        assert_eq!(run_outline("# T\n- |", |m, o| m.backspace(o)), "# T|");
        assert_eq!(run_outline("- a\n  ```\n  x\n  ```\n- |b", |m, o| m.backspace(o)), "- a\n  ```\n  x\n  ```|\n- b", "not into code");
        // Pasted paragraphs become blocks.
        assert_eq!(run_outline("- x|", |m, o| m.paste_in("one\n\ntwo\n- three", false, o)), "- xone\n- two\n- three|");
        assert_eq!(run_outline("|", |m, o| m.paste_in("one\ntwo\n\nthree", false, o)), "- one\n  two\n- three|");
        assert_eq!(run_outline("- x|", |m, o| m.paste_in("single", false, o)), "- xsingle|");
        assert_eq!(run_outline("\t- x|", |m, o| m.paste_in("if a:\n    b()\n\nc\n", false, o)), "\t- xif a:\n\t      b()\n\n\t  c|");
        assert_eq!(run_outline("|", |m, o| m.paste_in("def f():\n  pass", false, o)), "- def f():\n    pass|");
        assert_eq!(run_outline("- a\n\t- x|", |m, o| m.paste_in("one\n\ntwo", false, o)), "- a\n\t- xone\n\t- two|");
        assert_eq!(run_outline("|", |m, o| m.type_text("-", o)), "-|", "a marker typed by hand");
        // Convert to Outline.
        assert_eq!(run_outline("# H\nsome te|xt\n", |m, _| m.convert_to_outline()), "- # H\n\t- some te|xt\n");
        assert_eq!(run_outline("- a|", |m, _| m.convert_to_outline()), "- a|");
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
