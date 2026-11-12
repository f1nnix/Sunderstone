//! Inline (span-level) parser.
//!
//! Works on one line's content range and produces [`Inline`]s whose ranges
//! are byte offsets into the whole document.
//!
//! The parser runs one pass per construct, in precedence order. Every
//! recognised construct becomes an *atom*: later passes jump over it, and its
//! bytes are marked as covered so that covered text can't start a later
//! construct. Link text and inline-footnote text are marked `TEXT` instead of
//! `OPAQUE`: only emphasis and escapes may appear there, and each such text is
//! its own emphasis *segment* (delimiters never pair across a segment
//! boundary), mirroring how CommonMark parses link text as a nested sequence.

use std::ops::Range;

use crate::model::{Inline, InlineKind};

/// Byte not covered by any construct.
const FREE: u8 = 0;
/// Byte inside link / inline-footnote text: only emphasis and escapes.
const TEXT: u8 = 1;
/// Byte owned by a construct; nothing else may start or match here.
const OPAQUE: u8 = 2;

#[derive(Debug, Clone, Copy)]
struct Delim {
    ch: u8,
    /// Start of the not-yet-used part of the run.
    pos: usize,
    /// Remaining length.
    count: usize,
    /// Original run length (for the rule of 3).
    orig: usize,
    can_open: bool,
    can_close: bool,
    seg: u32,
    active: bool,
}

/// Reusable inline parser; keeps its scratch buffers between lines.
#[derive(Default)]
pub(crate) struct InlineParser {
    base: usize,
    level: Vec<u8>,
    /// `jump[i]` is the end of the atom starting at `i` (0 = none).
    jump: Vec<usize>,
    seg: Vec<u32>,
    /// `esc[i]`: byte `i` is escaped by a preceding backslash.
    esc: Vec<bool>,
    backslashes: Vec<usize>,
    /// `bmatch[i]` = index of the matching `]` + 1 for a `[` at `i`.
    bmatch: Vec<usize>,
    stack: Vec<usize>,
    delims: Vec<Delim>,
    next_seg: u32,
}

/// Bytes that can start or take part in some inline construct. A line
/// without any of them has no inlines.
fn is_trigger(c: u8) -> bool {
    matches!(
        c,
        b'`' | b'\\' | b'%' | b'$' | b'[' | b'<' | b'#' | b'^' | b'*' | b'_' | b'~' | b'=' | b':'
    )
}

#[inline]
fn is_space(c: u8) -> bool {
    c == b' ' || c == b'\t'
}

/// Unicode punctuation approximation: ASCII punctuation, or any non-ASCII
/// character that is neither alphanumeric nor whitespace (symbols such as
/// emoji count, as in CommonMark 0.31).
fn is_punct(c: char) -> bool {
    if c.is_ascii() {
        c.is_ascii_punctuation()
    } else {
        !c.is_alphanumeric() && !c.is_whitespace()
    }
}

/// (is whitespace, is punctuation) for flanking checks; line edges count as
/// whitespace.
fn classify(c: Option<char>) -> (bool, bool) {
    match c {
        None => (true, false),
        Some(c) => (c.is_whitespace(), is_punct(c)),
    }
}

fn run_end(b: &[u8], mut i: usize, c: u8) -> usize {
    while i < b.len() && b[i] == c {
        i += 1;
    }
    i
}

fn skip_spaces(b: &[u8], mut i: usize) -> usize {
    while i < b.len() && is_space(b[i]) {
        i += 1;
    }
    i
}

fn delim_index(c: u8) -> usize {
    match c {
        b'*' => 0,
        b'_' => 1,
        b'~' => 2,
        _ => 3,
    }
}

impl InlineParser {
    /// Parse `text[range]` and append its inlines (sorted by start, outer
    /// first on ties) to `out`.
    pub(crate) fn parse_into(&mut self, text: &str, range: Range<usize>, out: &mut Vec<Inline>) {
        if range.start >= range.end || range.end > text.len() {
            return;
        }
        let s = &text[range.clone()];
        if !s.bytes().any(is_trigger) {
            return;
        }
        let n = s.len();
        self.base = range.start;
        self.level.clear();
        self.level.resize(n + 1, FREE);
        self.jump.clear();
        self.jump.resize(n + 1, 0);
        self.seg.clear();
        self.seg.resize(n + 1, 0);
        self.esc.clear();
        self.esc.resize(n + 1, false);
        self.backslashes.clear();
        self.next_seg = 1;

        let first = out.len();
        self.code_spans(s, out);
        self.comments(s, out);
        self.math(s, out);
        self.wikilinks(s, out);
        self.links(s, out);
        self.autolinks(s, out);
        self.footnote_refs(s, out);
        self.inline_footnotes(s, out);
        self.html(s, out);
        self.urls(s, out);
        self.tags(s, out);
        self.block_id(s, out);
        self.emphasis(s, out);
        self.escapes(out);
        out[first..].sort_by(|a, b| {
            a.range.start.cmp(&b.range.start).then(b.range.end.cmp(&a.range.end))
        });
    }

