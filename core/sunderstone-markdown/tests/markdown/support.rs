//! Port of `SunderstoneMarkdownTests/Support.swift`.

#![allow(dead_code)]

use std::ops::Range;
use std::path::{Path, PathBuf};

use sunderstone_markdown::*;

// ----- helpers ---------------------------------------------------------------

pub fn u16s(s: &str) -> Vec<u16> {
    s.encode_utf16().collect()
}

/// The text of a UTF-16 range.
pub fn slice(text: &str, r: &Range<usize>) -> String {
    let u = u16s(text);
    String::from_utf16_lossy(&u[r.clone()])
}

/// Structural invariants every parse result must satisfy; returns the first
/// violation.
pub fn invariant_violation(text: &str, d: &Document) -> Option<String> {
    invariant_violation_utf16(&u16s(text), d)
}

/// [`invariant_violation`] on UTF-16 code units.
pub fn invariant_violation_utf16(u: &[u16], d: &Document) -> Option<String> {
    let boundary =
        |i: usize| i == 0 || i >= u.len() || !(u[i - 1] & 0xFC00 == 0xD800 && u[i] & 0xFC00 == 0xDC00);
    if d.lines.is_empty() {
        return Some("no lines".into());
    }
    let preview = String::from_utf16_lossy(&u[..u.len().min(200)]);
    let mut pos = 0;
    for (i, l) in d.lines.iter().enumerate() {
        let ctx = || format!("line {i} {l:?} of {preview:?}");
        if l.range.start != pos {
            return Some(format!("line start {}", ctx()));
        }
        if l.range.end > u.len() || l.range.start > l.range.end {
            return Some(format!("line end {}", ctx()));
        }
        if u[l.range.clone()].contains(&0x0A) {
            return Some(format!("newline in line {}", ctx()));
        }
        pos = l.range.end + 1;
        let within = |r: &Range<usize>, what: &str| -> Option<String> {
            if r.start > r.end {
                return Some(format!("{what} {r:?} reversed: {}", ctx()));
            }
            if !(r.start >= l.range.start && r.end <= l.range.end) {
                return Some(format!("{what} {r:?} outside line {:?}: {}", l.range, ctx()));
            }
            if !(boundary(r.start) && boundary(r.end)) {
                return Some(format!("{what} {r:?} splits a surrogate pair: {}", ctx()));
            }
            None
        };
        if let Some(v) = within(&l.content, "content") {
            return Some(v);
        }
        if let Some(q) = &l.quote {
            if let Some(v) = within(&q.range, "quote") {
                return Some(v);
            }
            if q.depth < 1 || q.range.start != l.range.start {
                return Some(format!("quote {}", ctx()));
            }
            if l.content.start < q.range.end {
                return Some(format!("content before quote prefix: {}", ctx()));
            }
        }
        if (l.kind == LineKind::ListItem) != l.list.is_some() {
            return Some(format!("list marker {}", ctx()));
        }
        if let Some(m) = &l.list {
            for (r, w) in [(&m.indent, "indent"), (&m.marker, "marker"), (&m.prefix, "prefix")] {
                if let Some(v) = within(r, w) {
                    return Some(v);
                }
            }
            if m.prefix.end != l.content.start {
                return Some(format!("prefix end {}", ctx()));
            }
            if !(m.indent.end <= m.marker.start && m.marker.end <= m.prefix.end) {
                return Some(format!("marker order {}", ctx()));
            }
            if let Some(t) = &m.task {
                if let Some(v) = within(&t.range, "task") {
                    return Some(v);
                }
                if !(t.range.start >= m.marker.end && t.range.end <= m.prefix.end) {
                    return Some(format!("task {}", ctx()));
                }
            }
        }
        match &l.kind {
            LineKind::Heading { level, marker, closing } => {
                if !(1..=6).contains(level) {
                    return Some(format!("level {}", ctx()));
                }
                if let Some(v) = within(marker, "heading marker") {
                    return Some(v);
                }
                if marker.end != l.content.start {
                    return Some(format!("heading marker end {}", ctx()));
                }
                if let Some(c) = closing {
                    if let Some(v) = within(c, "closing") {
                        return Some(v);
                    }
                    if c.start < l.content.end {
                        return Some(format!("closing {}", ctx()));
                    }
                }
            }
            LineKind::CalloutHeader { marker, title, .. } => {
                if let Some(v) = within(marker, "callout marker").or_else(|| within(title, "callout title")) {
                    return Some(v);
                }
                if marker.end > title.start || *title != l.content {
                    return Some(format!("callout {}", ctx()));
                }
            }
            LineKind::Math { tex } => {
                if let Some(v) = within(tex, "tex") {
                    return Some(v);
                }
            }
            LineKind::Frontmatter { key, value, item } => {
                for r in [key, value, item].into_iter().flatten() {
                    if let Some(v) = within(r, "frontmatter") {
                        return Some(v);
                    }
                }
            }
            LineKind::TableRow { cells, pipes, .. } => {
                if cells.is_empty() {
                    return Some(format!("no cells {}", ctx()));
                }
                for c in cells {
                    if let Some(v) = within(c, "cell") {
                        return Some(v);
                    }
                }
                for p in pipes {
                    if let Some(v) = within(p, "pipe") {
                        return Some(v);
                    }
                    if p.len() != 1 || u[p.start] != 0x7C {
                        return Some(format!("pipe {}", ctx()));
                    }
                }
                for k in 1..cells.len() {
                    if cells[k - 1].end > cells[k].start {
                        return Some(format!("cells {}", ctx()));
                    }
                }
            }
            LineKind::FootnoteDef { label } => {
                if let Some(v) = within(label, "label") {
                    return Some(v);
                }
                if label.end != l.content.start {
                    return Some(format!("label end {}", ctx()));
                }
            }
            _ => {}
        }
        let mut last = 0;
        for x in &l.inlines {
            if let Some(v) = within(&x.range, "inline") {
                return Some(v);
            }
            if x.range.start < last {
                return Some(format!("inlines unsorted: {}", ctx()));
            }
            last = x.range.start;
            if x.content.start > x.content.end || !(x.content.start >= x.range.start && x.content.end <= x.range.end) {
                return Some(format!("content outside inline {x:?}: {}", ctx()));
            }
            if !(boundary(x.content.start) && boundary(x.content.end)) {
                return Some(format!("inline content boundary {}", ctx()));
            }
            let mut mlast = x.range.start;
            for m in &x.marks {
                if m.start > m.end || !(m.start >= mlast && m.end <= x.range.end) {
                    return Some(format!("mark {m:?} of {x:?}: {}", ctx()));
                }
                if !(boundary(m.start) && boundary(m.end)) {
                    return Some(format!("mark boundary {}", ctx()));
                }
                mlast = m.end;
            }
        }
        for (a, x) in l.inlines.iter().enumerate() {
            for y in &l.inlines[a + 1..] {
                let disjoint = x.range.end <= y.range.start || y.range.end <= x.range.start;
                let nested = (x.range.start <= y.range.start && y.range.end <= x.range.end)
                    || (y.range.start <= x.range.start && x.range.end <= y.range.end);
                if !(disjoint || nested) {
                    return Some(format!("overlapping inlines {x:?} {y:?}: {}", ctx()));
                }
            }
        }
        if let Some(b) = l.block
            && !(b < d.blocks.len() && d.blocks[b].lines.contains(&i))
        {
            return Some(format!("block index {}", ctx()));
        }
    }
    if pos != u.len() + 1 {
        return Some("lines don't cover the text".into());
    }
    for (k, b) in d.blocks.iter().enumerate() {
        if !(b.lines.start < b.lines.end && b.lines.end <= d.lines.len()) {
            return Some(format!("block {k} lines"));
        }
        if b.range.start != d.lines[b.lines.start].range.start {
            return Some(format!("block {k} start"));
        }
        if b.range.end != d.lines[b.lines.end - 1].range.end {
            return Some(format!("block {k} end"));
        }
        for j in b.lines.clone() {
            let Some(owner) = d.lines[j].block else {
                return Some(format!("block member without block index: block {k} line {j}"));
            };
            let o = &d.blocks[owner].lines;
            if !(owner == k || (o.start <= b.lines.start && b.lines.end <= o.end)) {
                return Some(format!("block {k} line {j}"));
            }
        }
    }
    None
}

