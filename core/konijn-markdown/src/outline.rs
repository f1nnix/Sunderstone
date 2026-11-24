//! Outlines: a note's list items as blocks, Logseq-style, over plain
//! Markdown (spec-editor.md "Outliner").
//!
//! A **block** is a list item: its line, its continuation lines (indented
//! text right below it, no blank line between) and its children (deeper
//! items, with what is under them). Blank lines inside a list don't end it;
//! a line at the left edge that isn't an item does. Indentation is a tab per
//! level as written; spaces work too (the parser's levels).
//!
//! [`Outline`] finds the blocks of a parsed note. [`as_items`], [`block`],
//! [`append`] and [`append_under_last`] write text as blocks (captures,
//! Extract to Page, agents), the format new blocks have:
//!
//! ```text
//! - Call with Anna #job
//! →- first paragraph
//! →  its second line
//! →- a list's item
//! →→- its child
//! ```
//!
//! (`→` is a tab.)

use crate::model::{Document, LineKind};

/// One block of an [`Outline`]. Lines are indices into `Document::lines`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Item {
    /// The item's own line.
    pub line: usize,
    /// Nesting level, 0 at the top.
    pub level: usize,
    /// After the item's own lines (its line and continuation lines).
    pub content_end: usize,
    /// After its subtree (its last line that isn't blank, plus one).
    pub end: usize,
    /// The item it is under (an index into `Outline::items`).
    pub parent: Option<usize>,
    /// Which list of the note it is in (text at the left edge between
    /// items starts another): siblings share it.
    pub list: usize,
}

/// The blocks of a note, in order.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Outline {
    pub items: Vec<Item>,
    /// Per line: the item whose own lines (or whose subtree's loose lines)
    /// it is.
    owner: Vec<Option<usize>>,
}

impl Outline {
    /// The blocks of `doc`, the parse of `units` (the note's UTF-16 text).
    pub fn new(doc: &Document, units: &[u16]) -> Outline {
        let n = doc.lines.len();
        let mut items: Vec<Item> = Vec::new();
        let mut owner = vec![None; n];
        let mut stack: Vec<usize> = Vec::new();
        let mut list = 0;
        for (li, l) in doc.lines.iter().enumerate() {
            if l.quote.is_some() && l.list.is_none() && l.indent_level == 0 {
                if !stack.is_empty() {
                    list += 1;
                }
                stack.clear();
                continue;
            }
            let attached = match (&l.kind, &l.list) {
                (LineKind::ListItem, Some(m)) => {
                    while stack.last().is_some_and(|&t| items[t].level >= m.level) {
                        stack.pop();
                    }
                    let parent = stack.last().copied();
                    items.push(Item { line: li, level: m.level, content_end: li + 1, end: li + 1, parent, list });
                    let i = items.len() - 1;
                    stack.push(i);
                    owner[li] = Some(i);
                    true
                }
                // (An empty `>` line of a quote under an item is its.)
                (LineKind::Blank, _) if l.quote.is_none() => false,
                _ if stack.is_empty() => false,
                _ => {
                    let indented = units.get(l.range.start).is_some_and(|&c| c == b' ' as u16 || c == b'\t' as u16);
                    if l.indent_level > 0 {
                        // Continuation text of the item one level up.
                        let want = l.indent_level - 1;
                        match stack.iter().rposition(|&s| items[s].level <= want) {
                            Some(p) => {
                                stack.truncate(p + 1);
                                let j = stack[p];
                                if items[j].content_end == li && items[j].end == li {
                                    items[j].content_end = li + 1;
                                }
                                owner[li] = Some(j);
                                true
                            }
                            None => {
                                list += 1;
                                stack.clear();
                                false
                            }
                        }
                    } else if indented {
                        // Code, tables and the like inside the deepest item.
                        let j = *stack.last().unwrap_or(&0);
                        owner[li] = Some(j);
                        true
                    } else {
                        list += 1;
                        stack.clear();
                        false
                    }
                }
            };
            if attached {
                for &s in &stack {
                    items[s].end = li + 1;
                }
            }
        }
        Outline { items, owner }
    }