    // ----- helpers ---------------------------------------------------------

    fn emit(
        &self,
        out: &mut Vec<Inline>,
        kind: InlineKind,
        range: (usize, usize),
        content: (usize, usize),
        marks: &[(usize, usize)],
    ) {
        let b = self.base;
        out.push(Inline {
            kind,
            range: b + range.0..b + range.1,
            content: b + content.0..b + content.1,
            marks: marks.iter().map(|&(x, y)| b + x..b + y).collect(),
        });
    }

    fn cover(&mut self, from: usize, to: usize, lvl: u8) {
        for l in &mut self.level[from..to] {
            if *l < lvl {
                *l = lvl;
            }
        }
    }

    /// Record an opaque atom.
    fn atom(&mut self, from: usize, to: usize) {
        self.cover(from, to, OPAQUE);
        self.jump[from] = to;
    }

    /// Give `from..to` its own emphasis segment.
    fn segment(&mut self, from: usize, to: usize, outer_at: usize) {
        let outer = self.seg[outer_at];
        let id = self.next_seg;
        self.next_seg = self.next_seg.wrapping_add(1).max(1);
        for k in from..to {
            if self.seg[k] == outer && self.level[k] != OPAQUE {
                self.seg[k] = id;
            }
        }
    }

    /// Not covered and not escaped.
    #[inline]
    fn free(&self, i: usize) -> bool {
        self.level[i] == FREE && !self.esc[i]
    }

