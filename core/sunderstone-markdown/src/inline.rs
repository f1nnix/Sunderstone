//! Inline (span-level) parser (Swift `InlineParser.swift`).
//!
//! Works on one line's content range and produces `Inline`s whose ranges
//! are UTF-16 offsets into the whole document.
//!
//! The parser runs one pass per construct, in precedence order. Every
//! recognised construct becomes an *atom*: later passes jump over it, and
//! its units are marked as covered so that covered text can't start a later
//! construct. Link text and inline-footnote text are marked `TEXT` instead
//! of `OPAQUE`: only emphasis and escapes may appear there, and each such
//! text is its own emphasis *segment* (delimiters never pair across a
//! segment boundary), mirroring how CommonMark parses link text as a nested
//! sequence.

use std::ops::Range;

use crate::model::{Inline, InlineKind};
use crate::unicode::*;

/// Unit not covered by any construct.
const FREE: u8 = 0;
/// Unit inside link / inline-footnote text: only emphasis and escapes.
const TEXT: u8 = 1;
/// Unit owned by a construct; nothing else may start or match here.
const OPAQUE: u8 = 2;

#[derive(Clone, Copy)]
struct Delim {
    ch: u16,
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

/// Units that can start or take part in some inline construct. A line
/// without any of them has no inlines.
#[inline(always)]
fn is_trigger(c: u16) -> bool {
    matches!(
        c,
        BACKTICK | BACKSLASH | PERCENT | DOLLAR | LBRACKET | LT | HASH | CARET | STAR | UNDERSCORE | TILDE | EQ | COLON
    )
}

/// Unicode punctuation approximation: ASCII punctuation, or any non-ASCII
/// character that is neither alphanumeric nor whitespace (symbols such as
/// emoji count, as in CommonMark 0.31).
fn is_punct(c: u32) -> bool {
    if c < 0x80 {
        return is_ascii_punct(c as u16);
    }
    !is_alphanumeric(c) && !is_whitespace(c)
}

/// (is whitespace, is punctuation) for flanking checks; line edges count as
/// whitespace.
fn classify(c: Option<u32>) -> (bool, bool) {
    match c {
        None => (true, false),
        Some(c) => (is_whitespace(c), is_punct(c)),
    }
}

#[inline(always)]
fn delim_index(c: u16) -> usize {
    match c {
        STAR => 0,
        UNDERSCORE => 1,
        TILDE => 2,
        _ => 3,
    }
}

/// Reusable inline parser; keeps its scratch buffers between lines.
pub(crate) struct InlineParser<'a> {
    /// The whole document.
    doc: &'a [u16],
    /// The current line content: `doc[base..base + n]`.
    s: &'a [u16],
    n: usize,
    base: usize,
    level: Vec<u8>,
    /// `jump[i]` is the end of the atom starting at `i` (0 = none).
    jump: Vec<usize>,
    seg: Vec<u32>,
    /// `esc[i]`: unit `i` is escaped by a preceding backslash.
    esc: Vec<bool>,
    /// `bmatch[i]` = index of the matching `]` + 1 for a `[` at `i`.
    bmatch: Vec<usize>,
    /// `failed[len]` = position from which no closing backtick run of `len`
    /// exists.
    failed: [usize; 33],
    /// Position from which no `-->` exists in the line (memo for HTML
    /// comments; output-neutral, keeps `<!--<!--…` linear).
    no_comment_close: usize,
    backslashes: Vec<usize>,
    stack: Vec<usize>,
    delims: Vec<Delim>,
    next_seg: u32,
}

impl<'a> InlineParser<'a> {
    pub(crate) fn new(doc: &'a [u16]) -> Self {
        InlineParser {
            doc,
            s: &doc[..0],
            n: 0,
            base: 0,
            level: Vec::with_capacity(256),
            jump: Vec::with_capacity(256),
            seg: Vec::with_capacity(256),
            esc: Vec::with_capacity(256),
            bmatch: Vec::with_capacity(256),
            failed: [usize::MAX; 33],
            no_comment_close: usize::MAX,
            backslashes: Vec::new(),
            stack: Vec::new(),
            delims: Vec::new(),
            next_seg: 1,
        }
    }