/// Parse and check the invariants.
#[track_caller]
pub fn doc(text: &str) -> Document {
    let d = parse(text);
    let v = invariant_violation(text, &d);
    assert!(v.is_none(), "{}", v.unwrap_or_default());
    d
}

/// An inline's kind with its full text and content text.
#[derive(Clone, Debug, PartialEq)]
pub struct Span {
    pub kind: InlineKind,
    pub text: String,
    pub content: String,
}

pub fn span(kind: InlineKind, text: &str, content: &str) -> Span {
    Span { kind, text: text.into(), content: content.into() }
}

/// Inline kinds with their full text and content text for a one-line
/// paragraph.
#[track_caller]
pub fn spans(text: &str) -> Vec<Span> {
    let d = doc(text);
    d.lines[0]
        .inlines
        .iter()
        .map(|x| Span { kind: x.kind.clone(), text: slice(text, &x.range), content: slice(text, &x.content) })
        .collect()
}

#[track_caller]
pub fn marks(text: &str, idx: usize) -> Vec<String> {
    let d = doc(text);
    d.lines[0].inlines[idx].marks.iter().map(|m| slice(text, m)).collect()
}

#[track_caller]
pub fn kinds_of(text: &str) -> Vec<InlineKind> {
    spans(text).into_iter().map(|s| s.kind).collect()
}

pub fn wiki(target: &str, heading: Option<&str>, embed: bool) -> InlineKind {
    InlineKind::WikiLink { target: target.into(), heading: heading.map(Into::into), embed }
}