    /// Match `[`/`]` pairs among free, unescaped brackets at top level.
    fn match_brackets(&mut self, b: &[u8]) {
        let n = b.len();
        self.bmatch.clear();
        self.bmatch.resize(n + 1, 0);
        self.stack.clear();
        let mut i = 0;
        while i < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if self.free(i) {
                if b[i] == b'[' {
                    self.stack.push(i);
                } else if b[i] == b']'
                    && let Some(o) = self.stack.pop()
                {
                    self.bmatch[o] = i + 1;
                }
            }
            i += 1;
        }
    }

    // ----- passes ----------------------------------------------------------

    /// Code spans and backslash escapes in one left-to-right pass, so that an
    /// escaped backtick can't open a span and backslashes inside a span are
    /// literal.
    fn code_spans(&mut self, s: &str, out: &mut Vec<Inline>) {
        let b = s.as_bytes();
        let n = b.len();
        // failed[len] = position from which no closing run of `len` exists.
        let mut failed = [usize::MAX; 33];
        let mut i = 0;
        while i < n {
            match b[i] {
                b'\\' if i + 1 < n && b[i + 1].is_ascii_punctuation() => {
                    self.esc[i + 1] = true;
                    self.backslashes.push(i);
                    i += 2;
                }
                b'`' => {
                    let open_end = run_end(b, i, b'`');
                    let len = open_end - i;
                    let memo = len < failed.len();
                    let mut found = None;
                    if !(memo && open_end >= failed[len]) {
                        let mut k = open_end;
                        while k < n {
                            if b[k] == b'`' {
                                let e = run_end(b, k, b'`');
                                if e - k == len {
                                    found = Some(k);
                                    break;
                                }
                                k = e;
                            } else {
                                k += 1;
                            }
                        }
                        if found.is_none() && memo {
                            failed[len] = open_end;
                        }
                    }
                    match found {
                        Some(close) => {
                            let end = close + len;
                            let (mut cs, mut ce) = (open_end, close);
                            let inner = &b[cs..ce];
                            if inner.len() >= 2
                                && inner[0] == b' '
                                && inner[inner.len() - 1] == b' '
                                && inner.iter().any(|&c| c != b' ')
                            {
                                cs += 1;
                                ce -= 1;
                            }
                            self.emit(out, InlineKind::Code, (i, end), (cs, ce), &[(i, cs), (ce, end)]);
                            self.atom(i, end);
                            i = end;
                        }
                        None => i = open_end,
                    }
                }
                _ => i += 1,
            }
        }
    }

    /// `%%comment%%`
    fn comments(&mut self, s: &str, out: &mut Vec<Inline>) {
        let b = s.as_bytes();
        let n = b.len();
        let mut i = 0;
        while i + 1 < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if b[i] == b'%' && b[i + 1] == b'%' && self.free(i) && self.free(i + 1) {
                let mut k = i + 2;
                let mut found = None;
                while k + 1 < n {
                    if self.jump[k] != 0 {
                        k = self.jump[k];
                        continue;
                    }
                    if b[k] == b'%' && b[k + 1] == b'%' && self.free(k) && self.free(k + 1) {
                        found = Some(k);
                        break;
                    }
                    k += 1;
                }
                let Some(k) = found else { return };
                self.emit(out, InlineKind::Comment, (i, k + 2), (i + 2, k), &[(i, i + 2), (k, k + 2)]);
                self.atom(i, k + 2);
                i = k + 2;
                continue;
            }
            i += 1;
        }
    }

    /// `$tex$` (never `$$`).
    fn math(&mut self, s: &str, out: &mut Vec<Inline>) {
        let b = s.as_bytes();
        let n = b.len();
        let mut i = 0;
        while i < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if b[i] == b'$'
                && self.free(i)
                && (i == 0 || b[i - 1] != b'$')
                && i + 1 < n
                && b[i + 1] != b'$'
                && !is_space(b[i + 1])
            {
                let mut k = i + 1;
                let mut found = None;
                while k < n {
                    if self.jump[k] != 0 {
                        k = self.jump[k];
                        continue;
                    }
                    if b[k] == b'$' && self.free(k) {
                        found = Some(k);
                        break;
                    }
                    k += 1;
                }
                if let Some(k) = found {
                    let after = b.get(k + 1).copied();
                    let ok = !is_space(b[k - 1])
                        && !after.is_some_and(|c| c.is_ascii_digit() || c == b'$');
                    if ok {
                        self.emit(out, InlineKind::Math, (i, k + 1), (i + 1, k), &[(i, i + 1), (k, k + 1)]);
                        self.atom(i, k + 1);
                        i = k + 1;
                        continue;
                    }
                }
            }
            i += 1;
        }
    }

    /// `[[target#heading|alias]]` and `![[…]]`.
    fn wikilinks(&mut self, s: &str, out: &mut Vec<Inline>) {
        let b = s.as_bytes();
        let n = b.len();
        let mut i = 0;
        while i + 1 < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if !(b[i] == b'[' && b[i + 1] == b'[' && self.free(i) && self.free(i + 1)) {
                i += 1;
                continue;
            }
            let mut k = i + 2;
            let mut found = None;
            let mut nested = false;
            while k + 1 < n {
                if self.jump[k] != 0 {
                    k = self.jump[k];
                    continue;
                }
                if b[k] == b'[' && b[k + 1] == b'[' {
                    nested = true;
                    break;
                }
                if b[k] == b']' && b[k + 1] == b']' {
                    found = Some(k);
                    break;
                }
                k += 1;
            }
            let Some(close) = found else {
                if nested {
                    i += 1;
                    continue;
                }
                return;
            };
            let (is, ie) = (i + 2, close);
            if s[is..ie].trim().is_empty() {
                i = close;
                continue;
            }
            let embed = i > 0 && b[i - 1] == b'!' && self.free(i - 1);
            let start = if embed { i - 1 } else { i };
            let bar = b[is..ie].iter().position(|&c| c == b'|').map(|p| is + p);
            let (sep, alias) = match bar {
                Some(p) if p > is && b[p - 1] == b'\\' => (p - 1, p + 1),
                Some(p) => (p, p + 1),
                None => (ie, ie),
            };
            let hash = b[is..sep].iter().position(|&c| c == b'#').map(|p| is + p);
            let target = s[is..hash.unwrap_or(sep)].trim().to_string();
            let heading = hash.map(|h| s[h + 1..sep].trim().to_string());
            let (content, open_mark) = if bar.is_some() {
                ((alias, ie), (start, alias))
            } else {
                ((is, ie), (start, is))
            };
            let end = close + 2;
            self.emit(
                out,
                InlineKind::WikiLink { target, heading, embed },
                (start, end),
                content,
                &[open_mark, (close, end)],
            );
            self.atom(start, end);
            i = end;
        }
    }

    /// `[text](dest "title")` and `![alt](url)`.
    fn links(&mut self, s: &str, out: &mut Vec<Inline>) {
        let b = s.as_bytes();
        let n = b.len();
        if !b.contains(&b'(') {
            return;
        }
        self.match_brackets(b);
        let mut i = 0;
        while i < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if b[i] == b'[' && self.free(i) && self.bmatch[i] != 0 {
                let close = self.bmatch[i] - 1;
                if close + 1 < n
                    && b[close + 1] == b'('
                    && let Some((url, end)) = self.link_dest(s, close + 2)
                {
                    let image = i > 0 && b[i - 1] == b'!' && self.free(i - 1);
                    let start = if image { i - 1 } else { i };
                    let kind = if image { InlineKind::Image { url } } else { InlineKind::Link { url } };
                    self.emit(out, kind, (start, end + 1), (i + 1, close), &[(start, i + 1), (close, end + 1)]);
                    if image {
                        self.atom(start, end + 1);
                    } else {
                        self.cover(start, i + 1, OPAQUE);
                        self.cover(close, end + 1, OPAQUE);
                        self.cover(i + 1, close, TEXT);
                        self.segment(i + 1, close, i);
                        self.jump[start] = end + 1;
                    }
                    i = end + 1;
                    continue;
                }
            }
            i += 1;
        }
    }

    /// Parses `dest "title")` starting at `p` (just after `(`). Returns the
    /// destination and the index of the closing `)`.
    fn link_dest(&self, s: &str, p: usize) -> Option<(String, usize)> {
        let b = s.as_bytes();
        let n = b.len();
        let mut p = skip_spaces(b, p);
        let url;
        if p < n && b[p] == b'<' {
            let q = p + 1 + b[p + 1..].iter().position(|&c| c == b'>' || c == b'<')?;
            if b[q] != b'>' {
                return None;
            }
            url = s[p + 1..q].to_string();
            p = q + 1;
        } else {
            let us = p;
            let mut depth = 0usize;
            while p < n {
                if self.jump[p] != 0 {
                    p = self.jump[p];
                    continue;
                }
                let c = b[p];
                if is_space(c) {
                    break;
                }
                if c == b'\\' && p + 1 < n && b[p + 1].is_ascii_punctuation() {
                    p += 2;
                    continue;
                }
                if c == b'(' {
                    depth += 1;
                } else if c == b')' {
                    if depth == 0 {
                        break;
                    }
                    depth -= 1;
                }
                p += 1;
            }
            p = p.min(n);
            url = s[us..p].to_string();
        }
        let before_title = p;
        p = skip_spaces(b, p);
        if p < n && p > before_title && matches!(b[p], b'"' | b'\'' | b'(') {
            let closer = if b[p] == b'(' { b')' } else { b[p] };
            let mut q = p + 1;
            while q < n && b[q] != closer {
                if b[q] == b'\\' {
                    q += 1;
                }
                q += 1;
            }
            if q >= n {
                return None;
            }
            p = skip_spaces(b, q + 1);
        }
        // The closing paren must not sit inside an earlier construct.
        if p < n && b[p] == b')' && self.level[p] == FREE {
            Some((url, p))
        } else {
            None
        }
    }

    /// `<scheme://…>` and `<user@host.tld>`.
    fn autolinks(&mut self, s: &str, out: &mut Vec<Inline>) {
        let b = s.as_bytes();
        let n = b.len();
        let mut i = 0;
        while i < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if b[i] == b'<' && self.free(i) {
                let mut k = i + 1;
                while k < n
                    && !matches!(b[k], b' ' | b'\t' | b'<' | b'>')
                    && self.level[k] == FREE
                {
                    k += 1;
                }
                if k < n
                    && b[k] == b'>'
                    && k > i + 1
                    && let Some(url) = autolink_url(&s[i + 1..k])
                {
                    self.emit(out, InlineKind::Autolink { url }, (i, k + 1), (i + 1, k), &[(i, i + 1), (k, k + 1)]);
                    self.atom(i, k + 1);
                    i = k + 1;
                    continue;
                }
            }
            i += 1;
        }
    }

    /// `[^label]`
    fn footnote_refs(&mut self, s: &str, out: &mut Vec<Inline>) {
        let b = s.as_bytes();
        let n = b.len();
        let mut i = 0;
        while i + 2 < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if b[i] == b'[' && b[i + 1] == b'^' && self.free(i) && self.free(i + 1) {
                let mut k = i + 2;
                while k < n && b[k] != b']' && !b[k].is_ascii_whitespace() && self.level[k] == FREE {
                    k += 1;
                }
                if k < n && b[k] == b']' && k > i + 2 && self.free(k) {
                    self.emit(out, InlineKind::FootnoteRef, (i, k + 1), (i + 2, k), &[(i, i + 2), (k, k + 1)]);
                    self.atom(i, k + 1);
                    i = k + 1;
                    continue;
                }
            }
            i += 1;
        }
    }

    /// `^[note text]`
    fn inline_footnotes(&mut self, s: &str, out: &mut Vec<Inline>) {
        let b = s.as_bytes();
        let n = b.len();
        if !s.contains("^[") {
            return;
        }
        self.match_brackets(b);
        let mut i = 0;
        while i + 1 < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if b[i] == b'^' && b[i + 1] == b'[' && self.free(i) && self.free(i + 1) && self.bmatch[i + 1] != 0 {
                let close = self.bmatch[i + 1] - 1;
                if close > i + 2 {
                    let end = close + 1;
                    self.emit(out, InlineKind::InlineFootnote, (i, end), (i + 2, close), &[(i, i + 2), (close, end)]);
                    self.cover(i, i + 2, OPAQUE);
                    self.cover(close, end, OPAQUE);
                    self.cover(i + 2, close, TEXT);
                    self.segment(i + 2, close, i);
                    self.jump[i] = end;
                    i = end;
                    continue;
                }
            }
            i += 1;
        }
    }

    /// `<tag …>`, `</tag>`, `<br/>`, `<!-- … -->`.
    fn html(&mut self, s: &str, out: &mut Vec<Inline>) {
        let b = s.as_bytes();
        let n = b.len();
        let mut i = 0;
        while i < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if b[i] == b'<'
                && self.free(i)
                && let Some(end) = html_tag_end(b, i)
                && self.level[i..end].iter().all(|&l| l == FREE)
            {
                self.emit(out, InlineKind::Html, (i, end), (i, end), &[]);
                self.atom(i, end);
                i = end;
                continue;
            }
            i += 1;
        }
    }

    /// Bare `http(s)://` URLs.
    fn urls(&mut self, s: &str, out: &mut Vec<Inline>) {
        let b = s.as_bytes();
        let n = b.len();
        if !s.contains("://") {
            return;
        }
        let mut i = 0;
        while i < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if b[i] != b'h' || self.level[i] != FREE {
                i += 1;
                continue;
            }
            let rest = &s[i..];
            let scheme = if rest.starts_with("https://") {
                8
            } else if rest.starts_with("http://") {
                7
            } else {
                i += 1;
                continue;
            };
            if s[..i].chars().next_back().is_some_and(|c| c.is_alphanumeric()) {
                i += 1;
                continue;
            }
            let mut k = i + scheme;
            while k < n {
                if self.jump[k] != 0 || self.level[k] != FREE {
                    break;
                }
                let c = b[k];
                if c < 0x80 {
                    if c <= b' ' || c == b'<' || c == b'>' || c == 0x7f {
                        break;
                    }
                    k += 1;
                } else {
                    let ch = s[k..].chars().next().unwrap_or(' ');
                    if ch.is_whitespace() {
                        break;
                    }
                    k += ch.len_utf8();
                }
            }
            let min = i + scheme;
            while k > min {
                let last = b[k - 1];
                let trim = match last {
                    b'.' | b',' | b';' | b':' | b'!' | b'?' | b'*' | b'_' | b'~' | b'\'' | b'"' => true,
                    b')' => count(&b[i..k], b'(') < count(&b[i..k], b')'),
                    b']' => count(&b[i..k], b'[') < count(&b[i..k], b']'),
                    _ => false,
                };
                if !trim {
                    break;
                }
                k -= 1;
            }
            if k > min {
                self.emit(out, InlineKind::Url { url: s[i..k].to_string() }, (i, k), (i, k), &[]);
                self.atom(i, k);
                i = k;
                continue;
            }
            i += 1;
        }
    }

    /// `#tag`, `#nested/tag`.
    fn tags(&mut self, s: &str, out: &mut Vec<Inline>) {
        let b = s.as_bytes();
        let n = b.len();
        let mut i = 0;
        while i + 1 < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if b[i] == b'#'
                && self.free(i)
                && s[..i].chars().next_back().is_none_or(|c| c.is_whitespace() || c == '(')
            {
                let mut k = i + 1;
                let mut non_digit = false;
                for ch in s[i + 1..].chars() {
                    let ok = ch.is_alphanumeric() || ch == '_' || ch == '/' || ch == '-';
                    if !ok || self.level[k] != FREE || self.esc[k] {
                        break;
                    }
                    if !ch.is_ascii_digit() {
                        non_digit = true;
                    }
                    k += ch.len_utf8();
                }
                if k > i + 1 && non_digit {
                    self.emit(out, InlineKind::Tag, (i, k), (i, k), &[]);
                    self.atom(i, k);
                    i = k;
                    continue;
                }
            }
            i += 1;
        }
    }

    /// ` ^block-id` at the end of the line.
    fn block_id(&mut self, s: &str, out: &mut Vec<Inline>) {
        let b = s.as_bytes();
        let mut e = b.len();
        while e > 0 && is_space(b[e - 1]) {
            e -= 1;
        }
        let mut k = e;
        while k > 0 && (b[k - 1].is_ascii_alphanumeric() || b[k - 1] == b'-') {
            k -= 1;
        }
        if k == e || k == 0 || b[k - 1] != b'^' {
            return;
        }
        let caret = k - 1;
        if caret > 0 && !is_space(b[caret - 1]) {
            return;
        }
        if self.esc[caret] || self.level[caret..e].iter().any(|&l| l != FREE) {
            return;
        }
        self.emit(out, InlineKind::BlockId, (caret, e), (caret, e), &[]);
        self.atom(caret, e);
    }

    /// CommonMark delimiter-run algorithm for `*`/`_`, plus `~~` and `==`.
    fn emphasis(&mut self, s: &str, out: &mut Vec<Inline>) {
        let b = s.as_bytes();
        let n = b.len();
        self.delims.clear();
        let mut i = 0;
        while i < n {
            let c = b[i];
            if !matches!(c, b'*' | b'_' | b'~' | b'=') || self.level[i] == OPAQUE || self.esc[i] {
                i += 1;
                continue;
            }
            let mut j = i + 1;
            while j < n && b[j] == c && self.level[j] != OPAQUE && !self.esc[j] {
                j += 1;
            }
            let len = j - i;
            if (c == b'~' || c == b'=') && len != 2 {
                i = j;
                continue;
            }
            let (pw, pp) = classify(s[..i].chars().next_back());
            let (nw, np) = classify(s[j..].chars().next());
            let left = !nw && (!np || pw || pp);
            let right = !pw && (!pp || nw || np);
            let (can_open, can_close) = if c == b'_' {
                (left && (!right || pp), right && (!left || np))
            } else {
                (left, right)
            };
            if can_open || can_close {
                self.delims.push(Delim {
                    ch: c,
                    pos: i,
                    count: len,
                    orig: len,
                    can_open,
                    can_close,
                    seg: self.seg[i],
                    active: true,
                });
            }
            i = j;
        }
        if self.delims.len() < 2 {
            return;
        }
        self.delims.sort_by_key(|d| (d.seg, d.pos));
        let mut lo = 0;
        while lo < self.delims.len() {
            let mut hi = lo + 1;
            while hi < self.delims.len() && self.delims[hi].seg == self.delims[lo].seg {
                hi += 1;
            }
            self.match_delims(lo, hi, out);
            lo = hi;
        }
    }

    fn match_delims(&mut self, lo: usize, hi: usize, out: &mut Vec<Inline>) {
        let mut bottom = [lo; 24];
        for c in lo..hi {
            loop {
                let cl = self.delims[c];
                if !cl.active || !cl.can_close || cl.count == 0 {
                    break;
                }
                let emph = cl.ch == b'*' || cl.ch == b'_';
                let key = delim_index(cl.ch) * 6 + usize::from(cl.can_open) * 3 + cl.orig % 3;
                let mut found = None;
                let mut o = c;
                while o > bottom[key] {
                    o -= 1;
                    let op = self.delims[o];
                    if !op.active || op.ch != cl.ch || !op.can_open || op.count == 0 {
                        continue;
                    }
                    if emph
                        && (op.can_close || cl.can_open)
                        && (op.orig + cl.orig).is_multiple_of(3)
                        && !(op.orig.is_multiple_of(3) && cl.orig.is_multiple_of(3))
                    {
                        continue;
                    }
                    found = Some(o);
                    break;
                }
                let Some(o) = found else {
                    bottom[key] = c;
                    if !cl.can_open {
                        self.delims[c].active = false;
                    }
                    break;
                };
                let op = self.delims[o];
                let used = if !emph || (op.count >= 2 && cl.count >= 2) { 2 } else { 1 };
                let kind = match cl.ch {
                    b'~' => InlineKind::Strike,
                    b'=' => InlineKind::Highlight,
                    _ if used == 2 => InlineKind::Strong,
                    _ => InlineKind::Emphasis,
                };
                let os = op.pos + op.count - used;
                let cs = cl.pos;
                self.emit(out, kind, (os, cs + used), (os + used, cs), &[(os, os + used), (cs, cs + used)]);
                self.delims[o].count -= used;
                if self.delims[o].count == 0 {
                    self.delims[o].active = false;
                }
                self.delims[c].pos += used;
                self.delims[c].count -= used;
                for d in &mut self.delims[o + 1..c] {
                    d.active = false;
                }
            }
        }
    }

    /// Emit `\x` escapes that aren't swallowed by an opaque construct.
    fn escapes(&self, out: &mut Vec<Inline>) {
        for &p in &self.backslashes {
            if self.level[p] != OPAQUE && self.level[p + 1] != OPAQUE {
                self.emit(out, InlineKind::Escape, (p, p + 2), (p + 1, p + 2), &[(p, p + 1)]);
            }
        }
    }
}