    /// Parse `doc[range]` and append its inlines (sorted by start, outer
    /// first on ties) to `out`.
    pub(crate) fn parse(&mut self, range: Range<usize>, out: &mut Vec<Inline>) {
        if range.start >= range.end || range.end > self.doc.len() {
            return;
        }
        let s = &self.doc[range.clone()];
        if !s.iter().any(|&c| is_trigger(c)) {
            return;
        }
        let n = s.len();
        self.s = s;
        self.n = n;
        self.base = range.start;
        reset(&mut self.level, n + 1, FREE);
        reset(&mut self.jump, n + 1, 0);
        reset(&mut self.seg, n + 1, 0);
        reset(&mut self.esc, n + 1, false);
        self.backslashes.clear();
        self.next_seg = 1;

        let first = out.len();
        self.code_spans(out);
        self.comments(out);
        self.math(out);
        self.wikilinks(out);
        self.links(out);
        self.autolinks(out);
        self.footnote_refs(out);
        self.inline_footnotes(out);
        self.html(out);
        self.urls(out);
        self.tags(out);
        self.block_id(out);
        self.emphasis(out);
        self.escapes(out);
        if out.len() - first > 1 {
            // Stable sort: by start, then outer (longer) first, then emission order.
            out[first..].sort_by(|a, b| a.range.start.cmp(&b.range.start).then(b.range.end.cmp(&a.range.end)));
        }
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
            marks: marks.iter().map(|m| b + m.0..b + m.1).collect(),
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
    #[inline(always)]
    fn free(&self, i: usize) -> bool {
        self.level[i] == FREE && !self.esc[i]
    }

    fn run_end(&self, mut i: usize, c: u16) -> usize {
        while i < self.n && self.s[i] == c {
            i += 1;
        }
        i
    }

    fn skip_spaces(&self, mut i: usize) -> usize {
        while i < self.n && is_ws(self.s[i]) {
            i += 1;
        }
        i
    }

    fn contains(&self, c: u16) -> bool {
        self.s.contains(&c)
    }

    fn contains_seq(&self, seq: &[u16]) -> bool {
        self.s.windows(seq.len()).any(|w| w == seq)
    }

    /// `s[a..z]` with Unicode whitespace trimmed (`str::trim`).
    fn trimmed(&self, a: usize, z: usize) -> (usize, usize) {
        let r = trim(self.s, a, z);
        (r.start, r.end)
    }

    fn trimmed_string(&self, a: usize, z: usize) -> String {
        let (x, y) = self.trimmed(a, z);
        string(self.s, x, y)
    }

    /// The scalar ending at `i`, or `None` at the start of the line.
    #[inline(always)]
    fn scalar_before(&self, i: usize) -> Option<u32> {
        if i > 0 { Some(scalar_before(self.s, i, 0).0) } else { None }
    }

    /// Match `[`/`]` pairs among free, unescaped brackets at top level.
    fn match_brackets(&mut self) {
        reset(&mut self.bmatch, self.n + 1, 0);
        self.stack.clear();
        let mut i = 0;
        while i < self.n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if self.free(i) {
                if self.s[i] == LBRACKET {
                    self.stack.push(i);
                } else if self.s[i] == RBRACKET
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
    fn code_spans(&mut self, out: &mut Vec<Inline>) {
        let (s, n) = (self.s, self.n);
        self.failed = [usize::MAX; 33];
        let mut i = 0;
        while i < n {
            let c = s[i];
            if c == BACKSLASH && i + 1 < n && is_ascii_punct(s[i + 1]) {
                self.esc[i + 1] = true;
                self.backslashes.push(i);
                i += 2;
            } else if c == BACKTICK {
                let open_end = self.run_end(i, BACKTICK);
                let len = open_end - i;
                let memo = len < 33;
                let mut found = None;
                if !(memo && open_end >= self.failed[len]) {
                    let mut k = open_end;
                    while k < n {
                        if s[k] == BACKTICK {
                            let e = self.run_end(k, BACKTICK);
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
                        self.failed[len] = open_end;
                    }
                }
                if let Some(close) = found {
                    let end = close + len;
                    let (mut cs, mut ce) = (open_end, close);
                    if ce - cs >= 2 && s[cs] == SPACE && s[ce - 1] == SPACE && s[cs..ce].iter().any(|&c| c != SPACE) {
                        cs += 1;
                        ce -= 1;
                    }
                    self.emit(out, InlineKind::Code, (i, end), (cs, ce), &[(i, cs), (ce, end)]);
                    self.atom(i, end);
                    i = end;
                } else {
                    i = open_end;
                }
            } else {
                i += 1;
            }
        }
    }

    /// `%%comment%%`
    fn comments(&mut self, out: &mut Vec<Inline>) {
        let (s, n) = (self.s, self.n);
        let mut i = 0;
        while i + 1 < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if s[i] == PERCENT && s[i + 1] == PERCENT && self.free(i) && self.free(i + 1) {
                let mut k = i + 2;
                let mut found = None;
                while k + 1 < n {
                    if self.jump[k] != 0 {
                        k = self.jump[k];
                        continue;
                    }
                    if s[k] == PERCENT && s[k + 1] == PERCENT && self.free(k) && self.free(k + 1) {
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
    fn math(&mut self, out: &mut Vec<Inline>) {
        let (s, n) = (self.s, self.n);
        let mut i = 0;
        while i < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if s[i] == DOLLAR
                && self.free(i)
                && (i == 0 || s[i - 1] != DOLLAR)
                && i + 1 < n
                && s[i + 1] != DOLLAR
                && !is_ws(s[i + 1])
            {
                let mut k = i + 1;
                let mut found = None;
                while k < n {
                    if self.jump[k] != 0 {
                        k = self.jump[k];
                        continue;
                    }
                    if s[k] == DOLLAR && self.free(k) {
                        found = Some(k);
                        break;
                    }
                    k += 1;
                }
                if let Some(k) = found {
                    let after_bad = k + 1 < n && (is_ascii_digit(s[k + 1]) || s[k + 1] == DOLLAR);
                    if !is_ws(s[k - 1]) && !after_bad {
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
    fn wikilinks(&mut self, out: &mut Vec<Inline>) {
        let (s, n) = (self.s, self.n);
        let mut i = 0;
        while i + 1 < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if !(s[i] == LBRACKET && s[i + 1] == LBRACKET && self.free(i) && self.free(i + 1)) {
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
                if s[k] == LBRACKET && s[k + 1] == LBRACKET {
                    nested = true;
                    break;
                }
                if s[k] == RBRACKET && s[k + 1] == RBRACKET {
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
            let (in_s, in_e) = (i + 2, close);
            let (ta, tz) = self.trimmed(in_s, in_e);
            if ta == tz {
                i = close;
                continue;
            }
            let embed = i > 0 && s[i - 1] == BANG && self.free(i - 1);
            let start = if embed { i - 1 } else { i };
            let bar = (in_s..in_e).find(|&p| s[p] == PIPE);
            let (sep, alias) = match bar {
                Some(p) if p > in_s && s[p - 1] == BACKSLASH => (p - 1, p + 1),
                Some(p) => (p, p + 1),
                None => (in_e, in_e),
            };
            let hash = (in_s..sep).find(|&p| s[p] == HASH);
            let target = self.trimmed_string(in_s, hash.unwrap_or(sep));
            let heading = hash.map(|h| self.trimmed_string(h + 1, sep));
            let (content, open_mark) =
                if bar.is_some() { ((alias, in_e), (start, alias)) } else { ((in_s, in_e), (start, in_s)) };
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
    fn links(&mut self, out: &mut Vec<Inline>) {
        if !self.contains(LPAREN) {
            return;
        }
        self.match_brackets();
        let (s, n) = (self.s, self.n);
        // A destination needs a closing `)` after it; without one the
        // (otherwise linear) scan would be repeated for every `[x](`.
        let last_rparen = s.iter().rposition(|&c| c == RPAREN);
        let mut i = 0;
        while i < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if s[i] == LBRACKET && self.free(i) && self.bmatch[i] != 0 {
                let close = self.bmatch[i] - 1;
                if close + 1 < n
                    && s[close + 1] == LPAREN
                    && last_rparen.is_some_and(|r| r >= close + 2)
                    && let Some((url, end)) = self.link_dest(close + 2)
                {
                    let image = i > 0 && s[i - 1] == BANG && self.free(i - 1);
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

    /// Parses `dest "title")` starting at `p0` (just after `(`). Returns the
    /// destination and the index of the closing `)`.
    fn link_dest(&self, p0: usize) -> Option<(String, usize)> {
        let (s, n) = (self.s, self.n);
        let mut p = self.skip_spaces(p0);
        // The destination's range; the string is built only on success.
        let url: (usize, usize);
        if p < n && s[p] == LT {
            let mut q = p + 1;
            while q < n && s[q] != GT && s[q] != LT {
                q += 1;
            }
            if !(q < n && s[q] == GT) {
                return None;
            }
            url = (p + 1, q);
            p = q + 1;
        } else {
            let us = p;
            let mut depth = 0usize;
            while p < n {
                if self.jump[p] != 0 {
                    p = self.jump[p];
                    continue;
                }
                let c = s[p];
                if is_ws(c) {
                    break;
                }
                if c == BACKSLASH && p + 1 < n && is_ascii_punct(s[p + 1]) {
                    p += 2;
                    continue;
                }
                if c == LPAREN {
                    depth += 1;
                } else if c == RPAREN {
                    if depth == 0 {
                        break;
                    }
                    depth -= 1;
                }
                p += 1;
            }
            p = p.min(n);
            url = (us, p);
        }
        let before_title = p;
        p = self.skip_spaces(p);
        if p < n && p > before_title && (s[p] == QUOTE || s[p] == APOS || s[p] == LPAREN) {
            let closer = if s[p] == LPAREN { RPAREN } else { s[p] };
            let mut q = p + 1;
            while q < n && s[q] != closer {
                if s[q] == BACKSLASH {
                    q += 1;
                }
                q += 1;
            }
            if q >= n {
                return None;
            }
            p = self.skip_spaces(q + 1);
        }
        // The closing paren must not sit inside an earlier construct.
        if p < n && s[p] == RPAREN && self.level[p] == FREE {
            return Some((string(s, url.0, url.1), p));
        }
        None
    }

    /// `<scheme://…>` and `<user@host.tld>`.
    fn autolinks(&mut self, out: &mut Vec<Inline>) {
        let (s, n) = (self.s, self.n);
        let mut i = 0;
        while i < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if s[i] == LT && self.free(i) {
                let mut k = i + 1;
                while k < n {
                    let c = s[k];
                    if c == SPACE || c == TAB || c == LT || c == GT || self.level[k] != FREE {
                        break;
                    }
                    k += 1;
                }
                if k < n
                    && s[k] == GT
                    && k > i + 1
                    && let Some(url) = self.autolink_url(i + 1, k)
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

    /// URL for an autolink body `s[a..z]`, or `None` when it isn't one.
    fn autolink_url(&self, a: usize, z: usize) -> Option<String> {
        let s = self.s;
        let mut p = a;
        while p + 3 <= z {
            if s[p] == COLON && s[p + 1] == SLASH && s[p + 2] == SLASH {
                break;
            }
            p += 1;
        }
        if p + 3 <= z {
            let len = p - a;
            let valid = (1..=32).contains(&len)
                && is_ascii_alpha(s[a])
                && s[a..p].iter().all(|&c| is_ascii_alnum(c) || c == PLUS || c == DOT || c == DASH);
            return if valid && p + 3 < z { Some(string(s, a, z)) } else { None };
        }
        const MAILTO: [u16; 7] = [0x6D, 0x61, 0x69, 0x6C, 0x74, 0x6F, 0x3A]; // "mailto:"
        if z - a >= MAILTO.len() && s[a..a + MAILTO.len()] == MAILTO {
            return if self.is_email(a + MAILTO.len(), z) { Some(string(s, a, z)) } else { None };
        }
        if self.is_email(a, z) { Some(format!("mailto:{}", string(s, a, z))) } else { None }
    }

    fn is_email(&self, a: usize, z: usize) -> bool {
        let s = self.s;
        let Some(at) = (a..z).find(|&k| s[k] == AT) else { return false };
        if at <= a {
            return false;
        }
        for &c in &s[a..at] {
            if is_ascii_alnum(c) {
                continue;
            }
            match c {
                DOT | BANG | HASH | DOLLAR | PERCENT | AMP | APOS | STAR | PLUS | SLASH | EQ | QUESTION | CARET
                | UNDERSCORE | BACKTICK | LBRACE | PIPE | RBRACE | TILDE | DASH => continue,
                _ => return false,
            }
        }
        // Labels split by `.`: at least two, each non-empty, alphanumeric or
        // `-`, not starting or ending with `-`.
        let mut labels = 0;
        let mut ls = at + 1;
        let mut k = at + 1;
        loop {
            if k == z || s[k] == DOT {
                if k == ls || s[ls] == DASH || s[k - 1] == DASH {
                    return false;
                }
                labels += 1;
                if k == z {
                    break;
                }
                ls = k + 1;
            } else if !(is_ascii_alnum(s[k]) || s[k] == DASH) {
                return false;
            }
            k += 1;
        }
        labels >= 2
    }

    /// `[^label]`
    fn footnote_refs(&mut self, out: &mut Vec<Inline>) {
        let (s, n) = (self.s, self.n);
        let mut i = 0;
        while i + 2 < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if s[i] == LBRACKET && s[i + 1] == CARET && self.free(i) && self.free(i + 1) {
                let mut k = i + 2;
                while k < n && s[k] != RBRACKET && !is_ascii_whitespace(s[k]) && self.level[k] == FREE {
                    k += 1;
                }
                if k < n && s[k] == RBRACKET && k > i + 2 && self.free(k) {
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
    fn inline_footnotes(&mut self, out: &mut Vec<Inline>) {
        if !self.contains_seq(&[CARET, LBRACKET]) {
            return;
        }
        self.match_brackets();
        let (s, n) = (self.s, self.n);
        let mut i = 0;
        while i + 1 < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if s[i] == CARET && s[i + 1] == LBRACKET && self.free(i) && self.free(i + 1) && self.bmatch[i + 1] != 0 {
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
    fn html(&mut self, out: &mut Vec<Inline>) {
        let (s, n) = (self.s, self.n);
        self.no_comment_close = usize::MAX;
        let mut i = 0;
        while i < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if s[i] == LT
                && self.free(i)
                && let Some(end) = self.html_tag_end(i)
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

    /// End (exclusive) of an HTML tag or comment starting at `s[i] == '<'`.
    fn html_tag_end(&mut self, i: usize) -> Option<usize> {
        let (s, n) = (self.s, self.n);
        if i + 4 <= n && s[i + 1] == BANG && s[i + 2] == DASH && s[i + 3] == DASH {
            if i + 4 >= self.no_comment_close {
                return None;
            }
            let mut k = i + 4;
            while k + 3 <= n {
                if s[k] == DASH && s[k + 1] == DASH && s[k + 2] == GT {
                    return Some(k + 3);
                }
                k += 1;
            }
            self.no_comment_close = i + 4;
            return None;
        }
        let mut k = i + 1;
        let closing = k < n && s[k] == SLASH;
        if closing {
            k += 1;
        }
        if !(k < n && is_ascii_alpha(s[k])) {
            return None;
        }
        while k < n && (is_ascii_alnum(s[k]) || s[k] == DASH) {
            k += 1;
        }
        if closing {
            k = self.skip_spaces(k);
            return if k < n && s[k] == GT { Some(k + 1) } else { None };
        }
        if k < n && s[k] == GT {
            return Some(k + 1);
        }
        if k + 1 < n && s[k] == SLASH && s[k + 1] == GT {
            return Some(k + 2);
        }
        if k < n && is_ws(s[k]) {
            let mut quote = 0u16;
            while k < n {
                let c = s[k];
                if quote != 0 {
                    if c == quote {
                        quote = 0;
                    }
                } else if c == QUOTE || c == APOS {
                    quote = c;
                } else if c == GT {
                    return Some(k + 1);
                } else if c == LT {
                    return None;
                }
                k += 1;
            }
        }
        None
    }

    /// Bare `http(s)://` URLs.
    fn urls(&mut self, out: &mut Vec<Inline>) {
        if !self.contains_seq(&[COLON, SLASH, SLASH]) {
            return;
        }
        const HTTP: [u16; 4] = [0x68, 0x74, 0x74, 0x70]; // "http"
        let (s, n) = (self.s, self.n);
        let mut i = 0;
        while i < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if s[i] != LOWER_H || self.level[i] != FREE {
                i += 1;
                continue;
            }
            // "http://" or "https://"
            let mut scheme = 0;
            if i + 7 <= n && s[i..i + 4] == HTTP {
                if i + 8 <= n && s[i + 4] == LOWER_S && s[i + 5] == COLON && s[i + 6] == SLASH && s[i + 7] == SLASH {
                    scheme = 8;
                } else if s[i + 4] == COLON && s[i + 5] == SLASH && s[i + 6] == SLASH {
                    scheme = 7;
                }
            }
            if scheme == 0 {
                i += 1;
                continue;
            }
            if self.scalar_before(i).is_some_and(is_alphanumeric) {
                i += 1;
                continue;
            }
            let mut k = i + scheme;
            while k < n {
                if self.jump[k] != 0 || self.level[k] != FREE {
                    break;
                }
                let c = s[k];
                if c < 0x80 {
                    if c <= SPACE || c == LT || c == GT || c == 0x7F {
                        break;
                    }
                    k += 1;
                } else {
                    let (ch, l) = scalar_at(s, k, n);
                    if is_whitespace(ch) {
                        break;
                    }
                    k += l;
                }
            }
            let min_end = i + scheme;
            while k > min_end {
                let trim = match s[k - 1] {
                    DOT | COMMA | SEMICOLON | COLON | BANG | QUESTION | STAR | UNDERSCORE | TILDE | APOS | QUOTE => true,
                    RPAREN => count(s, i, k, LPAREN) < count(s, i, k, RPAREN),
                    RBRACKET => count(s, i, k, LBRACKET) < count(s, i, k, RBRACKET),
                    _ => false,
                };
                if !trim {
                    break;
                }
                k -= 1;
            }
            if k > min_end {
                self.emit(out, InlineKind::Url { url: string(s, i, k) }, (i, k), (i, k), &[]);
                self.atom(i, k);
                i = k;
                continue;
            }
            i += 1;
        }
    }

    /// `#tag`, `#nested/tag`.
    fn tags(&mut self, out: &mut Vec<Inline>) {
        let (s, n) = (self.s, self.n);
        let mut i = 0;
        while i + 1 < n {
            if self.jump[i] != 0 {
                i = self.jump[i];
                continue;
            }
            if s[i] == HASH && self.free(i) {
                let ok = match self.scalar_before(i) {
                    Some(prev) => is_whitespace(prev) || prev == 0x28,
                    None => true,
                };
                if ok {
                    let mut k = i + 1;
                    let mut non_digit = false;
                    while k < n {
                        let (ch, l) = scalar_at(s, k, n);
                        let good = is_alphanumeric(ch) || ch == 0x5F || ch == 0x2F || ch == 0x2D;
                        if !good || self.level[k] != FREE || self.esc[k] {
                            break;
                        }
                        if !is_ascii_digit_scalar(ch) {
                            non_digit = true;
                        }
                        k += l;
                    }
                    if k > i + 1 && non_digit {
                        self.emit(out, InlineKind::Tag, (i, k), (i, k), &[]);
                        self.atom(i, k);
                        i = k;
                        continue;
                    }
                }
            }
            i += 1;
        }
    }

    /// ` ^block-id` at the end of the line.
    fn block_id(&mut self, out: &mut Vec<Inline>) {
        let s = self.s;
        let mut e = self.n;
        while e > 0 && is_ws(s[e - 1]) {
            e -= 1;
        }
        let mut k = e;
        while k > 0 && (is_ascii_alnum(s[k - 1]) || s[k - 1] == DASH) {
            k -= 1;
        }
        if k == e || k == 0 || s[k - 1] != CARET {
            return;
        }
        let caret = k - 1;
        if caret > 0 && !is_ws(s[caret - 1]) {
            return;
        }
        if self.esc[caret] {
            return;
        }
        if self.level[caret..e].iter().any(|&l| l != FREE) {
            return;
        }
        self.emit(out, InlineKind::BlockId, (caret, e), (caret, e), &[]);
        self.atom(caret, e);
    }

    /// CommonMark delimiter-run algorithm for `*`/`_`, plus `~~` and `==`.
    fn emphasis(&mut self, out: &mut Vec<Inline>) {
        let (s, n) = (self.s, self.n);
        self.delims.clear();
        let mut i = 0;
        while i < n {
            let c = s[i];
            if !(c == STAR || c == UNDERSCORE || c == TILDE || c == EQ) || self.level[i] == OPAQUE || self.esc[i] {
                i += 1;
                continue;
            }
            let mut j = i + 1;
            while j < n && s[j] == c && self.level[j] != OPAQUE && !self.esc[j] {
                j += 1;
            }
            let len = j - i;
            if (c == TILDE || c == EQ) && len != 2 {
                i = j;
                continue;
            }
            let (pw, pp) = classify(self.scalar_before(i));
            let (nw, np) = classify(if j < n { Some(scalar_at(s, j, n).0) } else { None });
            let left = !nw && (!np || pw || pp);
            let right = !pw && (!pp || nw || np);
            let (can_open, can_close) =
                if c == UNDERSCORE { (left && (!right || pp), right && (!left || np)) } else { (left, right) };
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
        self.delims.sort_by(|a, b| a.seg.cmp(&b.seg).then(a.pos.cmp(&b.pos)));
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
                let emph = cl.ch == STAR || cl.ch == UNDERSCORE;
                let key = delim_index(cl.ch) * 6 + if cl.can_open { 3 } else { 0 } + cl.orig % 3;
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
                let Some(found) = found else {
                    bottom[key] = c;
                    if !cl.can_open {
                        self.delims[c].active = false;
                    }
                    break;
                };
                let op = self.delims[found];
                let used = if !emph || (op.count >= 2 && cl.count >= 2) { 2 } else { 1 };
                let kind = match cl.ch {
                    TILDE => InlineKind::Strike,
                    EQ => InlineKind::Highlight,
                    _ if used == 2 => InlineKind::Strong,
                    _ => InlineKind::Emphasis,
                };
                let os = op.pos + op.count - used;
                let cs = cl.pos;
                self.emit(out, kind, (os, cs + used), (os + used, cs), &[(os, os + used), (cs, cs + used)]);
                self.delims[found].count -= used;
                if self.delims[found].count == 0 {
                    self.delims[found].active = false;
                }
                self.delims[c].pos += used;
                self.delims[c].count -= used;
                for d in &mut self.delims[found + 1..c] {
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

/// `v` as `len` copies of `value`, keeping its allocation.
#[inline]
fn reset<T: Copy>(v: &mut Vec<T>, len: usize, value: T) {
    v.clear();
    v.resize(len, value);
}

fn count(s: &[u16], a: usize, z: usize, c: u16) -> usize {
    s[a..z].iter().filter(|&&x| x == c).count()
}
