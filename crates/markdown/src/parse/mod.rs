//! Block-level parser: splits a note into lines and classifies each one.
//!
//! A single forward pass over the lines. Multi-line constructs (code, math,
//! comments, frontmatter, tables, quotes) consume all of their lines at once;
//! everything else is classified line by line, with a small list context
//! (an indentation stack) carried from line to line.

mod inline;
#[cfg(test)]
mod tests;

use std::ops::Range;

use crate::model::*;
use inline::InlineParser;

/// Parse a note into its line-oriented syntax model.
pub fn parse(text: &str) -> Document {
    BlockParser::new(text).run()
}

const NONE: usize = usize::MAX;

#[derive(Clone, Copy)]
struct Fence {
    ch: u8,
    len: usize,
}

struct Item {
    indent_end: usize,
    cols: u32,
    marker: Range<usize>,
    ordered: Option<u64>,
    task: Option<TaskBox>,
    content: usize,
}

/// Quote prefix and block shared by every line of a quote run.
#[derive(Clone, Default)]
struct Ctx {
    quote: Option<QuotePrefix>,
    block: Option<usize>,
}

/// List context: `(indent columns, level)` of the open items.
type ListStack = Vec<(u32, u8)>;

struct BlockParser<'a> {
    text: &'a str,
    b: &'a [u8],
    /// Start and end of every line (end excludes the `\n`).
    bounds: Vec<(usize, usize)>,
    /// `next_pct[i]`: first line `>= i` containing `%%`.
    next_pct: Vec<usize>,
    /// `next_math[i]`: first line `>= i` whose trimmed text ends with `$$`.
    next_math: Vec<usize>,
    lines: Vec<Line>,
    blocks: Vec<Block>,
    inline: InlineParser,
}

// ----- byte helpers ----------------------------------------------------------

#[inline]
fn is_ws(c: u8) -> bool {
    c == b' ' || c == b'\t'
}

fn skip_ws(b: &[u8], mut i: usize, e: usize) -> usize {
    while i < e && is_ws(b[i]) {
        i += 1;
    }
    i
}

fn trim_end(b: &[u8], s: usize, mut e: usize) -> usize {
    while e > s && is_ws(b[e - 1]) {
        e -= 1;
    }
    e
}

fn run_end(b: &[u8], mut i: usize, e: usize, c: u8) -> usize {
    while i < e && b[i] == c {
        i += 1;
    }
    i
}

/// End of the leading whitespace and its width in columns (tab stop 4).
fn indent(b: &[u8], s: usize, e: usize) -> (usize, u32) {
    let mut k = s;
    let mut cols = 0u32;
    while k < e {
        match b[k] {
            b' ' => cols = cols.saturating_add(1),
            b'\t' => cols = cols.saturating_add(4 - cols % 4),
            _ => break,
        }
        k += 1;
    }
    (k, cols)
}

/// `>` markers: depth and the end of the prefix.
fn quote_prefix(b: &[u8], s: usize, e: usize) -> Option<(u8, usize)> {
    let mut p = s;
    let mut depth = 0u32;
    loop {
        let mut q = p;
        let mut sp = 0;
        while q < e && is_ws(b[q]) && sp < 3 {
            q += 1;
            sp += 1;
        }
        if q < e && b[q] == b'>' {
            depth += 1;
            q += 1;
            if q < e && is_ws(b[q]) {
                q += 1;
            }
            p = q;
        } else {
            break;
        }
    }
    (depth > 0).then(|| (depth.min(255) as u8, p))
}

fn fence_open(text: &str, b: &[u8], s: usize, e: usize) -> Option<(Fence, String)> {
    let k = skip_ws(b, s, e);
    let c = *b.get(k).filter(|_| k < e)?;
    if c != b'`' && c != b'~' {
        return None;
    }
    let r = run_end(b, k, e, c);
    if r - k < 3 {
        return None;
    }
    if c == b'`' && b[r..e].contains(&b'`') {
        return None;
    }
    let ls = skip_ws(b, r, e);
    let mut le = ls;
    while le < e && !is_ws(b[le]) && b[le] != b'{' && b[le] != b',' {
        le += 1;
    }
    Some((Fence { ch: c, len: r - k }, text[ls..le].to_lowercase()))
}

