//! The Markdown model packed into one flat buffer, for the editors.
//!
//! UniFFI lifts nested records field by field, which costs ~7 ms for a
//! 40 KB note in Swift; the editor reparses on every keystroke. So the
//! document crosses as `u32` words (little-endian) plus a table of the few
//! strings it holds, and Swift's `PackedDocument` decoder (SunderstoneMarkdown)
//! builds its own model from it in a tight loop.
//!
//! Layout, all `u32`:
//! ```text
//! header:  MAGIC VERSION line_count block_count string_count
//! strings: per string: byte_len, then the UTF-8 bytes padded to 4
//! lines:   per line (see `line`)
//! blocks:  per block (see `block`)
//! ```
//! `NONE` marks an absent optional; strings are indices into the table.

use sunderstone_markdown as md;
use std::ops::Range;

pub const MAGIC: u32 = 0x4B4D_4450; // "KMDP"
pub const VERSION: u32 = 1;
pub const NONE: u32 = u32::MAX;

struct Packer {
    words: Vec<u32>,
    strings: Vec<String>,
}

impl Packer {
    fn u(&mut self, v: usize) {
        self.words.push(v as u32);
    }
    fn w(&mut self, v: u32) {
        self.words.push(v);
    }
    fn b(&mut self, v: bool) {
        self.words.push(v as u32);
    }
    fn r(&mut self, r: &Range<usize>) {
        self.words.push(r.start as u32);
        self.words.push(r.end as u32);
    }
    fn opt_r(&mut self, r: &Option<Range<usize>>) {
        match r {
            Some(r) => self.r(r),
            None => {
                self.words.push(NONE);
                self.words.push(NONE);
            }
        }
    }
    fn rs(&mut self, rs: &[Range<usize>]) {
        self.u(rs.len());
        for r in rs {
            self.r(r);
        }
    }
    fn s(&mut self, s: &str) {
        self.words.push(self.strings.len() as u32);
        self.strings.push(s.to_owned());
    }
    fn opt_s(&mut self, s: &Option<String>) {
        match s {
            Some(s) => self.s(s),
            None => self.words.push(NONE),
        }
    }
    fn ch(&mut self, c: Option<char>) {
        self.words.push(c.map_or(NONE, |c| c as u32));
    }
}

/// The document as bytes (little-endian `u32` words).
pub fn pack(doc: &md::Document) -> Vec<u8> {
    let mut body = Packer { words: Vec::with_capacity(doc.lines.len() * 24 + 16), strings: Vec::new() };
    for l in &doc.lines {
        line(&mut body, l);
    }
    for b in &doc.blocks {
        block(&mut body, b);
    }
    let mut head: Vec<u32> = Vec::with_capacity(5 + body.strings.len() * 4);
    head.extend([MAGIC, VERSION, doc.lines.len() as u32, doc.blocks.len() as u32, body.strings.len() as u32]);
    for s in &body.strings {
        let bytes = s.as_bytes();
        head.push(bytes.len() as u32);
        for chunk in bytes.chunks(4) {
            let mut word = [0u8; 4];
            word[..chunk.len()].copy_from_slice(chunk);
            head.push(u32::from_le_bytes(word));
        }
    }
    let mut out = Vec::with_capacity((head.len() + body.words.len()) * 4);
    for w in head.iter().chain(body.words.iter()) {
        out.extend_from_slice(&w.to_le_bytes());
    }
    out
}

fn line(p: &mut Packer, l: &md::Line) {
    use md::LineKind as K;
    p.r(&l.range);
    match &l.kind {
        K::Blank => p.w(0),
        K::Paragraph => p.w(1),
        K::Heading { level, marker, closing } => {
            p.w(2);
            p.u(*level);
            p.r(marker);
            p.opt_r(closing);
        }
        K::ListItem => p.w(3),
        K::Hr => p.w(4),
        K::CalloutHeader { callout, fold, marker, title } => {
            p.w(5);
            p.s(callout);
            p.ch(*fold);
            p.r(marker);
            p.r(title);
        }
        K::CodeFence { open, lang } => {
            p.w(6);
            p.b(*open);
            p.s(lang);
        }
        K::Code => p.w(7),
        K::MathFence => p.w(8),
        K::Math { tex } => {
            p.w(9);
            p.r(tex);
        }
        K::CommentFence => p.w(10),
        K::Comment => p.w(11),
        K::FrontmatterFence => p.w(12),
        K::Frontmatter { key, value, item } => {
            p.w(13);
            p.opt_r(key);
            p.opt_r(value);
            p.opt_r(item);
        }
        K::TableRow { header, cells, pipes } => {
            p.w(14);
            p.b(*header);
            p.rs(cells);
            p.rs(pipes);
        }
        K::TableDelimiter => p.w(15),
        K::Embed { target, width, height, wiki } => {
            p.w(16);
            p.s(target);
            p.w(width.unwrap_or(NONE));
            p.w(height.unwrap_or(NONE));
            p.b(*wiki);
        }
        K::FootnoteDef { label } => {
            p.w(17);
            p.r(label);
        }
        K::Gallery { targets } => {
            p.w(18);
            p.w(targets.len() as u32);
            for t in targets {
                p.s(t);
            }
        }
    }
    match &l.quote {
        Some(q) => {
            p.w(1);
            p.u(q.depth);
            p.r(&q.range);
        }
        None => p.w(0),
    }
    match &l.list {
        Some(m) => {
            p.w(1);
            p.r(&m.indent);
            p.u(m.level);
            p.r(&m.marker);
            match m.ordered {
                Some(n) => {
                    p.w(1);
                    p.w(n as u32);
                    p.w((n >> 32) as u32);
                }
                None => p.w(0),
            }
            match &m.task {
                Some(t) => {
                    p.w(1);
                    p.r(&t.range);
                    p.w(t.state as u32);
                }
                None => p.w(0),
            }
            p.r(&m.prefix);
        }
        None => p.w(0),
    }
    p.r(&l.content);
    p.w(l.block.map_or(NONE, |b| b as u32));
    p.u(l.indent_level);
    p.u(l.inlines.len());
    for i in &l.inlines {
        inline(p, i);
    }
}

