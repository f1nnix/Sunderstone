//! The Markdown model as UniFFI records, for the editors' Live Preview.
//!
//! A mirror of `konijn_markdown::Document` with UTF-16 ranges as
//! [`MdRange`] (`u32`: notes are far below 4 G units). The Swift side turns
//! it into its own `Document` (KonijnMarkdown), whose shape is the same.

use konijn_markdown as md;
use std::ops::Range;

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
pub struct MdRange {
    pub start: u32,
    pub end: u32,
}

impl From<&Range<usize>> for MdRange {
    fn from(r: &Range<usize>) -> Self {
        MdRange { start: r.start as u32, end: r.end as u32 }
    }
}

fn range(r: &Range<usize>) -> MdRange {
    r.into()
}

fn ranges(rs: &[Range<usize>]) -> Vec<MdRange> {
    rs.iter().map(range).collect()
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct MdDocument {
    pub lines: Vec<MdLine>,
    pub blocks: Vec<MdBlock>,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct MdLine {
    pub range: MdRange,
    pub kind: MdLineKind,
    pub quote: Option<MdQuotePrefix>,
    pub list: Option<MdListMarker>,
    pub content: MdRange,
    pub inlines: Vec<MdInline>,
    pub block: Option<u32>,
    pub indent_level: u32,
}

#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum MdLineKind {
    Blank,
    Paragraph,
    Heading { level: u32, marker: MdRange, closing: Option<MdRange> },
    ListItem,
    Hr,
    CalloutHeader { callout: String, fold: Option<String>, marker: MdRange, title: MdRange },
    CodeFence { open: bool, lang: String },
    Code,
    MathFence,
    Math { tex: MdRange },
    CommentFence,
    Comment,
    FrontmatterFence,
    Frontmatter { key: Option<MdRange>, value: Option<MdRange>, item: Option<MdRange> },
    TableRow { header: bool, cells: Vec<MdRange>, pipes: Vec<MdRange> },
    TableDelimiter,
    Embed { target: String, width: Option<u32>, height: Option<u32>, wiki: bool },
    FootnoteDef { label: MdRange },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
pub struct MdQuotePrefix {
    pub depth: u32,
    pub range: MdRange,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct MdListMarker {
    pub indent: MdRange,
    pub level: u32,
    pub marker: MdRange,
    pub ordered: Option<u64>,
    pub task: Option<MdTaskBox>,
    pub prefix: MdRange,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct MdTaskBox {
    pub range: MdRange,
    pub state: String,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct MdBlock {
    pub kind: MdBlockKind,
    pub lines: MdRange,
    pub range: MdRange,
}

#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum MdBlockKind {
    Code { lang: String, closed: bool },
    Math { tex: String },
    Comment,
    Frontmatter,
    Table { aligns: Vec<MdAlign> },
    Callout { callout: String, fold: Option<String> },
    Quote,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum MdAlign {
    Default,
    Left,
    Center,
    Right,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct MdInline {
    pub kind: MdInlineKind,
    pub range: MdRange,
    pub content: MdRange,
    pub marks: Vec<MdRange>,
}

#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum MdInlineKind {
    Strong,
    Emphasis,
    Strike,
    Highlight,
    Code,
    Math,
    Comment,
    WikiLink { target: String, heading: Option<String>, embed: bool },
    Link { url: String },
    Image { url: String },
    Autolink { url: String },
    Url { url: String },
    Tag,
    FootnoteRef,
    InlineFootnote,
    Escape,
    BlockId,
    Html,
}

/// Parses a note for Live Preview. Called on every edit, on the main
/// thread: a 40 KB note takes about 0.3 ms in Rust.
#[uniffi::export]
pub fn parse_markdown(text: String) -> MdDocument {
    document(&md::parse(&text))
}

pub fn document(doc: &md::Document) -> MdDocument {
    MdDocument {
        lines: doc.lines.iter().map(line).collect(),
        blocks: doc.blocks.iter().map(block).collect(),
    }
}

fn line(l: &md::Line) -> MdLine {
    MdLine {
        range: range(&l.range),
        kind: line_kind(&l.kind),
        quote: l.quote.as_ref().map(|q| MdQuotePrefix { depth: q.depth as u32, range: range(&q.range) }),
        list: l.list.as_ref().map(|m| MdListMarker {
            indent: range(&m.indent),
            level: m.level as u32,
            marker: range(&m.marker),
            ordered: m.ordered,
            task: m.task.as_ref().map(|t| MdTaskBox { range: range(&t.range), state: t.state.to_string() }),
            prefix: range(&m.prefix),
        }),
        content: range(&l.content),
        inlines: l.inlines.iter().map(inline).collect(),
        block: l.block.map(|b| b as u32),
        indent_level: l.indent_level as u32,
    }
}

fn line_kind(k: &md::LineKind) -> MdLineKind {
    use md::LineKind as K;
    match k {
        K::Blank => MdLineKind::Blank,
        K::Paragraph => MdLineKind::Paragraph,
        K::Heading { level, marker, closing } => {
            MdLineKind::Heading { level: *level as u32, marker: range(marker), closing: closing.as_ref().map(range) }
        }
        K::ListItem => MdLineKind::ListItem,
        K::Hr => MdLineKind::Hr,
        K::CalloutHeader { callout, fold, marker, title } => MdLineKind::CalloutHeader {
            callout: callout.clone(),
            fold: fold.map(|c| c.to_string()),
            marker: range(marker),
            title: range(title),
        },
        K::CodeFence { open, lang } => MdLineKind::CodeFence { open: *open, lang: lang.clone() },
        K::Code => MdLineKind::Code,
        K::MathFence => MdLineKind::MathFence,
        K::Math { tex } => MdLineKind::Math { tex: range(tex) },
        K::CommentFence => MdLineKind::CommentFence,
        K::Comment => MdLineKind::Comment,
        K::FrontmatterFence => MdLineKind::FrontmatterFence,
        K::Frontmatter { key, value, item } => MdLineKind::Frontmatter {
            key: key.as_ref().map(range),
            value: value.as_ref().map(range),
            item: item.as_ref().map(range),
        },
        K::TableRow { header, cells, pipes } => {
            MdLineKind::TableRow { header: *header, cells: ranges(cells), pipes: ranges(pipes) }
        }
        K::TableDelimiter => MdLineKind::TableDelimiter,
        K::Embed { target, width, height, wiki } => {
            MdLineKind::Embed { target: target.clone(), width: *width, height: *height, wiki: *wiki }
        }
        K::FootnoteDef { label } => MdLineKind::FootnoteDef { label: range(label) },
    }
}

fn block(b: &md::Block) -> MdBlock {
    use md::BlockKind as K;
    let kind = match &b.kind {
        K::Code { lang, closed } => MdBlockKind::Code { lang: lang.clone(), closed: *closed },
        K::Math { tex } => MdBlockKind::Math { tex: tex.clone() },
        K::Comment => MdBlockKind::Comment,
        K::Frontmatter => MdBlockKind::Frontmatter,
        K::Table { aligns } => MdBlockKind::Table {
            aligns: aligns
                .iter()
                .map(|a| match a {
                    md::Align::Default => MdAlign::Default,
                    md::Align::Left => MdAlign::Left,
                    md::Align::Center => MdAlign::Center,
                    md::Align::Right => MdAlign::Right,
                })
                .collect(),
        },
        K::Callout { callout, fold } => MdBlockKind::Callout { callout: callout.clone(), fold: fold.map(|c| c.to_string()) },
        K::Quote => MdBlockKind::Quote,
    };
    MdBlock { kind, lines: range(&b.lines), range: range(&b.range) }
}

fn inline(i: &md::Inline) -> MdInline {
    use md::InlineKind as K;
    let kind = match &i.kind {
        K::Strong => MdInlineKind::Strong,
        K::Emphasis => MdInlineKind::Emphasis,
        K::Strike => MdInlineKind::Strike,
        K::Highlight => MdInlineKind::Highlight,
        K::Code => MdInlineKind::Code,
        K::Math => MdInlineKind::Math,
        K::Comment => MdInlineKind::Comment,
        K::WikiLink { target, heading, embed } => {
            MdInlineKind::WikiLink { target: target.clone(), heading: heading.clone(), embed: *embed }
        }
        K::Link { url } => MdInlineKind::Link { url: url.clone() },
        K::Image { url } => MdInlineKind::Image { url: url.clone() },
        K::Autolink { url } => MdInlineKind::Autolink { url: url.clone() },
        K::Url { url } => MdInlineKind::Url { url: url.clone() },
        K::Tag => MdInlineKind::Tag,
        K::FootnoteRef => MdInlineKind::FootnoteRef,
        K::InlineFootnote => MdInlineKind::InlineFootnote,
        K::Escape => MdInlineKind::Escape,
        K::BlockId => MdInlineKind::BlockId,
        K::Html => MdInlineKind::Html,
    };
    MdInline { kind, range: range(&i.range), content: range(&i.content), marks: ranges(&i.marks) }
}