fn fence_close(b: &[u8], s: usize, e: usize, f: Fence) -> bool {
    let k = skip_ws(b, s, e);
    let r = run_end(b, k, e, f.ch);
    r - k >= f.len && skip_ws(b, r, e) == e
}

fn is_hr(b: &[u8], s: usize, e: usize) -> bool {
    let mut k = s;
    let mut sp = 0;
    while k < e && b[k] == b' ' && sp < 3 {
        k += 1;
        sp += 1;
    }
    let Some(&c) = b.get(k).filter(|_| k < e) else { return false };
    if !matches!(c, b'-' | b'*' | b'_') {
        return false;
    }
    let mut count = 0;
    for &x in &b[k..e] {
        if x == c {
            count += 1;
        } else if !is_ws(x) {
            return false;
        }
    }
    count >= 3
}

/// ATX heading: (level, marker, content, closing).
#[allow(clippy::type_complexity)]
fn heading(b: &[u8], s: usize, e: usize) -> Option<(u8, Range<usize>, Range<usize>, Option<Range<usize>>)> {
    let mut k = s;
    let mut sp = 0;
    while k < e && b[k] == b' ' && sp < 3 {
        k += 1;
        sp += 1;
    }
    let hs = k;
    k = run_end(b, k, e, b'#');
    let level = k - hs;
    if level == 0 || level > 6 || (k < e && !is_ws(b[k])) {
        return None;
    }
    let me = skip_ws(b, k, e);
    let te = trim_end(b, me, e);
    let mut h = te;
    while h > me && b[h - 1] == b'#' {
        h -= 1;
    }
    if h < te {
        if h == me {
            return Some((level as u8, hs..me, me..me, Some(me..te)));
        }
        if is_ws(b[h - 1]) {
            let cs = trim_end(b, me, h);
            return Some((level as u8, hs..me, me..cs, Some(cs..te)));
        }
    }
    Some((level as u8, hs..me, me..e, None))
}

fn list_item(text: &str, b: &[u8], s: usize, e: usize) -> Option<Item> {
    let (k0, cols) = indent(b, s, e);
    let mut k = k0;
    let c = *b.get(k).filter(|_| k < e)?;
    let (marker, ordered) = if matches!(c, b'-' | b'*' | b'+') {
        k += 1;
        (k0..k, None)
    } else if c.is_ascii_digit() {
        while k < e && b[k].is_ascii_digit() && k - k0 < 10 {
            k += 1;
        }
        if k - k0 > 9 || k >= e || !(b[k] == b'.' || b[k] == b')') {
            return None;
        }
        let num = text[k0..k].parse::<u64>().ok()?;
        k += 1;
        (k0..k, Some(num))
    } else {
        return None;
    };
    if k < e && !is_ws(b[k]) {
        return None;
    }
    let mut content = skip_ws(b, k, e);
    let mut task = None;
    if content < e
        && b[content] == b'['
        && let Some(ch) = text[content + 1..e].chars().next()
    {
        let close = content + 1 + ch.len_utf8();
        if close < e && b[close] == b']' {
            let after = close + 1;
            if after == e || is_ws(b[after]) {
                task = Some(TaskBox { range: content..after, state: ch });
                content = skip_ws(b, after, e);
            }
        }
    }
    Some(Item { indent_end: k0, cols, marker, ordered, task, content })
}

/// `[^label]:` + spaces → end of the label.
fn footnote_def(b: &[u8], s: usize, e: usize) -> Option<usize> {
    if !(s + 1 < e && b[s] == b'[' && b[s + 1] == b'^') {
        return None;
    }
    let mut k = s + 2;
    while k < e && b[k] != b']' && !b[k].is_ascii_whitespace() {
        k += 1;
    }
    if k == s + 2 || k + 1 >= e || b[k] != b']' || b[k + 1] != b':' {
        return None;
    }
    Some(skip_ws(b, k + 2, e))
}