fn inline(p: &mut Packer, i: &md::Inline) {
    use md::InlineKind as K;
    match &i.kind {
        K::Strong => p.w(0),
        K::Emphasis => p.w(1),
        K::Strike => p.w(2),
        K::Highlight => p.w(3),
        K::Code => p.w(4),
        K::Math => p.w(5),
        K::Comment => p.w(6),
        K::WikiLink { target, heading, embed } => {
            p.w(7);
            p.s(target);
            p.opt_s(heading);
            p.b(*embed);
        }
        K::Link { url } => {
            p.w(8);
            p.s(url);
        }
        K::Image { url } => {
            p.w(9);
            p.s(url);
        }
        K::Autolink { url } => {
            p.w(10);
            p.s(url);
        }
        K::Url { url } => {
            p.w(11);
            p.s(url);
        }
        K::Tag => p.w(12),
        K::FootnoteRef => p.w(13),
        K::InlineFootnote => p.w(14),
        K::Escape => p.w(15),
        K::BlockId => p.w(16),
        K::Html => p.w(17),
    }
    p.r(&i.range);
    p.r(&i.content);
    p.rs(&i.marks);
}

fn block(p: &mut Packer, b: &md::Block) {
    use md::BlockKind as K;
    match &b.kind {
        K::Code { lang, closed } => {
            p.w(0);
            p.s(lang);
            p.b(*closed);
        }
        K::Math { tex } => {
            p.w(1);
            p.s(tex);
        }
        K::Comment => p.w(2),
        K::Frontmatter => p.w(3),
        K::Table { aligns } => {
            p.w(4);
            p.u(aligns.len());
            for a in aligns {
                p.w(match a {
                    md::Align::Default => 0,
                    md::Align::Left => 1,
                    md::Align::Center => 2,
                    md::Align::Right => 3,
                });
            }
        }
        K::Callout { callout, fold } => {
            p.w(5);
            p.s(callout);
            p.ch(*fold);
        }
        K::Quote => p.w(6),
    }
    p.r(&b.lines);
    p.r(&b.range);
}

/// Parses a note and packs it (see the module docs).
#[uniffi::export]
pub fn parse_markdown_packed(text: String) -> Vec<u8> {
    pack(&md::parse(&text))
}

/// [`parse_markdown_packed`] for a note given as UTF-16 code units,
/// little-endian (an odd last byte is ignored). For an `NSString`, whose
/// characters copy out at memory speed: no UTF-8 on either side, and lone
/// surrogates stay as they are.
#[uniffi::export]
pub fn parse_markdown_packed_utf16(units: Vec<u8>) -> Vec<u8> {
    pack(&md::parse_utf16(&utf16(&units)))
}

/// Little-endian UTF-16 bytes as code units.
pub(crate) fn utf16(bytes: &[u8]) -> Vec<u16> {
    bytes.as_chunks::<2>().0.iter().map(|c| u16::from_le_bytes(*c)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn words(bytes: &[u8]) -> Vec<u32> {
        bytes.chunks(4).map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]])).collect()
    }

    #[test]
    fn header_counts_lines_blocks_and_strings() {
        let doc = md::parse("# Title\n\n```rust\nfn x() {}\n```\n[[Note#Head|alias]] and [a](http://x)\n");
        let w = words(&pack(&doc));
        assert_eq!(w[0], MAGIC);
        assert_eq!(w[1], VERSION);
        assert_eq!(w[2] as usize, doc.lines.len());
        assert_eq!(w[3] as usize, doc.blocks.len());
        // "rust" (fence line), "rust" (block), "Note", "Head", "http://x".
        assert!(w[4] >= 4);
    }

    #[test]
    fn utf16_input_packs_the_same() {
        let text = "# Tïtle 🎉\n- [ ] a [[Note]] $x$\n```rust\nfn x() {}\n```\n";
        let bytes: Vec<u8> = text.encode_utf16().flat_map(u16::to_le_bytes).collect();
        assert_eq!(parse_markdown_packed_utf16(bytes), parse_markdown_packed(text.into()));
        // A lone surrogate is one unit, as in the editor's text.
        let lone: Vec<u8> = [0x61u16, 0xD800, 0x0A, 0x62].iter().flat_map(|u| u.to_le_bytes()).collect();
        let w = words(&parse_markdown_packed_utf16(lone));
        assert_eq!(w[2], 2, "two lines");
    }

    #[test]
    fn empty_text_is_one_blank_line() {
        let w = words(&pack(&md::parse("")));
        assert_eq!((w[2], w[3], w[4]), (1, 0, 0));
    }
}