    /// The item whose line or continuation lines `line` is (also for loose
    /// lines of its subtree, such as code under it).
    pub fn owner(&self, line: usize) -> Option<usize> {
        self.owner.get(line).copied().flatten()
    }

    /// The item at `line` or, on a blank line inside a list, the one above.
    pub fn at_or_above(&self, line: usize) -> Option<usize> {
        if let Some(i) = self.owner(line) {
            return Some(i);
        }
        // A blank line between items belongs to the deepest open one.
        self.items.iter().rposition(|it| it.line < line && it.end > line)
    }

    /// The item starting at `line`.
    pub fn item_at(&self, line: usize) -> Option<usize> {
        self.items.iter().position(|it| it.line == line)
    }

    pub fn children(&self, i: usize) -> Vec<usize> {
        (i + 1..self.items.len()).take_while(|&j| self.items[j].line < self.items[i].end).filter(|&j| self.items[j].parent == Some(i)).collect()
    }

    pub fn has_children(&self, i: usize) -> bool {
        self.items.get(i + 1).is_some_and(|c| c.parent == Some(i))
    }

    pub fn previous_sibling(&self, i: usize) -> Option<usize> {
        let it = &self.items[i];
        (0..i)
            .rev()
            .take_while(|&j| self.items[j].level >= it.level && self.items[j].list == it.list)
            .find(|&j| self.items[j].parent == it.parent && self.items[j].level == it.level)
    }

    pub fn next_sibling(&self, i: usize) -> Option<usize> {
        let it = &self.items[i];
        let j = (i + 1..self.items.len()).find(|&j| self.items[j].line >= it.end)?;
        let s = &self.items[j];
        (s.parent == it.parent && s.level == it.level && s.list == it.list).then_some(j)
    }

    /// The items `i` is under, outermost first.
    pub fn ancestors(&self, i: usize) -> Vec<usize> {
        let mut out = Vec::new();
        let mut p = self.items[i].parent;
        while let Some(j) = p {
            out.push(j);
            p = self.items[j].parent;
        }
        out.reverse();
        out
    }
}

// ----- writing blocks ------------------------------------------------------------

/// A line of a list: its leading whitespace, its marker and its text.
fn list_line(line: &str) -> Option<(&str, String, &str)> {
    let body = line.trim_start_matches([' ', '\t']);
    let ws = &line[..line.len() - body.len()];
    let (marker, rest) = if let Some(rest) = body.strip_prefix(['-', '*', '+']) {
        ("-".to_string(), rest)
    } else {
        let digits = body.bytes().take_while(u8::is_ascii_digit).count();
        if digits == 0 || digits > 9 {
            return None;
        }
        let delim = body[digits..].chars().next().filter(|c| matches!(c, '.' | ')'))?;
        (format!("{}{delim}", &body[..digits]), &body[digits + 1..])
    };
    if !(rest.is_empty() || rest.starts_with([' ', '\t'])) {
        return None;
    }
    Some((ws, marker, rest.trim()))
}

fn is_rule(line: &str) -> bool {
    let t = line.trim();
    t.len() >= 3 && (t.chars().all(|c| c == '-') || t.chars().all(|c| c == '*') || t.chars().all(|c| c == '_'))
}

/// Where fenced code, a table, a quote or display math starting at line `i`
/// ends (past its last line).
fn raw_end(lines: &[&str], i: usize) -> Option<usize> {
    let t = lines[i].trim_start();
    let fence = ["```", "~~~", "$$"].into_iter().find(|f| t.starts_with(f));
    if let Some(f) = fence {
        if f == "$$" && t.len() > 4 && t.trim_end().ends_with("$$") {
            return Some(i + 1);
        }
        let close = lines[i + 1..].iter().position(|l| l.trim_start().starts_with(f)).map_or(lines.len(), |k| i + 1 + k + 1);
        return Some(close);
    }
    let starts = |l: &str, c: char| l.trim_start().starts_with(c);
    for c in ['|', '>'] {
        if starts(t, c) {
            let n = lines[i..].iter().take_while(|l| starts(l, c)).count();
            return Some(i + n);
        }
    }
    None
}