/// `> [!type]± title` → (type, fold, marker, title).
#[allow(clippy::type_complexity)]
fn callout_header(text: &str, b: &[u8], s: usize, e: usize) -> Option<(String, Option<char>, Range<usize>, Range<usize>)> {
    let p = skip_ws(b, s, e);
    if !(p + 1 < e && b[p] == b'[' && b[p + 1] == b'!') {
        return None;
    }
    let ts = p + 2;
    let mut k = ts;
    while k < e && (b[k].is_ascii_alphanumeric() || b[k] == b'_' || b[k] == b'-') {
        k += 1;
    }
    if k == ts || k >= e || b[k] != b']' {
        return None;
    }
    let callout = text[ts..k].to_ascii_lowercase();
    let mut m = k + 1;
    let fold = if m < e && (b[m] == b'+' || b[m] == b'-') {
        m += 1;
        Some(b[m - 1] as char)
    } else {
        None
    };
    let me = skip_ws(b, m, e);
    let te = trim_end(b, me, e);
    Some((callout, fold, p..me, me..te))
}

/// Unescaped `|` positions in `s..e`.
fn unescaped_pipes(b: &[u8], s: usize, e: usize) -> Vec<usize> {
    let mut v = Vec::new();
    let mut k = s;
    while k < e {
        match b[k] {
            b'\\' if k + 1 < e && b[k + 1].is_ascii_punctuation() => k += 2,
            b'|' => {
                v.push(k);
                k += 1;
            }
            _ => k += 1,
        }
    }
    v
}

fn delimiter_row(b: &[u8], s: usize, e: usize) -> Option<Vec<Align>> {
    let ts = skip_ws(b, s, e);
    let te = trim_end(b, ts, e);
    let row = &b[ts..te];
    if row.is_empty() || !row.contains(&b'|') {
        return None;
    }
    let mut parts: Vec<&[u8]> = row.split(|&c| c == b'|').collect();
    if row[0] == b'|' {
        parts.remove(0);
    }
    if row.len() > 1 && row[row.len() - 1] == b'|' {
        parts.pop();
    }
    if parts.is_empty() {
        return None;
    }
    let mut aligns = Vec::with_capacity(parts.len());
    for p in parts {
        let p = p.trim_ascii();
        if p.is_empty() {
            return None;
        }
        let left = p[0] == b':';
        let right = p.len() > 1 && p[p.len() - 1] == b':';
        let mid = &p[usize::from(left)..p.len() - usize::from(right)];
        if mid.is_empty() || !mid.iter().all(|&c| c == b'-') {
            return None;
        }
        aligns.push(match (left, right) {
            (true, true) => Align::Center,
            (true, false) => Align::Left,
            (false, true) => Align::Right,
            (false, false) => Align::Default,
        });
    }
    Some(aligns)
}

/// Trimmed cell content ranges of a table row (see `LineKind::TableRow`).
fn split_cells(b: &[u8], s: usize, e: usize, pipes: &[usize]) -> Vec<Range<usize>> {
    let ts = skip_ws(b, s, e);
    let te = trim_end(b, ts, e);
    let leading = pipes.first() == Some(&ts);
    let trailing = te > ts && pipes.last() == Some(&(te - 1)) && (pipes.len() > 1 || !leading);
    let inner = &pipes[usize::from(leading)..pipes.len() - usize::from(trailing)];
    let mut raw = Vec::with_capacity(inner.len() + 1);
    let mut start = if leading { ts + 1 } else { s };
    for &p in inner {
        raw.push((start, p));
        start = p + 1;
    }
    raw.push((start, if trailing { te - 1 } else { e }));
    raw.into_iter()
        .map(|(a, z)| {
            let cs = skip_ws(b, a, z);
            let ce = trim_end(b, cs, z);
            if cs == ce {
                let p = a + (z - a).min(1);
                p..p
            } else {
                cs..ce
            }
        })
        .collect()
}

