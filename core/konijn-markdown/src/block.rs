//! Block-level parser (Swift `BlockParser.swift`): splits a note into lines
//! and classifies each one.
//!
//! A single forward pass over the lines. Multi-line constructs (code, math,
//! comments, frontmatter, tables, quotes) consume all of their lines at
//! once; everything else is classified line by line, with a small list
//! context (an indentation stack) carried from line to line.

use std::ops::Range;

use crate::inline::InlineParser;
use crate::model::*;
use crate::unicode::{self, *};

const NONE: usize = usize::MAX;

#[derive(Clone, Copy)]
struct Fence {
    ch: u16,
    len: usize,
}

struct Item {
    indent_end: usize,
    cols: usize,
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

impl Ctx {
    fn block(block: usize) -> Self {
        Ctx { quote: None, block: Some(block) }
    }
}

/// List context: indent columns and level of an open item.
#[derive(Clone, Copy)]
struct ListEntry {
    cols: usize,
    level: usize,
}

// ----- unit helpers -----------------------------------------------------------

#[inline(always)]
fn skip_ws(b: &[u16], mut i: usize, e: usize) -> usize {
    while i < e && is_ws(b[i]) {
        i += 1;
    }
    i
}

/// `e` moved back over trailing spaces and tabs.
#[inline(always)]
fn trim_ws_end(b: &[u16], s: usize, mut e: usize) -> usize {
    while e > s && is_ws(b[e - 1]) {
        e -= 1;
    }
    e
}

#[inline(always)]
fn run_end(b: &[u16], mut i: usize, e: usize, c: u16) -> usize {
    while i < e && b[i] == c {
        i += 1;
    }
    i
}

fn has(b: &[u16], s: usize, e: usize, c: u16) -> bool {
    s < e && b[s..e].contains(&c)
}

/// `b[s..e]` contains the two-unit sequence `c c`.
fn has_pair(b: &[u16], s: usize, e: usize, c: u16) -> bool {
    s < e && b[s..e].windows(2).any(|w| w[0] == c && w[1] == c)
}

/// End of the leading whitespace and its width in columns (tab stop 4).
fn indent(b: &[u16], s: usize, e: usize) -> (usize, usize) {
    let mut k = s;
    let mut cols = 0;
    while k < e {
        let c = b[k];
        if c == SPACE {
            cols += 1;
        } else if c == TAB {
            cols += 4 - cols % 4;
        } else {
            break;
        }
        k += 1;
    }
    (k, cols)
}

/// `>` markers: depth and the end of the prefix.
fn quote_prefix(b: &[u16], s: usize, e: usize) -> Option<(usize, usize)> {
    let mut p = s;
    let mut depth = 0usize;
    loop {
        let mut q = p;
        let mut sp = 0;
        while q < e && is_ws(b[q]) && sp < 3 {
            q += 1;
            sp += 1;
        }
        if q < e && b[q] == GT {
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
    if depth > 0 { Some((depth.min(255), p)) } else { None }
}

fn fence_open(b: &[u16], s: usize, e: usize) -> Option<(Fence, String)> {
    let k = skip_ws(b, s, e);
    if k >= e {
        return None;
    }
    let c = b[k];
    if c != BACKTICK && c != TILDE {
        return None;
    }
    let r = run_end(b, k, e, c);
    if r - k < 3 {
        return None;
    }
    if c == BACKTICK && has(b, r, e, BACKTICK) {
        return None;
    }
    let ls = skip_ws(b, r, e);
    let mut le = ls;
    while le < e && !is_ws(b[le]) && b[le] != LBRACE && b[le] != COMMA {
        le += 1;
    }
    Some((Fence { ch: c, len: r - k }, string(b, ls, le).to_lowercase()))
}

fn fence_close(b: &[u16], s: usize, e: usize, f: Fence) -> bool {
    let k = skip_ws(b, s, e);
    let r = run_end(b, k, e, f.ch);
    r - k >= f.len && skip_ws(b, r, e) == e
}

fn is_hr(b: &[u16], s: usize, e: usize) -> bool {
    let mut k = s;
    let mut sp = 0;
    while k < e && b[k] == SPACE && sp < 3 {
        k += 1;
        sp += 1;
    }
    if k >= e {
        return false;
    }
    let c = b[k];
    if c != DASH && c != STAR && c != UNDERSCORE {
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

/// (level, marker, content, closing) of an ATX heading.
type Heading = (usize, Range<usize>, Range<usize>, Option<Range<usize>>);

/// ATX heading: (level, marker, content, closing).
fn heading(b: &[u16], s: usize, e: usize) -> Option<Heading> {
    let mut k = s;
    let mut sp = 0;
    while k < e && b[k] == SPACE && sp < 3 {
        k += 1;
        sp += 1;
    }
    let hs = k;
    k = run_end(b, k, e, HASH);
    let level = k - hs;
    if level == 0 || level > 6 || (k < e && !is_ws(b[k])) {
        return None;
    }
    let me = skip_ws(b, k, e);
    let te = trim_ws_end(b, me, e);
    let mut h = te;
    while h > me && b[h - 1] == HASH {
        h -= 1;
    }
    if h < te {
        if h == me {
            return Some((level, hs..me, me..me, Some(me..te)));
        }
        if is_ws(b[h - 1]) {
            let cs = trim_ws_end(b, me, h);
            return Some((level, hs..me, me..cs, Some(cs..te)));
        }
    }
    Some((level, hs..me, me..e, None))
}

fn list_item(b: &[u16], s: usize, e: usize) -> Option<Item> {
    let (k0, cols) = indent(b, s, e);
    let mut k = k0;
    if k >= e {
        return None;
    }
    let c = b[k];
    let marker;
    let mut ordered = None;
    if c == DASH || c == STAR || c == PLUS {
        k += 1;
        marker = k0..k;
    } else if is_ascii_digit(c) {
        let mut num: u64 = 0;
        while k < e && is_ascii_digit(b[k]) && k - k0 < 10 {
            num = num * 10 + (b[k] - ZERO) as u64;
            k += 1;
        }
        if k - k0 > 9 || k >= e || !(b[k] == DOT || b[k] == RPAREN) {
            return None;
        }
        k += 1;
        marker = k0..k;
        ordered = Some(num);
    } else {
        return None;
    }
    if k < e && !is_ws(b[k]) {
        return None;
    }
    let mut content = skip_ws(b, k, e);
    let mut task = None;
    if content < e && b[content] == LBRACKET && content + 1 < e {
        let (ch, len) = scalar_at(b, content + 1, e);
        let close = content + 1 + len;
        if close < e && b[close] == RBRACKET {
            let after = close + 1;
            if after == e || is_ws(b[after]) {
                task = Some(TaskBox { range: content..after, state: to_char(ch) });
                content = skip_ws(b, after, e);
            }
        }
    }
    Some(Item { indent_end: k0, cols, marker, ordered, task, content })
}

/// `[^label]:` + spaces → end of the label.
fn footnote_def(b: &[u16], s: usize, e: usize) -> Option<usize> {
    if !(s + 1 < e && b[s] == LBRACKET && b[s + 1] == CARET) {
        return None;
    }
    let mut k = s + 2;
    while k < e && b[k] != RBRACKET && !is_ascii_whitespace(b[k]) {
        k += 1;
    }
    if k == s + 2 || k + 1 >= e || b[k] != RBRACKET || b[k + 1] != COLON {
        return None;
    }
    Some(skip_ws(b, k + 2, e))
}

/// (type, fold, marker, title) of a callout header.
type Callout = (String, Option<char>, Range<usize>, Range<usize>);

/// `> [!type]± title` → (type, fold, marker, title).
fn callout_header(b: &[u16], s: usize, e: usize) -> Option<Callout> {
    let p = skip_ws(b, s, e);
    if !(p + 1 < e && b[p] == LBRACKET && b[p + 1] == BANG) {
        return None;
    }
    let ts = p + 2;
    let mut k = ts;
    while k < e && (is_ascii_alnum(b[k]) || b[k] == UNDERSCORE || b[k] == DASH) {
        k += 1;
    }
    if k == ts || k >= e || b[k] != RBRACKET {
        return None;
    }
    let lower: Vec<u16> = b[ts..k].iter().map(|&c| ascii_lower(c)).collect();
    let callout = String::from_utf16_lossy(&lower);
    let mut m = k + 1;
    let mut fold = None;
    if m < e && (b[m] == PLUS || b[m] == DASH) {
        fold = Some(if b[m] == PLUS { '+' } else { '-' });
        m += 1;
    }
    let me = skip_ws(b, m, e);
    let te = trim_ws_end(b, me, e);
    Some((callout, fold, p..me, me..te))
}

/// Unescaped `|` positions in `s..e`.
fn unescaped_pipes(b: &[u16], s: usize, e: usize) -> Vec<usize> {
    let mut v = Vec::new();
    let mut k = s;
    while k < e {
        let c = b[k];
        if c == BACKSLASH && k + 1 < e && is_ascii_punct(b[k + 1]) {
            k += 2;
        } else if c == PIPE {
            v.push(k);
            k += 1;
        } else {
            k += 1;
        }
    }
    v
}

fn delimiter_row(b: &[u16], s: usize, e: usize) -> Option<Vec<Align>> {
    let ts = skip_ws(b, s, e);
    let te = trim_ws_end(b, ts, e);
    if te <= ts || !has(b, ts, te, PIPE) {
        return None;
    }
    // Split on `|`.
    let mut parts: Vec<(usize, usize)> = Vec::new();
    let mut start = ts;
    for (k, &c) in b.iter().enumerate().take(te).skip(ts) {
        if c == PIPE {
            parts.push((start, k));
            start = k + 1;
        }
    }
    parts.push((start, te));
    if b[ts] == PIPE {
        parts.remove(0);
    }
    if te - ts > 1 && b[te - 1] == PIPE {
        parts.pop();
    }
    if parts.is_empty() {
        return None;
    }
    let mut aligns = Vec::with_capacity(parts.len());
    for (a0, z0) in parts {
        // `trim_ascii`
        let (mut a, mut z) = (a0, z0);
        while a < z && is_ascii_whitespace(b[a]) {
            a += 1;
        }
        while z > a && is_ascii_whitespace(b[z - 1]) {
            z -= 1;
        }
        if a == z {
            return None;
        }
        let left = b[a] == COLON;
        let right = z - a > 1 && b[z - 1] == COLON;
        let (ms, me) = (a + left as usize, z - right as usize);
        if ms >= me || b[ms..me].iter().any(|&c| c != DASH) {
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
fn split_cells(b: &[u16], s: usize, e: usize, pipes: &[usize]) -> Vec<Range<usize>> {
    let ts = skip_ws(b, s, e);
    let te = trim_ws_end(b, ts, e);
    let leading = pipes.first() == Some(&ts);
    let trailing = te > ts && pipes.last() == Some(&(te - 1)) && (pipes.len() > 1 || !leading);
    let lo = if leading { 1 } else { 0 };
    let hi = pipes.len() - if trailing { 1 } else { 0 };
    let inner = if lo <= hi { &pipes[lo..hi] } else { &[][..] };
    let mut cells = Vec::with_capacity(inner.len() + 1);
    let mut start = if leading { ts + 1 } else { s };
    let cell = |a: usize, z: usize| -> Range<usize> {
        let cs = skip_ws(b, a, z);
        let ce = trim_ws_end(b, cs, z);
        if cs >= ce {
            let p = a + z.saturating_sub(a).min(1);
            return p..p;
        }
        cs..ce
    };
    for &p in inner {
        cells.push(cell(start, p));
        start = p + 1;
    }
    cells.push(cell(start, if trailing { te - 1 } else { e }));
    cells
}

/// `300` → (300, None); `300x200` → (300, Some(200)).
fn parse_size(u: &[u16], from: usize, to: usize) -> Option<(u32, Option<u32>)> {
    let r = unicode::trim(u, from, to);
    let number = |a: usize, z: usize| -> Option<u32> {
        if a >= z {
            return None;
        }
        let mut v: u64 = 0;
        for &c in &u[a..z] {
            if !is_ascii_digit(c) {
                return None;
            }
            v = v * 10 + (c - ZERO) as u64;
            if v > u32::MAX as u64 {
                return None;
            }
        }
        Some(v as u32)
    };
    if let Some(x) = (r.start..r.end).find(|&k| u[k] == LOWER_X) {
        let w = number(r.start, x)?;
        let h = number(x + 1, r.end)?;
        return Some((w, Some(h)));
    }
    Some((number(r.start, r.end)?, None))
}

/// `![alt](a, b, …)` from `ts` to `te`: the paths in the round brackets
/// when there are two or more, split at commas outside `<…>`, trimmed, angle
/// brackets taken off; `None` otherwise (one path is an `Embed`).
fn gallery_targets(b: &[u16], ts: usize, te: usize) -> Option<Vec<String>> {
    if b[te - 1] != RPAREN {
        return None;
    }
    // The alt text's end: the first `](`.
    let close = (ts + 2..te - 1).find(|&k| b[k] == RBRACKET && b[k + 1] == LPAREN)?;
    let (start, end) = (close + 2, te - 1);
    let mut parts: Vec<(usize, usize)> = Vec::new();
    let (mut from, mut angled) = (start, false);
    for (k, &c) in b.iter().enumerate().take(end).skip(start) {
        match c {
            LT => angled = true,
            GT => angled = false,
            COMMA if !angled => {
                parts.push((from, k));
                from = k + 1;
            }
            _ => {}
        }
    }
    parts.push((from, end));
    if parts.len() < 2 {
        return None;
    }
    let mut targets = Vec::with_capacity(parts.len());
    for (s, e) in parts {
        let (mut s, mut e) = (skip_ws(b, s, e), trim_ws_end(b, s, e));
        if e > s + 1 && b[s] == LT && b[e - 1] == GT {
            s += 1;
            e -= 1;
        }
        if e <= s {
            return None;
        }
        targets.push(percent_decode(String::from_utf16_lossy(&b[s..e])));
    }
    Some(targets)
}

fn percent_decode(s: String) -> String {
    if !s.contains('%') || s.contains("://") {
        return s;
    }
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let hex = |c: u8| -> Option<u8> {
        match c {
            b'0'..=b'9' => Some(c - b'0'),
            b'A'..=b'F' => Some(c - b'A' + 10),
            b'a'..=b'f' => Some(c - b'a' + 10),
            _ => None,
        }
    };
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%'
            && i + 2 < b.len()
            && let (Some(h), Some(l)) = (hex(b[i + 1]), hex(b[i + 2]))
        {
            out.push(h * 16 + l);
            i += 3;
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    String::from_utf8(out).unwrap_or(s)
}

/// Nesting level for a continuation line indented by `cols`.
fn governing_level(list: &[ListEntry], cols: usize) -> usize {
    let l = list.iter().rev().find(|x| x.cols < cols).map_or(0, |x| x.level);
    (l + 1).min(255)
}

// ----- the parser ------------------------------------------------------------

pub(crate) struct BlockParser<'a> {
    b: &'a [u16],
    /// Start and end of every line (end excludes the `\n`, keeps a `\r`).
    starts: Vec<usize>,
    ends: Vec<usize>,
    /// Line end without a trailing `\r`.
    cends: Vec<usize>,
    /// `next_pct[i]`: first line `>= i` containing `%%`.
    next_pct: Vec<usize>,
    /// `next_math[i]`: first line `>= i` whose trimmed text ends with `$$`.
    next_math: Vec<usize>,
    lines: Vec<Line>,
    blocks: Vec<Block>,
    inline: InlineParser<'a>,
}

impl<'a> BlockParser<'a> {
    pub(crate) fn new(text: &'a [u16]) -> Self {
        let count = text.len();
        let mut starts = Vec::with_capacity(count / 32 + 1);
        let mut ends = Vec::with_capacity(count / 32 + 1);
        let mut start = 0;
        for (i, &c) in text.iter().enumerate() {
            if c == LF {
                starts.push(start);
                ends.push(i);
                start = i + 1;
            }
        }
        starts.push(start);
        ends.push(count);
        let cends = starts
            .iter()
            .zip(&ends)
            .map(|(&s, &e)| if e > s && text[e - 1] == CR { e - 1 } else { e })
            .collect();
        BlockParser {
            b: text,
            starts,
            ends,
            cends,
            next_pct: Vec::new(),
            next_math: Vec::new(),
            lines: Vec::new(),
            blocks: Vec::new(),
            inline: InlineParser::new(text),
        }
    }

    #[inline(always)]
    fn end(&self, i: usize) -> usize {
        self.cends[i]
    }

    pub(crate) fn run(mut self) -> Document {
        let n = self.starts.len();
        let b = self.b;
        self.next_pct = vec![NONE; n + 1];
        self.next_math = vec![NONE; n + 1];
        for i in (0..n).rev() {
            let s = self.starts[i];
            let e = self.end(i);
            self.next_pct[i] = if has_pair(b, s, e, PERCENT) { i } else { self.next_pct[i + 1] };
            let te = trim_ws_end(b, s, e);
            self.next_math[i] =
                if te >= s + 2 && b[te - 2] == DOLLAR && b[te - 1] == DOLLAR { i } else { self.next_math[i + 1] };
        }
        self.lines.reserve(n);
        let mut i = self.frontmatter();
        let mut list = Vec::new();
        while i < n {
            i = self.top_line(i, &mut list);
        }
        Document { lines: self.lines, blocks: self.blocks }
    }

    #[allow(clippy::too_many_arguments)]
    fn push(
        &mut self,
        i: usize,
        kind: LineKind,
        content: Range<usize>,
        ctx: &Ctx,
        inlines: Vec<Inline>,
        list: Option<ListMarker>,
        indent_level: usize,
    ) {
        self.lines.push(Line {
            range: self.starts[i]..self.ends[i],
            kind,
            quote: ctx.quote.clone(),
            list,
            content,
            inlines,
            block: ctx.block,
            indent_level,
        });
    }

    /// Push a line without inline content (empty content at the line end).
    fn push_bare(&mut self, i: usize, kind: LineKind, ctx: &Ctx) {
        let e = self.end(i);
        self.push(i, kind, e..e, ctx, Vec::new(), None, 0);
    }

    fn inlines(&mut self, r: Range<usize>) -> Vec<Inline> {
        let mut v = Vec::new();
        self.inline.parse(r, &mut v);
        v
    }

    fn push_block(&mut self, kind: BlockKind, lines: Range<usize>) {
        let range = self.starts[lines.start]..self.ends[lines.end - 1];
        self.blocks.push(Block { kind, lines, range });
    }

    // ----- frontmatter -----

    fn is_fm_fence(&self, i: usize, closing: bool) -> bool {
        let b = self.b;
        let s = self.starts[i];
        let te = trim_ws_end(b, s, self.end(i));
        if te - s != 3 {
            return false;
        }
        if b[s] == DASH && b[s + 1] == DASH && b[s + 2] == DASH {
            return true;
        }
        closing && b[s] == DOT && b[s + 1] == DOT && b[s + 2] == DOT
    }

    /// Parses frontmatter at the top; returns the first line after it.
    fn frontmatter(&mut self) -> usize {
        let n = self.starts.len();
        if n < 2 || !self.is_fm_fence(0, false) {
            return 0;
        }
        let Some(close) = (1..n).find(|&j| self.is_fm_fence(j, true)) else { return 0 };
        let ctx = Ctx::block(self.blocks.len());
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
        let s = self.starts[i];
        let e = self.end(i);
        let ws = skip_ws(b, s, e);
        let te = trim_ws_end(b, ws, e);
        let none = LineKind::Frontmatter { key: None, value: None, item: None };
        if ws == te || b[ws] == HASH {
            return none;
        }
        if b[ws] == DASH && (ws + 1 == te || is_ws(b[ws + 1])) {
            let is = skip_ws(b, ws + 1, te);
            return LineKind::Frontmatter { key: None, value: None, item: (is < te).then_some(is..te) };
        }
        let mut k = ws;
        while k < te && !(b[k] == COLON && (k + 1 == te || is_ws(b[k + 1]))) {
            k += 1;
        }
        if k == ws || k >= te {
            return none;
        }
        let key_end = trim_ws_end(b, ws, k);
        let vs = skip_ws(b, k + 1, te);
        LineKind::Frontmatter { key: Some(ws..key_end), value: (vs < te).then_some(vs..te), item: None }
    }

    // ----- top level -----

    fn top_line(&mut self, i: usize, list: &mut Vec<ListEntry>) -> usize {
        let b = self.b;
        let n = self.starts.len();
        let s = self.starts[i];
        let e = self.end(i);
        let (ws_end, cols) = indent(b, s, e);
        let ctx = Ctx::default();
        if ws_end == e {
            self.push_bare(i, LineKind::Blank, &ctx);
            return i + 1;
        }
        // A construct indented under a list item is that item's content
        // (Logseq's blocks): its lines get the item's continuation level.
        let under = if !list.is_empty() && cols >= 2 { Some(governing_level(list, cols)) } else { None };
        let first = self.lines.len();
        if quote_prefix(b, s, e).is_some() {
            let mut j = i + 1;
            while j < n && quote_prefix(b, self.starts[j], self.end(j)).is_some() {
                j += 1;
            }
            if cols == 0 {
                list.clear();
            }
            self.quote_run(i, j);
            self.indent_under(first, under);
            return j;
        }
        let hr = is_hr(b, s, e);
        let item = if hr { None } else { list_item(b, s, e) };
        if cols == 0 && item.is_none() {
            list.clear();
        }
        if let Some((f, lang)) = fence_open(b, s, e) {
            let j = self.code_block(i, f, lang);
            self.indent_under(first, under);
            return j;
        }
        if let Some(j) = self.math_block(i) {
            self.indent_under(first, under);
            return j;
        }
        if let Some(j) = self.comment_block(i) {
            self.indent_under(first, under);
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
        if item.is_none()
            && let Some(j) = self.table(i)
        {
            self.indent_under(first, under);
            return j;
        }
        self.tail_line(i, s, e, ws_end, cols, list, &ctx);
        i + 1
    }

    /// Lines pushed from `first` on are content of the list item at level
    /// `under - 1` (a construct indented under it).
    fn indent_under(&mut self, first: usize, under: Option<usize>) {
        if let Some(level) = under {
            for l in &mut self.lines[first..] {
                l.indent_level = level;
            }
        }
    }

    fn code_block(&mut self, i: usize, f: Fence, lang: String) -> usize {
        let n = self.starts.len();
        let ctx = Ctx::block(self.blocks.len());
        self.push_bare(i, LineKind::CodeFence { open: true, lang: lang.clone() }, &ctx);
        let mut j = i + 1;
        let mut closed = false;
        while j < n {
            if fence_close(self.b, self.starts[j], self.end(j), f) {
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
        let s = self.starts[i];
        let e = self.end(i);
        let ts = skip_ws(b, s, e);
        let te = trim_ws_end(b, ts, e);
        if !(te - ts >= 2 && b[ts] == DOLLAR && b[ts + 1] == DOLLAR) {
            return None;
        }
        let ctx = Ctx::block(self.blocks.len());
        if te - ts >= 4 && b[te - 2] == DOLLAR && b[te - 1] == DOLLAR {
            let tex_s = skip_ws(b, ts + 2, te - 2);
            let tex_e = trim_ws_end(b, tex_s, te - 2);
            self.push_bare(i, LineKind::Math { tex: tex_s..tex_e }, &ctx);
            self.push_block(BlockKind::Math { tex: string(b, tex_s, tex_e) }, i..i + 1);
            return Some(i + 1);
        }
        let close = self.next_math.get(i + 1).copied().unwrap_or(NONE);
        if close == NONE {
            return None;
        }
        let mut parts: Vec<String> = Vec::new();
        if te - ts == 2 {
            self.push_bare(i, LineKind::MathFence, &ctx);
        } else {
            let tex_s = skip_ws(b, ts + 2, te);
            parts.push(string(b, tex_s, te));
            self.push_bare(i, LineKind::Math { tex: tex_s..te }, &ctx);
        }
        for j in i + 1..close {
            let (s, e) = (self.starts[j], self.end(j));
            parts.push(string(b, s, e));
            self.push_bare(j, LineKind::Math { tex: s..e }, &ctx);
        }
        let (cs, ce) = (self.starts[close], self.end(close));
        let cts = skip_ws(b, cs, ce);
        let cte = trim_ws_end(b, cts, ce);
        if cte - cts == 2 {
            self.push_bare(close, LineKind::MathFence, &ctx);
        } else {
            let tex_e = trim_ws_end(b, cs, cte - 2);
            parts.push(string(b, cs, tex_e));
            self.push_bare(close, LineKind::Math { tex: cs..tex_e }, &ctx);
        }
        self.push_block(BlockKind::Math { tex: parts.join("\n") }, i..close + 1);
        Some(close + 1)
    }

    fn comment_block(&mut self, i: usize) -> Option<usize> {
        let b = self.b;
        let s = self.starts[i];
        let e = self.end(i);
        let ts = skip_ws(b, s, e);
        let te = trim_ws_end(b, ts, e);
        if !(te - ts >= 2 && b[ts] == PERCENT && b[ts + 1] == PERCENT) {
            return None;
        }
        if has_pair(b, ts + 2, te, PERCENT) {
            return None;
        }
        let close = self.next_pct.get(i + 1).copied().unwrap_or(NONE);
        if close == NONE {
            return None;
        }
        let ctx = Ctx::block(self.blocks.len());
        for j in i..=close {
            let (s, e) = (self.starts[j], self.end(j));
            let ts = skip_ws(b, s, e);
            let te = trim_ws_end(b, ts, e);
            let only = te - ts == 2 && b[ts] == PERCENT && b[ts + 1] == PERCENT;
            let fence = only && (j == i || j == close);
            self.push_bare(j, if fence { LineKind::CommentFence } else { LineKind::Comment }, &ctx);
        }
        self.push_block(BlockKind::Comment, i..close + 1);
        Some(close + 1)
    }

    fn table(&mut self, i: usize) -> Option<usize> {
        let b = self.b;
        let n = self.starts.len();
        if i + 1 >= n {
            return None;
        }
        let (s, e) = (self.starts[i], self.end(i));
        let pipes = unescaped_pipes(b, s, e);
        if pipes.is_empty() {
            return None;
        }
        let aligns = delimiter_row(b, self.starts[i + 1], self.end(i + 1))?;
        let cells = split_cells(b, s, e, &pipes);
        if cells.len() != aligns.len() {
            return None;
        }
        let ctx = Ctx::block(self.blocks.len());
        self.table_row(i, true, cells, &pipes, &ctx);
        self.push_bare(i + 1, LineKind::TableDelimiter, &ctx);
        let mut j = i + 2;
        while j < n {
            let (s, e) = (self.starts[j], self.end(j));
            if skip_ws(b, s, e) == e {
                break;
            }
            let pipes = unescaped_pipes(b, s, e);
            if pipes.is_empty() {
                break;
            }
            let cells = split_cells(b, s, e, &pipes);
            self.table_row(j, false, cells, &pipes, &ctx);
            j += 1;
        }
        self.push_block(BlockKind::Table { aligns }, i..j);
        Some(j)
    }

    fn table_row(&mut self, i: usize, header: bool, cells: Vec<Range<usize>>, pipes: &[usize], ctx: &Ctx) {
        let mut inl = Vec::new();
        for c in &cells {
            self.inline.parse(c.clone(), &mut inl);
        }
        let content = match (cells.first(), cells.last()) {
            (Some(a), Some(z)) => a.start..z.end,
            _ => {
                let e = self.end(i);
                e..e
            }
        };
        let pipes = pipes.iter().map(|&p| p..p + 1).collect();
        self.push(i, LineKind::TableRow { header, cells, pipes }, content, ctx, inl, None, 0);
    }

    // ----- single-line kinds (shared with quotes) -----

    fn heading_line(&mut self, i: usize, s: usize, e: usize, ctx: &Ctx) -> bool {
        let Some((level, marker, content, closing)) = heading(self.b, s, e) else { return false };
        let inl = self.inlines(content.clone());
        self.push(i, LineKind::Heading { level, marker, closing }, content, ctx, inl, None, 0);
        true
    }

    fn item_line(&mut self, i: usize, s: usize, item: Item, list: &mut Vec<ListEntry>, ctx: &Ctx) {
        while list.last().is_some_and(|last| last.cols >= item.cols) {
            list.pop();
        }
        let level = list.len().min(255);
        list.push(ListEntry { cols: item.cols, level });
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
        self.push(i, LineKind::ListItem, item.content..e, ctx, inl, Some(marker), 0);
    }

    /// Embed, footnote definition, list continuation or plain paragraph.
    #[allow(clippy::too_many_arguments)]
    fn tail_line(&mut self, i: usize, s: usize, e: usize, ws_end: usize, cols: usize, list: &[ListEntry], ctx: &Ctx) {
        let cont = if !list.is_empty() && cols >= 2 { Some(governing_level(list, cols)) } else { None };
        if let Some((kind, inl, range)) = self.embed(s, e) {
            self.push(i, kind, range, ctx, inl, None, cont.unwrap_or(0));
            return;
        }
        if let Some(le) = footnote_def(self.b, s, e) {
            let inl = self.inlines(le..e);
            self.push(i, LineKind::FootnoteDef { label: s..le }, le..e, ctx, inl, None, 0);
            return;
        }
        let start = if cont.is_some() { ws_end } else { s };
        let inl = self.inlines(start..e);
        self.push(i, LineKind::Paragraph, start..e, ctx, inl, None, cont.unwrap_or(0));
    }

    /// A line that is exactly one `![[…]]` or `![…](…)`.
    fn embed(&mut self, s: usize, e: usize) -> Option<(LineKind, Vec<Inline>, Range<usize>)> {
        let b = self.b;
        let ts = skip_ws(b, s, e);
        let te = trim_ws_end(b, ts, e);
        if te < ts + 5 || b[ts] != BANG || b[ts + 1] != LBRACKET || !(b[te - 1] == RBRACKET || b[te - 1] == RPAREN) {
            return None;
        }
        if let Some(targets) = gallery_targets(b, ts, te) {
            let inl = self.inlines(ts..te);
            return Some((LineKind::Gallery { targets }, inl, ts..te));
        }
        let inl = self.inlines(ts..te);
        let first = inl.first()?;
        if first.range != (ts..te) {
            return None;
        }
        let kind = match &first.kind {
            InlineKind::WikiLink { target, embed: true, .. } => {
                // `inner.split_once('|')`: the size is after the first `|`.
                let size = (ts + 3..te - 2).find(|&k| b[k] == PIPE).and_then(|k| parse_size(b, k + 1, te - 2));
                LineKind::Embed {
                    target: target.clone(),
                    width: size.map(|s| s.0),
                    height: size.and_then(|s| s.1),
                    wiki: true,
                }
            }
            InlineKind::Image { url } => {
                // `alt.rsplit_once('|')`: the size is after the last `|`.
                let c = first.content.clone();
                let size = (c.start..c.end).rev().find(|&k| b[k] == PIPE).and_then(|k| parse_size(b, k + 1, c.end));
                LineKind::Embed {
                    target: percent_decode(url.clone()),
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
        let mut list: Vec<ListEntry> = Vec::new();
        let mut depths: Vec<usize> = Vec::with_capacity(i1 - i0);
        let mut nested: Vec<(usize, usize, String, Option<char>)> = Vec::new();
        let mut prev_depth = 0;
        for i in i0..i1 {
            let s = self.starts[i];
            let e = self.end(i);
            let (depth, ps) = quote_prefix(b, s, e).unwrap_or((1, s));
            depths.push(depth);
            let prev = prev_depth;
            prev_depth = depth;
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
                && let Some((callout, fold, marker, title)) = callout_header(b, ps, e)
            {
                if i == i0 {
                    self.blocks[bi].kind = BlockKind::Callout { callout: callout.clone(), fold };
                } else {
                    nested.push((i, depth, callout.clone(), fold));
                }
                let inl = self.inlines(title.clone());
                self.push(i, LineKind::CalloutHeader { callout, fold, marker, title: title.clone() }, title, &ctx, inl, None, 0);
                list.clear();
                continue;
            }
            let hr = is_hr(b, ps, e);
            let item = if hr { None } else { list_item(b, ps, e) };
            if cols == 0 && item.is_none() {
                list.clear();
            }
            if let Some((f, lang)) = fence_open(b, ps, e) {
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
