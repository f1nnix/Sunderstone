//! Syntax model produced by [`parse`](crate::parse) (Swift `Model.swift`).
//!
//! The model is line-oriented because the editor renders one buffer line at
//! a time. Every range is a **UTF-16 code-unit range into the full document
//! text** (not into the line), so ranges map 1:1 to `NSRange` / `NSString`
//! offsets and can be compared with editor selections directly.
//!
//! Conventions shared by all ranges:
//! * `Line::range` never includes the trailing `\n` (it does include the
//!   `\r` of a `\r\n` line ending; every other range stops before that `\r`).
//! * "Marks" are the syntax characters that Live Preview hides when the
//!   caret is away (`**`, `[[`, `](url)`, …). "Content" is what stays visible.
//! * Empty ranges are allowed and are positioned where a caret would go.
//! * No range ever splits a surrogate pair.

use std::ops::Range;

/// A parsed note.
#[derive(Clone, Debug, Default, PartialEq, Eq, Hash)]
pub struct Document {
    /// One entry per buffer line. A document that ends with `\n` has a final
    /// empty line; the empty document has exactly one empty line.
    pub lines: Vec<Line>,
    /// Multi-line constructs. `Line::block` indexes into this vector.
    pub blocks: Vec<Block>,
}

/// One buffer line.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Line {
    /// UTF-16 range of the line without its trailing newline.
    pub range: Range<usize>,
    /// What the line is.
    pub kind: LineKind,
    /// `>` prefix of blockquote / callout lines.
    pub quote: Option<QuotePrefix>,
    /// List marker; present only when `kind == LineKind::ListItem`.
    pub list: Option<ListMarker>,
    /// Range holding the inline content after every prefix and marker
    /// (quote, list marker, task box, heading `#`s, footnote label, …).
    /// For headings it also excludes an optional closing `#` sequence.
    /// For lines without inline content (fences, code, HR, table delimiter)
    /// it is the empty range at the end of the line.
    pub content: Range<usize>,
    /// Inline elements, sorted by `range.start` (outer first on ties).
    /// Elements may nest (e.g. emphasis inside a link text, strong inside
    /// emphasis). For table rows this covers the inline content of every
    /// cell.
    pub inlines: Vec<Inline>,
    /// Index into `Document::blocks` when the line is part of a multi-line
    /// construct (code, math, comment, frontmatter, table, callout,
    /// blockquote).
    pub block: Option<usize>,
    /// Visual indentation for lines that continue a list item (indented
    /// paragraph text below an item). `0` for everything else. The value is
    /// the nesting level the text belongs to, starting at 1 for text under a
    /// top-level item.
    pub indent_level: usize,
}

impl Line {
    /// A line with only a range, kind and content (no prefixes, inlines or
    /// block).
    pub fn new(range: Range<usize>, kind: LineKind, content: Range<usize>) -> Self {
        Line { range, kind, quote: None, list: None, content, inlines: Vec::new(), block: None, indent_level: 0 }
    }
}

/// What a line is.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum LineKind {
    /// Only whitespace (after any quote prefix).
    Blank,
    /// Plain text (also the continuation text of list items).
    Paragraph,
    /// ATX heading. `marker` covers the leading `#`s **and** the following
    /// spaces. `closing` covers an optional closing sequence with the spaces
    /// before it (`Title ##` → `" ##"`).
    Heading { level: usize, marker: Range<usize>, closing: Option<Range<usize>> },
    /// See `Line::list`.
    ListItem,
    /// Thematic break (`---`, `***`, `___`, three or more).
    Hr,
    /// First line of a callout: `> [!type]± title`.
    /// `callout` is the lowercase type (`note`, `warning`, …).
    /// `marker` covers `[!type]` plus the fold sign and the spaces after it.
    /// `title` is the (possibly empty) custom title.
    CalloutHeader { callout: String, fold: Option<char>, marker: Range<usize>, title: Range<usize> },
    /// An opening or closing ``` / ~~~ fence. `lang` is the first word of
    /// the info string, lowercased (empty if none; empty on closing fences).
    CodeFence { open: bool, lang: String },
    /// A line inside a fenced code block.
    Code,
    /// A `$$` line that opens or closes a display-math block and holds no
    /// TeX itself.
    MathFence,
    /// A line holding display-math TeX. For a single-line block
    /// (`$$ x^2 $$`) `tex` excludes the `$$` delimiters.
    Math { tex: Range<usize> },
    /// A `%%` line that opens or closes a block comment.
    CommentFence,
    /// A line inside a block comment.
    Comment,
    /// `---` that opens or closes YAML frontmatter (first line of the file).
    FrontmatterFence,
    /// A YAML line inside frontmatter.
    /// `key: value` → key and value (value `None` when empty).
    /// `  - item`   → item (a list value continuing the previous key).
    Frontmatter { key: Option<Range<usize>>, value: Option<Range<usize>>, item: Option<Range<usize>> },
    /// A GFM table row. `cells` are the trimmed cell contents (an empty cell
    /// is an empty range placed one unit after its left pipe when the cell
    /// has a space, otherwise right after the pipe). `pipes` are the ranges
    /// of every unescaped `|`, including leading/trailing ones.
    TableRow { header: bool, cells: Vec<Range<usize>>, pipes: Vec<Range<usize>> },
    /// The `|---|:---:|` row under the header.
    TableDelimiter,
    /// A line that consists only of an embed: `![[target|300]]` (wiki) or
    /// `![alt](path)` (markdown). `target` is the file name / path / URL
    /// without the size suffix or `#heading` part. `width`/`height` come
    /// from `|300` or `|300x200`.
    Embed { target: String, width: Option<u32>, height: Option<u32>, wiki: bool },
    /// A line that is only an image link with several paths in its round
    /// brackets, separated by commas: `![alt](a.png, b.png)` (a path with a
    /// comma in angle brackets). The paths as `Embed`'s `target`s.
    Gallery { targets: Vec<String> },
    /// `[^label]: text`. `label` covers `[^label]:` plus the following
    /// spaces.
    FootnoteDef { label: Range<usize> },
}