pub fn link(url: &str) -> InlineKind {
    InlineKind::Link { url: url.into() }
}

pub fn url(url: &str) -> InlineKind {
    InlineKind::Url { url: url.into() }
}

// ----- pattern helpers -------------------------------------------------------

pub type R = Range<usize>;

pub fn heading(k: &LineKind) -> Option<(usize, R, Option<R>)> {
    if let LineKind::Heading { level, marker, closing } = k { Some((*level, marker.clone(), closing.clone())) } else { None }
}

pub fn frontmatter_of(k: &LineKind) -> Option<(Option<R>, Option<R>, Option<R>)> {
    if let LineKind::Frontmatter { key, value, item } = k {
        Some((key.clone(), value.clone(), item.clone()))
    } else {
        None
    }
}

pub fn table_row(k: &LineKind) -> Option<(bool, Vec<R>, Vec<R>)> {
    if let LineKind::TableRow { header, cells, pipes } = k {
        Some((*header, cells.clone(), pipes.clone()))
    } else {
        None
    }
}

pub fn callout(k: &LineKind) -> Option<(String, Option<char>, R, R)> {
    if let LineKind::CalloutHeader { callout, fold, marker, title } = k {
        Some((callout.clone(), *fold, marker.clone(), title.clone()))
    } else {
        None
    }
}

pub fn tex(k: &LineKind) -> Option<R> {
    if let LineKind::Math { tex } = k { Some(tex.clone()) } else { None }
}

pub fn footnote_label(k: &LineKind) -> Option<R> {
    if let LineKind::FootnoteDef { label } = k { Some(label.clone()) } else { None }
}

pub fn is_embed(k: &LineKind) -> bool {
    matches!(k, LineKind::Embed { .. })
}

pub fn is_closing_fence(k: &LineKind) -> bool {
    matches!(k, LineKind::CodeFence { open: false, .. })
}

pub fn is_opening_fence(k: &LineKind) -> bool {
    matches!(k, LineKind::CodeFence { open: true, .. })
}

pub fn fence(open: bool, lang: &str) -> LineKind {
    LineKind::CodeFence { open, lang: lang.into() }
}

pub fn is_wiki_link(k: &InlineKind) -> bool {
    matches!(k, InlineKind::WikiLink { .. })
}

pub fn is_image(k: &InlineKind) -> bool {
    matches!(k, InlineKind::Image { .. })
}

pub fn is_autolink(k: &InlineKind) -> bool {
    matches!(k, InlineKind::Autolink { .. })
}

pub fn is_math(k: &BlockKind) -> bool {
    matches!(k, BlockKind::Math { .. })
}

pub fn is_table(k: &BlockKind) -> bool {
    matches!(k, BlockKind::Table { .. })
}

/// `env!("CARGO_MANIFEST_DIR")/../../SampleVault`.
pub fn sample_vault_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../SampleVault")
}

/// The SampleVault notes, sorted by path.
pub fn sample_vault() -> Vec<(String, String)> {
    fn walk(dir: &Path, out: &mut Vec<(String, String)>) {
        let Ok(entries) = std::fs::read_dir(dir) else { return };
        for e in entries.flatten() {
            let p = e.path();
            if p.is_dir() {
                walk(&p, out);
            } else if p.extension().is_some_and(|x| x == "md")
                && let Ok(t) = std::fs::read_to_string(&p)
            {
                out.push((p.to_string_lossy().into_owned(), t));
            }
        }
    }
    let mut out = Vec::new();
    walk(&sample_vault_root(), &mut out);
    out.sort_by(|a, b| a.0.cmp(&b.0));
    out
}

/// Small deterministic PRNG (xorshift64*), as in the Swift and old Rust
/// tests.
pub struct Rng {
    pub state: u64,
}

impl Rng {
    pub fn next(&mut self) -> u64 {
        self.state ^= self.state >> 12;
        self.state ^= self.state << 25;
        self.state ^= self.state >> 27;
        self.state.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }

    pub fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }
}

pub const PIECES: &[&str] = &[
    "*", "**", "_", "__", "~", "~~", "=", "==", "`", "``", "$", "$$", "%", "%%", "[", "]", "[[", "]]", "(", ")", "!",
    "#", "^", "|", "\\", "<", ">", "-", "+", ":", ".", " ", " ", "  ", "\t", "\n", "\n", "\r", "a", "b", "word", "1",
    "x", "й", "Ж", "🎉", "é", "> ", "- ", "1. ", "```", "~~~", "---", "[!note]", "http://", "https://a.b/", "[ ]",
    "[x]", "{", "}", "/", "@", "&", "'", "\"", "<b>", "</b>", "<!--", "-->", "[^1]", "^[", "a@b.c", "..",
];

pub fn random_doc(rng: &mut Rng, max: usize) -> String {
    let len = rng.below(max) + 1;
    let mut s = String::new();
    for _ in 0..len {
        s += PIECES[rng.below(PIECES.len())];
    }
    s
}