fn is_heading(line: &str) -> bool {
    let hashes = line.bytes().take_while(|&b| b == b'#').count();
    (1..=6).contains(&hashes) && line[hashes..].starts_with(' ')
}

fn width(ws: &str) -> usize {
    ws.chars().fold(0, |w, c| if c == '\t' { (w / 4 + 1) * 4 } else { w + 1 })
}

/// One item `depth` deep with its continuation lines.
fn item(depth: usize, marker: &str, text: &str, more: &[&str]) -> Vec<String> {
    let tabs = "\t".repeat(depth);
    let text = text.trim();
    let mut out = vec![if text.is_empty() { format!("{tabs}{marker}") } else { format!("{tabs}{marker} {text}") }];
    out.extend(more.iter().map(|m| m.trim()).filter(|m| !m.is_empty()).map(|m| format!("{tabs}  {m}")));
    out
}

enum Unit<'a> {
    Para(Vec<&'a str>),
    /// Fenced code, a table, a quote or display math: kept as it is, the
    /// content of the item before it.
    Raw(Vec<&'a str>),
    Heading(&'a str),
    /// (level, marker, text, continuation lines)
    List(Vec<(usize, String, &'a str, Vec<&'a str>)>),
}

fn units(text: &str) -> Vec<Unit<'_>> {
    let lines: Vec<&str> = text.lines().collect();
    let mut out = Vec::new();
    let mut i = 0;
    while i < lines.len() {
        let line = lines[i];
        if line.trim().is_empty() || is_rule(line) {
            i += 1;
            continue;
        }
        if let Some(end) = raw_end(&lines, i) {
            out.push(Unit::Raw(lines[i..end].to_vec()));
            i = end;
            continue;
        }
        if list_line(line).is_some() {
            let mut items: Vec<(usize, String, &str, Vec<&str>)> = Vec::new();
            let mut stack: Vec<usize> = Vec::new();
            while i < lines.len() {
                let line = lines[i];
                if let Some((ws, marker, rest)) = list_line(line) {
                    let w = width(ws);
                    while stack.last().is_some_and(|&t| t > w) {
                        stack.pop();
                    }
                    if stack.last().is_none_or(|&t| t < w) {
                        stack.push(w);
                    }
                    items.push((stack.len() - 1, marker, rest, Vec::new()));
                    i += 1;
                } else if line.trim().is_empty() {
                    let next = lines[i..].iter().position(|l| !l.trim().is_empty()).map(|k| i + k);
                    match next {
                        Some(j) if list_line(lines[j]).is_some() => i = j,
                        _ => break,
                    }
                } else if line.starts_with([' ', '\t']) && !items.is_empty() {
                    if let Some(last) = items.last_mut() {
                        last.3.push(line);
                    }
                    i += 1;
                } else {
                    break;
                }
            }
            out.push(Unit::List(items));
            continue;
        }
        if is_heading(line) {
            out.push(Unit::Heading(line));
            i += 1;
            continue;
        }
        let mut para = Vec::new();
        while i < lines.len()
            && !lines[i].trim().is_empty()
            && list_line(lines[i]).is_none()
            && !is_rule(lines[i])
            && !is_heading(lines[i])
            && (para.is_empty() || raw_end(&lines, i).is_none())
        {
            para.push(lines[i]);
            i += 1;
        }
        out.push(Unit::Para(para));
    }
    out
}

fn render(units: &[Unit<'_>], depth: usize) -> Vec<String> {
    let mut out = Vec::new();
    let mut after_colon = false;
    for u in units {
        match u {
            Unit::Heading(h) => {
                out.extend(item(depth, "-", h, &[]));
                after_colon = false;
            }
            Unit::Para(p) => {
                out.extend(item(depth, "-", p[0], &p[1..]));
                after_colon = p.last().is_some_and(|l| l.trim_end_matches(['*', '_', ' ']).ends_with(':'));
            }
            Unit::Raw(raw) => {
                // Under the item before it (an empty one when there is none).
                if out.is_empty() {
                    out.push(format!("{}-", "\t".repeat(depth)));
                }
                let tabs = out.last().map_or(depth, |l| l.bytes().take_while(|&b| b == b'\t').count());
                let cut = raw.iter().filter(|l| !l.trim().is_empty()).map(|l| l.len() - l.trim_start().len()).min().unwrap_or(0);
                for l in raw {
                    let l = l.get(cut..).unwrap_or(l.trim_start());
                    out.push(if l.is_empty() { String::new() } else { format!("{}  {l}", "\t".repeat(tabs)) });
                }
                after_colon = false;
            }
            Unit::List(items) => {
                let d = if after_colon { depth + 1 } else { depth };
                for (level, marker, text, more) in items {
                    out.extend(item(d + level, marker, text, more));
                }
                after_colon = false;
            }
        }
    }
    out
}

/// A note made an outline (Convert to Outline): a heading becomes a block
/// (`- ## Heading`) with what follows it, up to the next heading of its
/// level or above, under it; a paragraph becomes a block (its other lines
/// its continuation lines); lists keep their structure, a level in under
/// their heading; code, tables, quotes and math become the content of the
/// block before them; rules go. Frontmatter and blank lines stay. A note
/// that is an outline already comes back as it is.
pub fn convert(text: &str) -> String {
    // An item whose text opens a fence (`- ```lang`) becomes an empty item
    // with the code under it, where the parser finds where it ends.
    let split = fences_under_items(text);
    let text = split.as_deref().unwrap_or(text);
    let doc = crate::parse(text);
    let units: Vec<u16> = text.encode_utf16().collect();
    let outline = Outline::new(&doc, &units);
    let lines: Vec<&str> = text.split('\n').collect();
    let mut out: Vec<String> = Vec::with_capacity(lines.len());
    // Levels of the headings above, outermost first.
    let mut headings: Vec<usize> = Vec::new();
    // Where the last block's line is (its tabs), for content under it.
    let mut last: Option<usize> = None;
    let tabs = |n: usize| "\t".repeat(n);
    let mut li = 0;
    while li < doc.lines.len() {
        let l = &doc.lines[li];
        let line = lines.get(li).copied().unwrap_or("");
        let base = headings.len();
        match &l.kind {
            LineKind::FrontmatterFence | LineKind::Frontmatter { .. } => out.push(line.to_string()),
            _ if line.trim().is_empty() => out.push(String::new()),
            _ if outline.owner(li).is_some() => {
                // A list's line: in under the headings above it.
                let item = outline.owner(li).map(|i| &outline.items[i]);
                if item.is_some_and(|it| it.line == li) {
                    last = Some(base + item.map_or(0, |it| it.level));
                }
                out.push(format!("{}{line}", tabs(base)));
            }
            LineKind::Heading { level, .. } if l.quote.is_none() => {
                while headings.last().is_some_and(|&h| h >= *level) {
                    headings.pop();
                }
                let depth = headings.len();
                out.push(format!("{}- {}", tabs(depth), line.trim()));
                last = Some(depth);
                headings.push(*level);
            }
            LineKind::Hr => {}
            _ if l.block.is_some() || l.quote.is_some() => {
                // Under the block before it (an empty one when there is none).
                let under = match last {
                    Some(d) => d,
                    None => {
                        out.push(format!("{}-", tabs(base)));
                        last = Some(base);
                        base
                    }
                };
                let block = l.block;
                while li < doc.lines.len() && (doc.lines[li].block == block && block.is_some() || block.is_none() && doc.lines[li].quote.is_some() && outline.owner(li).is_none()) {
                    let raw = lines.get(li).copied().unwrap_or("");
                    out.push(if raw.trim().is_empty() { String::new() } else { format!("{}  {raw}", tabs(under)) });
                    li += 1;
                }
                continue;
            }
            _ => {
                // A paragraph: one block.
                let mut para = vec![line.trim()];
                let mut k = li + 1;
                while k < doc.lines.len()
                    && matches!(doc.lines[k].kind, LineKind::Paragraph | LineKind::Embed { .. })
                    && doc.lines[k].block.is_none()
                    && doc.lines[k].quote.is_none()
                    && outline.owner(k).is_none()
                {
                    para.push(lines.get(k).copied().unwrap_or("").trim());
                    k += 1;
                }
                out.extend(item(base, "-", para[0], &para[1..]));
                last = Some(base);
                li = k;
                continue;
            }
        }
        li += 1;
    }
    out.join("\n")
}

/// `text` with each `- ```lang` item split into `-` and `  ```lang` under
/// it; `None` when there is none.
fn fences_under_items(text: &str) -> Option<String> {
    let mut changed = false;
    let lines: Vec<String> = text
        .split('\n')
        .map(|line| {
            if let Some((ws, marker, rest)) = list_line(line)
                && (rest.starts_with("```") || rest.starts_with("~~~"))
            {
                changed = true;
                format!("{ws}{marker}\n{ws}{}  {rest}", " ".repeat(marker.chars().count() - 1))
            } else {
                line.to_string()
            }
        })
        .collect();
    changed.then(|| lines.join("\n"))
}

/// `text` as outline items `depth` deep: a paragraph is one item (its other
/// lines its continuation lines), a list keeps its nesting (and goes under a
/// paragraph ending in “:” right above it), a heading becomes an item; blank
/// lines and rules go.
pub fn as_items(text: &str, depth: usize) -> Vec<String> {
    render(&units(text), depth)
}

/// A new top-level block: `title` as its item with `body`'s items under
/// it; without a title, `body`'s first paragraph is the item. Empty when
/// there's nothing.
pub fn block(title: Option<&str>, body: &str) -> Vec<String> {
    let title = title.map(str::trim).filter(|t| !t.is_empty());
    let us = units(body);
    match title {
        Some(t) => {
            let mut out = item(0, "-", &t.split_whitespace().collect::<Vec<_>>().join(" "), &[]);
            out.extend(render(&us, 1));
            out
        }
        None => match us.split_first() {
            None => Vec::new(),
            Some((Unit::Para(p), rest)) => {
                let mut out = item(0, "-", p[0], &p[1..]);
                out.extend(render(rest, 1));
                out
            }
            Some(_) => render(&us, 0),
        },
    }
}

/// UTF-16 length.
fn u16len(s: &str) -> usize {
    s.encode_utf16().count()
}

/// `text` without the blank lines (and spaces) at its end.
fn trimmed_end(text: &str) -> &str {
    text.trim_end_matches(|c: char| c.is_whitespace())
}

/// `text` with `lines` below its last line (the blank lines at its end
/// go), ending with a line break; and the UTF-16 offset of the end of the
/// first added line (where the caret goes).
pub fn append(text: &str, lines: &[String]) -> (String, usize) {
    let mut kept = trimmed_end(text);
    // An empty item left at the end takes the new block.
    let last = kept.rsplit('\n').next().unwrap_or("");
    if last == "-" && lines.first().is_some_and(|l| l.starts_with('-')) {
        kept = trimmed_end(&kept[..kept.len() - 1]);
    }
    let mut out = String::with_capacity(kept.len() + 64);
    out.push_str(kept);
    if !kept.is_empty() {
        out.push('\n');
    }
    let caret = u16len(&out) + lines.first().map_or(0, |l| u16len(l));
    for l in lines {
        out.push_str(l);
        out.push('\n');
    }
    (out, caret)
}

/// `text` with `lines` under its last top-level item, after what is under
/// it already; the caret offset as [`append`]. `None` without one.
pub fn append_under_last(text: &str, lines: &[String]) -> Option<(String, usize)> {
    let doc = crate::parse(text);
    let units: Vec<u16> = text.encode_utf16().collect();
    let outline = Outline::new(&doc, &units);
    let last = outline.items.iter().rev().find(|it| it.level == 0)?;
    let end_line = last.end - 1;
    let at = doc.lines[end_line].range.end;
    let at_byte = byte_of(text, at);
    let mut out = String::with_capacity(text.len() + 64);
    out.push_str(&text[..at_byte]);
    let mut caret = 0;
    for (k, l) in lines.iter().enumerate() {
        out.push('\n');
        out.push_str(l);
        if k == 0 {
            caret = u16len(&out);
        }
    }
    let rest = &text[at_byte..];
    if rest.is_empty() {
        out.push('\n');
    } else {
        out.push_str(rest);
    }
    Some((out, caret))
}

/// The byte offset of UTF-16 offset `at` in `text`.
pub fn byte_of(text: &str, at: usize) -> usize {
    let mut units = 0;
    for (i, c) in text.char_indices() {
        if units >= at {
            return i;
        }
        units += c.len_utf16();
    }
    text.len()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn outline(text: &str) -> Outline {
        let units: Vec<u16> = text.encode_utf16().collect();
        Outline::new(&crate::parse(text), &units)
    }

    fn shape(text: &str) -> Vec<(usize, usize, usize, usize, Option<usize>)> {
        outline(text).items.iter().map(|i| (i.line, i.level, i.content_end, i.end, i.parent)).collect()
    }

    #[test]
    fn items_continuation_lines_and_children() {
        let t = "- a\n  a2\n\t- b\n\t  b2\n\t\t- c\n\t- d\n- e\ntext\n- f";
        assert_eq!(
            shape(t),
            vec![(0, 0, 2, 6, None), (2, 1, 4, 5, Some(0)), (4, 2, 5, 5, Some(1)), (5, 1, 6, 6, Some(0)), (6, 0, 7, 7, None), (8, 0, 9, 9, None)]
        );
        let o = outline(t);
        assert_eq!(o.owner(1), Some(0));
        assert_eq!(o.owner(3), Some(1));
        assert_eq!(o.owner(7), None);
        assert_eq!(o.children(0), vec![1, 3]);
        assert!(o.has_children(1) && !o.has_children(2));
        assert_eq!(o.previous_sibling(3), Some(1));
        assert_eq!(o.next_sibling(1), Some(3));
        assert_eq!(o.next_sibling(3), None);
        assert_eq!(o.previous_sibling(1), None);
        assert_eq!(o.next_sibling(0), Some(4));
        assert_eq!(o.next_sibling(4), None, "text at the left edge ends the list");
        assert_eq!(o.previous_sibling(5), None);
        assert_eq!(o.ancestors(2), vec![0, 1]);
    }

    #[test]
    fn blank_lines_dont_end_a_list_but_trail_outside_it() {
        let t = "- a\n\n\t- b\n\n- c\n\n";
        assert_eq!(shape(t), vec![(0, 0, 1, 3, None), (2, 1, 3, 3, Some(0)), (4, 0, 5, 5, None)]);
        assert_eq!(outline(t).at_or_above(1), Some(0));
        assert_eq!(outline(t).at_or_above(3), None);
        assert_eq!(outline(t).previous_sibling(1), None);
        assert_eq!(outline(t).previous_sibling(2), Some(0));
        assert_eq!(outline(t).next_sibling(0), Some(2));
    }

    #[test]
    fn spaces_tasks_numbers_and_code_under_items() {
        let t = "1. one\n   - [ ] sub\n2. two\n\t```\n\tcode\n\t```\n# H\n- x";
        let o = outline(t);
        assert_eq!(o.items.len(), 4);
        assert_eq!(o.items[1].parent, Some(0));
        assert_eq!(o.items[2].end, 6, "code under an item is its");
        assert_eq!(o.items[3].parent, None);
    }

    #[test]
    fn convert_makes_a_note_an_outline() {
        let text = "---\ntags: x\n---\n# Title\nIntro line\nmore\n\n## Part\n- a\n\t- b\n\nText\n```\ncode\n  in\n```\n---\n| x |\n|---|\n> said\n## Next\n### Sub\n- c\n";
        let want = "---\ntags: x\n---\n- # Title\n\t- Intro line\n\t  more\n\n\t- ## Part\n\t\t- a\n\t\t\t- b\n\n\t\t- Text\n\t\t  ```\n\t\t  code\n\t\t    in\n\t\t  ```\n\t\t  | x |\n\t\t  |---|\n\t\t  > said\n\t- ## Next\n\t\t- ### Sub\n\t\t\t- c\n";
        assert_eq!(convert(text), want);
        // An outline already: as it is (and so is what convert makes).
        assert_eq!(convert(want), want);
        let outline = "- a\n\t- b\n  more\n- c\n  ```\n  x\n  ```\n";
        assert_eq!(convert(outline), outline);
        // Code first: under an empty block.
        assert_eq!(convert("```\nx\n```"), "-\n  ```\n  x\n  ```");
        // A fence on an item's line: the code under an empty item.
        assert_eq!(convert("## H\n- ```tasks\n  x\n  ```\n## I\n"), "- ## H\n\t-\n\t  ```tasks\n\t  x\n\t  ```\n- ## I\n");
        // Empty quote lines under an item stay.
        assert_eq!(convert("- a\n\t  > b\n\t  >\n\t  > c"), "- a\n\t  > b\n\t  >\n\t  > c");
    }

    #[test]
    fn tables_code_and_quotes_under_an_item_are_its_content() {
        let t = "- a\n  | x | y |\n  |---|---|\n  | 1 | 2 |\n\t- child\n- b\n  ```\n  code\n  ```\n  > quote\n- c\n";
        let doc = crate::parse(t);
        let levels: Vec<usize> = doc.lines.iter().map(|l| l.indent_level).collect();
        assert_eq!(levels, vec![0, 1, 1, 1, 0, 0, 1, 1, 1, 1, 0, 0]);
        assert_eq!(shape(t), vec![(0, 0, 4, 5, None), (4, 1, 5, 5, Some(0)), (5, 0, 10, 10, None), (10, 0, 11, 11, None)]);
    }

    #[test]
    fn text_becomes_items() {
        assert_eq!(as_items("one\ntwo\n\nthree", 0), vec!["- one", "  two", "- three"]);
        assert_eq!(as_items("Things:\n- a\n  more\n\t- b\n* c\n3) d", 1), vec!["\t- Things:", "\t\t- a", "\t\t  more", "\t\t\t- b", "\t\t- c", "\t\t3) d"]);
        assert_eq!(as_items("## Head\n---\n- [ ] task", 0), vec!["- ## Head", "- [ ] task"]);
        assert_eq!(as_items("  \n\n", 0), Vec::<String>::new());
        assert_eq!(as_items("- a\n\n- b", 0), vec!["- a", "- b"]);
        // Code, tables and quotes go under the item before them, as they are.
        assert_eq!(
            as_items("Code:\n```rust\nfn a() {\n\n    b();\n}\n```\n| x | y |\n|---|---|\n> said", 1),
            vec!["\t- Code:", "\t  ```rust", "\t  fn a() {", "", "\t      b();", "\t  }", "\t  ```", "\t  | x | y |", "\t  |---|---|", "\t  > said"]
        );
        assert_eq!(as_items("| a |\n|---|", 0), vec!["-", "  | a |", "  |---|"]);
    }

    #[test]
    fn blocks_have_a_title_or_their_first_paragraph() {
        assert_eq!(block(Some(" Call  Anna "), "notes\n\n- x"), vec!["- Call Anna", "\t- notes", "\t- x"]);
        assert_eq!(block(None, "first\nsecond\n\nnext"), vec!["- first", "  second", "\t- next"]);
        assert_eq!(block(None, "- a\n- b"), vec!["- a", "- b"]);
        assert!(block(None, " ").is_empty());
        assert_eq!(block(Some(""), "x"), vec!["- x"]);
    }

    #[test]
    fn appending() {
        let lines = vec!["- new".to_string(), "\t- child".to_string()];
        assert_eq!(append("", &lines), ("- new\n\t- child\n".into(), 5));
        assert_eq!(append("- a\n\n\n", &lines), ("- a\n- new\n\t- child\n".into(), 9));
        assert_eq!(append("---\nx: 1\n---\n", &lines).0, "---\nx: 1\n---\n- new\n\t- child\n");
        let under = vec!["\t- more".to_string()];
        assert_eq!(append_under_last("- a\n- b\n\t- c\n", &under), Some(("- a\n- b\n\t- c\n\t- more\n".into(), 20)));
        assert_eq!(append_under_last("- a\n- b\ntext", &under), Some(("- a\n- b\n\t- more\ntext".into(), 15)));
        assert_eq!(append_under_last("no items", &under), None);
        let new = vec!["- ".to_string()];
        assert_eq!(append("- a\n- \n", &new), ("- a\n- \n".into(), 6), "an empty item at the end is reused");
        assert_eq!(append("- a\n-", &lines).0, "- a\n- new\n\t- child\n");
    }
}