/// The `>` markers in front of a quote or callout line.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct QuotePrefix {
    /// Number of `>` markers (at most 255).
    pub depth: usize,
    /// The whole prefix including spaces after the last `>`.
    pub range: Range<usize>,
}

/// The marker of a list item.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct ListMarker {
    /// Leading whitespace.
    pub indent: Range<usize>,
    /// Nesting level, 0 for a top-level item (at most 255).
    pub level: usize,
    /// The bullet (`-`, `*`, `+`) or the number with its delimiter (`12.`).
    pub marker: Range<usize>,
    /// The number of an ordered item, `None` for bullets.
    pub ordered: Option<u64>,
    /// `[ ]` / `[x]` task box, if any.
    pub task: Option<TaskBox>,
    /// From the start of the indent to the start of the content (indent,
    /// marker, spaces, task box and the spaces after it).
    pub prefix: Range<usize>,
}

/// The `[ ]` box of a task list item.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct TaskBox {
    /// The box `[x]` (three units, four for a box holding a surrogate pair).
    pub range: Range<usize>,
    /// The character between the brackets (`' '`, `'x'`, `'X'`, `'/'`,
    /// `'-'`, …). Always a single Unicode scalar.
    pub state: char,
}

impl TaskBox {
    /// Anything but a space in the box.
    pub fn is_checked(&self) -> bool {
        self.state != ' '
    }
}

/// A multi-line construct.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Block {
    /// What the block is.
    pub kind: BlockKind,
    /// Line indices (into `Document::lines`).
    pub lines: Range<usize>,
    /// UTF-16 range from the first line's start to the last line's end.
    pub range: Range<usize>,
}

/// What a block is.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum BlockKind {
    /// Fenced code. `closed` is false when the closing fence is missing
    /// (the block then runs to the end of the document).
    Code { lang: String, closed: bool },
    /// Display math (`$$ … $$`). `tex` is the TeX source without delimiters.
    Math { tex: String },
    /// `%% … %%` block comment.
    Comment,
    /// YAML frontmatter at the top of the note, fences included.
    Frontmatter,
    /// Header row, delimiter row and body rows.
    Table { aligns: Vec<Align> },
    /// Header line plus every following `>` line.
    Callout { callout: String, fold: Option<char> },
    /// Consecutive `>` lines that are not a callout.
    Quote,
}

/// Column alignment from a table's delimiter row.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Align {
    /// `---`
    Default,
    /// `:--`
    Left,
    /// `:-:`
    Center,
    /// `--:`
    Right,
}

/// An inline element.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Inline {
    /// What the element is.
    pub kind: InlineKind,
    /// The whole element including syntax.
    pub range: Range<usize>,
    /// The part that stays visible in Live Preview.
    pub content: Range<usize>,
    /// Syntax ranges hidden in Live Preview, in document order.
    pub marks: Vec<Range<usize>>,
}

/// What an inline element is.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum InlineKind {
    /// `**x**` / `__x__`
    Strong,
    /// `*x*` / `_x_`
    Emphasis,
    /// `~~x~~`
    Strike,
    /// `==x==`
    Highlight,
    /// `` `x` `` (marks are the backtick runs plus one stripped space on
    /// each side when both sides have one).
    Code,
    /// `$x$`. `content` is the TeX.
    Math,
    /// `%%x%%`
    Comment,
    /// `[[target#heading|alias]]` or `![[…]]` (embed inside a paragraph).
    /// `target` is the note/file part without `#heading` and alias.
    /// `content` is the alias when present, otherwise everything between
    /// the brackets.
    WikiLink { target: String, heading: Option<String>, embed: bool },
    /// `[text](url "title")`. `content` is the text.
    Link { url: String },
    /// `![alt](url)` inside a paragraph. `content` is the alt text.
    Image { url: String },
    /// `<https://…>` / `<me@example.com>`.
    Autolink { url: String },
    /// A bare `http(s)://` URL (no marks).
    Url { url: String },
    /// `#tag` / `#nested/tag` (no marks; content includes the `#`).
    Tag,
    /// `[^label]`. Content is the label.
    FootnoteRef,
    /// `^[note text]`. Content is the note text.
    InlineFootnote,
    /// `\*`: the mark is the backslash, the content the escaped character.
    Escape,
    /// `^block-id` at the end of a line (no marks; content includes `^`).
    BlockId,
    /// An inline HTML tag such as `<br>` or `<kbd>` (no marks).
    Html,
}