fn count(b: &[u8], c: u8) -> usize {
    b.iter().filter(|&&x| x == c).count()
}

/// End (exclusive) of an HTML tag or comment starting at `b[i] == '<'`.
fn html_tag_end(b: &[u8], i: usize) -> Option<usize> {
    let n = b.len();
    if b[i..].starts_with(b"<!--") {
        let p = b[i + 4..].windows(3).position(|w| w == b"-->")?;
        return Some(i + 4 + p + 3);
    }
    let mut k = i + 1;
    let closing = k < n && b[k] == b'/';
    if closing {
        k += 1;
    }
    if !(k < n && b[k].is_ascii_alphabetic()) {
        return None;
    }
    while k < n && (b[k].is_ascii_alphanumeric() || b[k] == b'-') {
        k += 1;
    }
    if closing {
        k = skip_spaces(b, k);
        return (k < n && b[k] == b'>').then_some(k + 1);
    }
    if k < n && b[k] == b'>' {
        return Some(k + 1);
    }
    if k + 1 < n && b[k] == b'/' && b[k + 1] == b'>' {
        return Some(k + 2);
    }
    if k < n && is_space(b[k]) {
        let mut quote = 0u8;
        while k < n {
            let c = b[k];
            if quote != 0 {
                if c == quote {
                    quote = 0;
                }
            } else if c == b'"' || c == b'\'' {
                quote = c;
            } else if c == b'>' {
                return Some(k + 1);
            } else if c == b'<' {
                return None;
            }
            k += 1;
        }
    }
    None
}