/// `300` → (300, None); `300x200` → (300, Some(200)).
fn parse_size(p: &str) -> Option<(u32, Option<u32>)> {
    let p = p.trim();
    let digits = |s: &str| !s.is_empty() && s.bytes().all(|c| c.is_ascii_digit());
    match p.split_once('x') {
        Some((w, h)) if digits(w) && digits(h) => Some((w.parse().ok()?, Some(h.parse().ok()?))),
        None if digits(p) => Some((p.parse().ok()?, None)),
        _ => None,
    }
}

fn percent_decode(s: &str) -> String {
    if !s.contains('%') || s.contains("://") {
        return s.to_string();
    }
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%'
            && i + 2 < b.len()
            && let (Some(h), Some(l)) = ((b[i + 1] as char).to_digit(16), (b[i + 2] as char).to_digit(16))
        {
            out.push((h * 16 + l) as u8);
            i += 3;
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    String::from_utf8(out).unwrap_or_else(|_| s.to_string())
}

/// Nesting level for a continuation line indented by `cols`.
fn governing_level(list: &ListStack, cols: u32) -> u8 {
    list.iter()
        .rev()
        .find(|&&(c, _)| c < cols)
        .map_or(0, |&(_, l)| l)
        .saturating_add(1)
}

// ----- the parser ------------------------------------------------------------

impl<'a> BlockParser<'a> {
    fn new(text: &'a str) -> Self {
        let b = text.as_bytes();
        let mut bounds = Vec::with_capacity(b.len() / 32 + 1);
        let mut start = 0;
        for (i, &c) in b.iter().enumerate() {
            if c == b'\n' {
                bounds.push((start, i));
                start = i + 1;
            }
        }
        bounds.push((start, b.len()));
        let n = bounds.len();
        Self {
            text,
            b,
            bounds,
            next_pct: Vec::new(),
            next_math: Vec::new(),
            lines: Vec::with_capacity(n),
            blocks: Vec::new(),
            inline: InlineParser::default(),
        }
    }

    /// Line end without a trailing `\r`.
    fn end(&self, i: usize) -> usize {
        let (s, e) = self.bounds[i];
        if e > s && self.b[e - 1] == b'\r' { e - 1 } else { e }
    }

    fn run(mut self) -> Document {
        let n = self.bounds.len();
        self.next_pct = vec![NONE; n + 1];
        self.next_math = vec![NONE; n + 1];
        for i in (0..n).rev() {
            let s = self.bounds[i].0;
            let e = self.end(i);
            let line = &self.b[s..e];
            self.next_pct[i] = if line.contains(&b'%') && line.windows(2).any(|w| w == b"%%") {
                i
            } else {
                self.next_pct[i + 1]
            };
            let te = trim_end(self.b, s, e);
            self.next_math[i] =
                if te >= s + 2 && &self.b[te - 2..te] == b"$$" { i } else { self.next_math[i + 1] };
        }
        let mut i = self.frontmatter();
        let mut list = ListStack::new();
        while i < n {
            i = self.top_line(i, &mut list);
        }
        Document { lines: self.lines, blocks: self.blocks }
    }

    fn push(&mut self, i: usize, kind: LineKind, content: Range<usize>, ctx: &Ctx) -> &mut Line {
        debug_assert_eq!(self.lines.len(), i);
        let (s, e) = self.bounds[i];
        self.lines.push(Line {
            range: s..e,
            kind,
            quote: ctx.quote.clone(),
            list: None,
            content,
            inlines: Vec::new(),
            block: ctx.block,
            indent_level: 0,
        });
        self.lines.last_mut().expect("just pushed")
    }

    /// Push a line without inline content (empty content at the line end).
    fn push_bare(&mut self, i: usize, kind: LineKind, ctx: &Ctx) {
        let e = self.end(i);
        self.push(i, kind, e..e, ctx);
    }

    fn inlines(&mut self, r: Range<usize>) -> Vec<Inline> {
        let mut v = Vec::new();
        let text = self.text;
        self.inline.parse_into(text, r, &mut v);
        v
    }

    fn block_range(&self, lines: &Range<usize>) -> Range<usize> {
        self.bounds[lines.start].0..self.bounds[lines.end - 1].1
    }

    fn push_block(&mut self, kind: BlockKind, lines: Range<usize>) {
        let range = self.block_range(&lines);
        self.blocks.push(Block { kind, lines, range });
    }

    // ----- frontmatter -----

    fn is_fm_fence(&self, i: usize, closing: bool) -> bool {
        let s = self.bounds[i].0;
        let t = &self.b[s..trim_end(self.b, s, self.end(i))];
        t == b"---" || (closing && t == b"...")
    }

    /// Parses frontmatter at the top; returns the first line after it.
    fn frontmatter(&mut self) -> usize {
        let n = self.bounds.len();
        if n < 2 || !self.is_fm_fence(0, false) {
            return 0;
        }
        let Some(close) = (1..n).find(|&j| self.is_fm_fence(j, true)) else { return 0 };
        let ctx = Ctx { quote: None, block: Some(self.blocks.len()) };
        self.push_bare(0, LineKind::FrontmatterFence, &ctx);
        for j in 1..close {
            let kind = self.frontmatter_line(j);
            self.push_bare(j, kind, &ctx);
        }
        self.push_bare(close, LineKind::FrontmatterFence, &ctx);
        self.push_block(BlockKind::Frontmatter, 0..close + 1);
        close + 1
    }

    fn frontmatter_line(&self, i: usize) -> LineKind {
        let b = self.b;
        let s = self.bounds[i].0;
        let ws = skip_ws(b, s, self.end(i));
        let te = trim_end(b, ws, self.end(i));
        let none = LineKind::Frontmatter { key: None, value: None, item: None };
        if ws == te || b[ws] == b'#' {
            return none;
        }
        if b[ws] == b'-' && (ws + 1 == te || is_ws(b[ws + 1])) {
            let is = skip_ws(b, ws + 1, te);
            return LineKind::Frontmatter { key: None, value: None, item: (is < te).then_some(is..te) };
        }
        let mut k = ws;
        while k < te && !(b[k] == b':' && (k + 1 == te || is_ws(b[k + 1]))) {
            k += 1;
        }
        if k == ws || k >= te {
            return none;
        }
        let key_end = trim_end(b, ws, k);
        let vs = skip_ws(b, k + 1, te);
        LineKind::Frontmatter { key: Some(ws..key_end), value: (vs < te).then_some(vs..te), item: None }
    }

    // ----- top level -----

    fn top_line(&mut self, i: usize, list: &mut ListStack) -> usize {
        let b = self.b;
        let n = self.bounds.len();
        let s = self.bounds[i].0;
        let e = self.end(i);
        let (ws_end, cols) = indent(b, s, e);
        let ctx = Ctx::default();
        if ws_end == e {
            self.push_bare(i, LineKind::Blank, &ctx);
            return i + 1;
        }
        if quote_prefix(b, s, e).is_some() {
            let mut j = i + 1;
            while j < n && quote_prefix(b, self.bounds[j].0, self.end(j)).is_some() {
                j += 1;
            }
            if cols == 0 {
                list.clear();
            }
            self.quote_run(i, j);
            return j;
        }
        let hr = is_hr(b, s, e);
        let item = if hr { None } else { list_item(self.text, b, s, e) };
        if cols == 0 && item.is_none() {
            list.clear();
        }
        if let Some((f, lang)) = fence_open(self.text, b, s, e) {
            return self.code_block(i, f, lang);
        }
        if let Some(j) = self.math_block(i) {
            return j;
        }
        if let Some(j) = self.comment_block(i) {
            return j;
        }
        if self.heading_line(i, s, e, &ctx) {
            return i + 1;
        }
        if hr {
            self.push_bare(i, LineKind::Hr, &ctx);
            return i + 1;
        }
        if let Some(item) = item {
            self.item_line(i, s, item, list, &ctx);
            return i + 1;
        }
        if let Some(j) = self.table(i) {
            return j;
        }
        self.tail_line(i, s, e, ws_end, cols, list, &ctx);
        i + 1
    }

    fn code_block(&mut self, i: usize, f: Fence, lang: String) -> usize {
        let n = self.bounds.len();
        let ctx = Ctx { quote: None, block: Some(self.blocks.len()) };
        self.push_bare(i, LineKind::CodeFence { open: true, lang: lang.clone() }, &ctx);
        let mut j = i + 1;
        let mut closed = false;
        while j < n {
            let (s, e) = (self.bounds[j].0, self.end(j));
            if fence_close(self.b, s, e, f) {
                self.push_bare(j, LineKind::CodeFence { open: false, lang: String::new() }, &ctx);
                closed = true;
                j += 1;
                break;
            }
            self.push_bare(j, LineKind::Code, &ctx);
            j += 1;
        }
        self.push_block(BlockKind::Code { lang, closed }, i..j);
        j
    }

    fn math_block(&mut self, i: usize) -> Option<usize> {
        let b = self.b;
        let s = self.bounds[i].0;
        let e = self.end(i);
        let ts = skip_ws(b, s, e);
        let te = trim_end(b, ts, e);
        if !b[ts..te].starts_with(b"$$") {
            return None;
        }
        let ctx = Ctx { quote: None, block: Some(self.blocks.len()) };
        if te - ts >= 4 && b[ts..te].ends_with(b"$$") {
            let tex_s = skip_ws(b, ts + 2, te - 2);
            let tex_e = trim_end(b, tex_s, te - 2);
            self.push_bare(i, LineKind::Math { tex: tex_s..tex_e }, &ctx);
            self.push_block(BlockKind::Math { tex: self.text[tex_s..tex_e].to_string() }, i..i + 1);
            return Some(i + 1);
        }
        let close = self.next_math.get(i + 1).copied().unwrap_or(NONE);
        if close == NONE {
            return None;
        }
        let text = self.text;
        let mut parts: Vec<&str> = Vec::new();
        if te - ts == 2 {
            self.push_bare(i, LineKind::MathFence, &ctx);
        } else {
            let tex_s = skip_ws(b, ts + 2, te);
            parts.push(&text[tex_s..te]);
            self.push_bare(i, LineKind::Math { tex: tex_s..te }, &ctx);
        }
        for j in i + 1..close {
            let (s, e) = (self.bounds[j].0, self.end(j));
            parts.push(&text[s..e]);
            self.push_bare(j, LineKind::Math { tex: s..e }, &ctx);
        }
        let (cs, ce) = (self.bounds[close].0, self.end(close));
        let cts = skip_ws(b, cs, ce);
        let cte = trim_end(b, cts, ce);
        if cte - cts == 2 {
            self.push_bare(close, LineKind::MathFence, &ctx);
        } else {
            let tex_e = trim_end(b, cs, cte - 2);
            parts.push(&text[cs..tex_e]);
            self.push_bare(close, LineKind::Math { tex: cs..tex_e }, &ctx);
        }
        let tex = parts.join("\n");
        self.push_block(BlockKind::Math { tex }, i..close + 1);
        Some(close + 1)
    }

    fn comment_block(&mut self, i: usize) -> Option<usize> {
        let b = self.b;
        let s = self.bounds[i].0;
        let e = self.end(i);
        let ts = skip_ws(b, s, e);
        let te = trim_end(b, ts, e);
        if !b[ts..te].starts_with(b"%%") || b[ts + 2..te].windows(2).any(|w| w == b"%%") {
            return None;
        }
        let close = self.next_pct.get(i + 1).copied().unwrap_or(NONE);
        if close == NONE {
            return None;
        }
        let ctx = Ctx { quote: None, block: Some(self.blocks.len()) };
        for j in i..=close {
            let (s, e) = (self.bounds[j].0, self.end(j));
            let ts = skip_ws(b, s, e);
            let only = &b[ts..trim_end(b, ts, e)] == b"%%";
            let fence = only && (j == i || j == close);
            self.push_bare(j, if fence { LineKind::CommentFence } else { LineKind::Comment }, &ctx);
        }
        self.push_block(BlockKind::Comment, i..close + 1);
        Some(close + 1)
    }

    fn table(&mut self, i: usize) -> Option<usize> {
        let n = self.bounds.len();
        if i + 1 >= n {
            return None;
        }
        let b = self.b;
        let (s, e) = (self.bounds[i].0, self.end(i));
        let pipes = unescaped_pipes(b, s, e);
        if pipes.is_empty() {
            return None;
        }
        let aligns = delimiter_row(b, self.bounds[i + 1].0, self.end(i + 1))?;
        let cells = split_cells(b, s, e, &pipes);
        if cells.len() != aligns.len() {
            return None;
        }
        let ctx = Ctx { quote: None, block: Some(self.blocks.len()) };
        self.table_row(i, true, cells, pipes, &ctx);
        self.push_bare(i + 1, LineKind::TableDelimiter, &ctx);
        let mut j = i + 2;
        while j < n {
            let (s, e) = (self.bounds[j].0, self.end(j));
            if skip_ws(b, s, e) == e {
                break;
            }
            let pipes = unescaped_pipes(b, s, e);
            if pipes.is_empty() {
                break;
            }
            let cells = split_cells(b, s, e, &pipes);
            self.table_row(j, false, cells, pipes, &ctx);
            j += 1;
        }
        self.push_block(BlockKind::Table { aligns }, i..j);
        Some(j)
    }

    fn table_row(&mut self, i: usize, header: bool, cells: Vec<Range<usize>>, pipes: Vec<usize>, ctx: &Ctx) {
        let mut inl = Vec::new();
        let text = self.text;
        for c in &cells {
            self.inline.parse_into(text, c.clone(), &mut inl);
        }
        let content = cells[0].start..cells[cells.len() - 1].end;
        let pipes = pipes.into_iter().map(|p| p..p + 1).collect();
        let line = self.push(i, LineKind::TableRow { header, cells, pipes }, content, ctx);
        line.inlines = inl;
    }

    // ----- single-line kinds (shared with quotes) -----

    fn heading_line(&mut self, i: usize, s: usize, e: usize, ctx: &Ctx) -> bool {
        let Some((level, marker, content, closing)) = heading(self.b, s, e) else { return false };
        let inl = self.inlines(content.clone());
        self.push(i, LineKind::Heading { level, marker, closing }, content, ctx).inlines = inl;
        true
    }

    fn item_line(&mut self, i: usize, s: usize, item: Item, list: &mut ListStack, ctx: &Ctx) {
        while list.last().is_some_and(|&(c, _)| c >= item.cols) {
            list.pop();
        }
        let level = list.len().min(255) as u8;
        list.push((item.cols, level));
        let e = self.end(i);
        let marker = ListMarker {
            indent: s..item.indent_end,
            level,
            marker: item.marker,
            ordered: item.ordered,
            task: item.task,
            prefix: s..item.content,
        };
        let inl = self.inlines(item.content..e);
        let line = self.push(i, LineKind::ListItem, item.content..e, ctx);
        line.list = Some(marker);
        line.inlines = inl;
    }

    /// Embed, footnote definition, list continuation or plain paragraph.
    #[allow(clippy::too_many_arguments)]
    fn tail_line(&mut self, i: usize, s: usize, e: usize, ws_end: usize, cols: u32, list: &ListStack, ctx: &Ctx) {
        let cont = (!list.is_empty() && cols >= 2).then(|| governing_level(list, cols));
        if let Some((kind, inl, range)) = self.embed(s, e) {
            let line = self.push(i, kind, range, ctx);
            line.inlines = inl;
            line.indent_level = cont.unwrap_or(0);
            return;
        }
        if let Some(le) = footnote_def(self.b, s, e) {
            let inl = self.inlines(le..e);
            self.push(i, LineKind::FootnoteDef { label: s..le }, le..e, ctx).inlines = inl;
            return;
        }
        let (start, level) = match cont {
            Some(l) => (ws_end, l),
            None => (s, 0),
        };
        let inl = self.inlines(start..e);
        let line = self.push(i, LineKind::Paragraph, start..e, ctx);
        line.inlines = inl;
        line.indent_level = level;
    }

    /// A line that is exactly one `![[…]]` or `![…](…)`.
    fn embed(&mut self, s: usize, e: usize) -> Option<(LineKind, Vec<Inline>, Range<usize>)> {
        let b = self.b;
        let ts = skip_ws(b, s, e);
        let te = trim_end(b, ts, e);
        if te < ts + 5 || b[ts] != b'!' || b[ts + 1] != b'[' || !matches!(b[te - 1], b']' | b')') {
            return None;
        }
        let inl = self.inlines(ts..te);
        let first = inl.first().filter(|f| f.range == (ts..te))?;
        let kind = match &first.kind {
            InlineKind::WikiLink { target, embed: true, .. } => {
                let inner = &self.text[ts + 3..te - 2];
                let size = inner.split_once('|').and_then(|(_, p)| parse_size(p));
                LineKind::Embed {
                    target: target.clone(),
                    width: size.map(|s| s.0),
                    height: size.and_then(|s| s.1),
                    wiki: true,
                }
            }
            InlineKind::Image { url } => {
                let alt = &self.text[first.content.clone()];
                let size = alt.rsplit_once('|').and_then(|(_, p)| parse_size(p));
                LineKind::Embed {
                    target: percent_decode(url),
                    width: size.map(|s| s.0),
                    height: size.and_then(|s| s.1),
                    wiki: false,
                }
            }
            _ => return None,
        };
        Some((kind, inl, ts..te))
    }

    // ----- quotes -----

    fn quote_run(&mut self, i0: usize, i1: usize) {
        let b = self.b;
        let bi = self.blocks.len();
        self.push_block(BlockKind::Quote, i0..i1);
        let mut fence: Option<Fence> = None;
        let mut list = ListStack::new();
        let mut depths = Vec::with_capacity(i1 - i0);
        let mut nested: Vec<(usize, u8, String, Option<char>)> = Vec::new();
        let mut prev_depth = 0u8;
        for i in i0..i1 {
            let s = self.bounds[i].0;
            let e = self.end(i);
            let (depth, ps) = quote_prefix(b, s, e).unwrap_or((1, s));
            depths.push(depth);
            let prev = std::mem::replace(&mut prev_depth, depth);
            let ctx = Ctx { quote: Some(QuotePrefix { depth, range: s..ps }), block: Some(bi) };
            if let Some(f) = fence {
                if fence_close(b, ps, e, f) {
                    fence = None;
                    self.push_bare(i, LineKind::CodeFence { open: false, lang: String::new() }, &ctx);
                } else {
                    self.push_bare(i, LineKind::Code, &ctx);
                }
                continue;
            }
            let (ws_end, cols) = indent(b, ps, e);
            if ws_end == e {
                self.push_bare(i, LineKind::Blank, &ctx);
                continue;
            }
            if (i == i0 || depth > prev)
                && let Some((callout, fold, marker, title)) = callout_header(self.text, b, ps, e)
            {
                if i == i0 {
                    self.blocks[bi].kind = BlockKind::Callout { callout: callout.clone(), fold };
                } else {
                    nested.push((i, depth, callout.clone(), fold));
                }
                let inl = self.inlines(title.clone());
                let kind = LineKind::CalloutHeader { callout, fold, marker, title: title.clone() };
                self.push(i, kind, title, &ctx).inlines = inl;
                list.clear();
                continue;
            }
            let hr = is_hr(b, ps, e);
            let item = if hr { None } else { list_item(self.text, b, ps, e) };
            if cols == 0 && item.is_none() {
                list.clear();
            }
            if let Some((f, lang)) = fence_open(self.text, b, ps, e) {
                fence = Some(f);
                self.push_bare(i, LineKind::CodeFence { open: true, lang }, &ctx);
                continue;
            }
            if self.heading_line(i, ps, e, &ctx) {
                continue;
            }
            if hr {
                self.push_bare(i, LineKind::Hr, &ctx);
                continue;
            }
            if let Some(item) = item {
                self.item_line(i, ps, item, &mut list, &ctx);
                continue;
            }
            self.tail_line(i, ps, e, ws_end, cols, &list, &ctx);
        }
        for (h, d, callout, fold) in nested {
            let mut end = h + 1;
            while end < i1 && depths[end - i0] >= d {
                end += 1;
            }
            self.push_block(BlockKind::Callout { callout, fold }, h..end);
        }
    }
}