/// URL for an autolink body, or `None` when it isn't one.
fn autolink_url(inner: &str) -> Option<String> {
    if let Some(p) = inner.find("://") {
        let scheme = &inner[..p];
        let valid = (1..=32).contains(&scheme.len())
            && scheme.as_bytes()[0].is_ascii_alphabetic()
            && scheme.bytes().all(|c| c.is_ascii_alphanumeric() || matches!(c, b'+' | b'.' | b'-'));
        return (valid && p + 3 < inner.len()).then(|| inner.to_string());
    }
    if let Some(addr) = inner.strip_prefix("mailto:") {
        return is_email(addr).then(|| inner.to_string());
    }
    is_email(inner).then(|| format!("mailto:{inner}"))
}

fn is_email(s: &str) -> bool {
    let Some((local, domain)) = s.split_once('@') else { return false };
    if local.is_empty()
        || !local.bytes().all(|c| c.is_ascii_alphanumeric() || b".!#$%&'*+/=?^_`{|}~-".contains(&c))
    {
        return false;
    }
    let labels: Vec<&str> = domain.split('.').collect();
    labels.len() >= 2
        && labels.iter().all(|l| {
            !l.is_empty()
                && !l.starts_with('-')
                && !l.ends_with('-')
                && l.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')
        })
}
