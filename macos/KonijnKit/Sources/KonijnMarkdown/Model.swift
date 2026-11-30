// Syntax model produced by `Markdown.parse`.
//
// The model is line-oriented because the editor renders one buffer line at a
// time. Every range is a **UTF-16 code-unit range into the full document
// text** (not into the line), so ranges map 1:1 to `NSRange` / `NSString`
// offsets and can be compared with editor selections directly.
//
// Conventions shared by all ranges:
// * `Line.range` never includes the trailing `\n` (it does include the `\r`
//   of a `\r\n` line ending; every other range stops before that `\r`).
// * "Marks" are the syntax characters that Live Preview hides when the caret
//   is away (`**`, `[[`, `](url)`, …). "Content" is what stays visible.
// * Empty ranges are allowed and are positioned where a caret would go.
// * No range ever splits a surrogate pair.

/// A parsed note.
public struct Document: Sendable, Hashable {
    /// One entry per buffer line. A document that ends with `\n` has a final
    /// empty line; the empty document has exactly one empty line.
    public var lines: [Line]
    /// Multi-line constructs. `Line.block` indexes into this array.
    public var blocks: [Block]

    /// A document from its parts.
    public init(lines: [Line] = [], blocks: [Block] = []) {
        self.lines = lines
        self.blocks = blocks
    }
}

/// One buffer line.
public struct Line: Sendable, Hashable {
    /// UTF-16 range of the line without its trailing newline.
    public var range: Range<Int>
    /// What the line is.
    public var kind: LineKind
    /// `>` prefix of blockquote / callout lines.
    public var quote: QuotePrefix?
    /// List marker; present only when `kind == .listItem`.
    public var list: ListMarker?
    /// Range holding the inline content after every prefix and marker
    /// (quote, list marker, task box, heading `#`s, footnote label, …).
    /// For headings it also excludes an optional closing `#` sequence.
    /// For lines without inline content (fences, code, HR, table delimiter)
    /// it is the empty range at the end of the line.
    public var content: Range<Int>
    /// Inline elements, sorted by `range.lowerBound` (outer first on ties).
    /// Elements may nest (e.g. emphasis inside a link text, strong inside
    /// emphasis). For table rows this covers the inline content of every cell.
    public var inlines: [Inline]
    /// Index into `Document.blocks` when the line is part of a multi-line
    /// construct (code, math, comment, frontmatter, table, callout,
    /// blockquote).
    public var block: Int?
    /// Visual indentation for lines that continue a list item (indented
    /// paragraph text below an item). `0` for everything else. The value is
    /// the nesting level the text belongs to, starting at 1 for text under a
    /// top-level item.
    public var indentLevel: Int

    /// A line from its parts.
    public init(
        range: Range<Int>, kind: LineKind, quote: QuotePrefix? = nil, list: ListMarker? = nil,
        content: Range<Int>, inlines: [Inline] = [], block: Int? = nil, indentLevel: Int = 0
    ) {
        self.range = range
        self.kind = kind
        self.quote = quote
        self.list = list
        self.content = content
        self.inlines = inlines
        self.block = block
        self.indentLevel = indentLevel
    }
}

/// What a line is.
public enum LineKind: Sendable, Hashable {
    /// Only whitespace (after any quote prefix).
    case blank
    /// Plain text (also the continuation text of list items).
    case paragraph
    /// ATX heading. `marker` covers the leading `#`s **and** the following
    /// spaces. `closing` covers an optional closing sequence with the spaces
    /// before it (`Title ##` → `" ##"`).
    case heading(level: Int, marker: Range<Int>, closing: Range<Int>?)
    /// See `Line.list`.
    case listItem
    /// Thematic break (`---`, `***`, `___`, three or more).
    case hr
    /// First line of a callout: `> [!type]± title`.
    /// `callout` is the lowercase type (`note`, `warning`, …).
    /// `marker` covers `[!type]` plus the fold sign and the spaces after it.
    /// `title` is the (possibly empty) custom title.
    case calloutHeader(callout: String, fold: Character?, marker: Range<Int>, title: Range<Int>)
    /// An opening or closing ``` / ~~~ fence. `lang` is the first word of
    /// the info string, lowercased (empty if none; empty on closing fences).
    case codeFence(open: Bool, lang: String)
    /// A line inside a fenced code block.
    case code
    /// A `$$` line that opens or closes a display-math block and holds no
    /// TeX itself.
    case mathFence
    /// A line holding display-math TeX. For a single-line block
    /// (`$$ x^2 $$`) `tex` excludes the `$$` delimiters.
    case math(tex: Range<Int>)
    /// A `%%` line that opens or closes a block comment.
    case commentFence
    /// A line inside a block comment.
    case comment
    /// `---` that opens or closes YAML frontmatter (first line of the file).
    case frontmatterFence
    /// A YAML line inside frontmatter.
    /// `key: value` → key and value (value `nil` when empty).
    /// `  - item`   → item (a list value continuing the previous key).
    case frontmatter(key: Range<Int>?, value: Range<Int>?, item: Range<Int>?)
    /// A GFM table row. `cells` are the trimmed cell contents (an empty cell
    /// is an empty range placed one unit after its left pipe when the cell
    /// has a space, otherwise right after the pipe). `pipes` are the ranges
    /// of every unescaped `|`, including leading/trailing ones.
    case tableRow(header: Bool, cells: [Range<Int>], pipes: [Range<Int>])
    /// The `|---|:---:|` row under the header.
    case tableDelimiter
    /// A line that consists only of an embed: `![[target|300]]` (wiki) or
    /// `![alt](path)` (markdown). `target` is the file name / path / URL
    /// without the size suffix or `#heading` part. `width`/`height` come from
    /// `|300` or `|300x200`.
    case embed(target: String, width: Int?, height: Int?, wiki: Bool)
    /// A line that is only an image link with several paths in its round
    /// brackets: `![alt](a.png, b.png)`. The paths, as `embed`'s targets.
    case gallery(targets: [String])
    /// `[^label]: text`. `label` covers `[^label]:` plus the following
    /// spaces.
    case footnoteDef(label: Range<Int>)
}

/// The `>` markers in front of a quote or callout line.
public struct QuotePrefix: Sendable, Hashable {
    /// Number of `>` markers.
    public var depth: Int
    /// The whole prefix including spaces after the last `>`.
    public var range: Range<Int>

    /// A prefix from its parts.
    public init(depth: Int, range: Range<Int>) {
        self.depth = depth
        self.range = range
    }
}

/// The marker of a list item.
public struct ListMarker: Sendable, Hashable {
    /// Leading whitespace.
    public var indent: Range<Int>
    /// Nesting level, 0 for a top-level item.
    public var level: Int
    /// The bullet (`-`, `*`, `+`) or the number with its delimiter (`12.`).
    public var marker: Range<Int>
    /// The number of an ordered item, `nil` for bullets.
    public var ordered: UInt64?
    /// `[ ]` / `[x]` task box, if any.
    public var task: TaskBox?
    /// From the start of the indent to the start of the content (indent,
    /// marker, spaces, task box and the spaces after it).
    public var prefix: Range<Int>

    /// A marker from its parts.
    public init(indent: Range<Int>, level: Int, marker: Range<Int>, ordered: UInt64?, task: TaskBox?, prefix: Range<Int>) {
        self.indent = indent
        self.level = level
        self.marker = marker
        self.ordered = ordered
        self.task = task
        self.prefix = prefix
    }
}

/// The `[ ]` box of a task list item.
public struct TaskBox: Sendable, Hashable {
    /// The box `[x]` (three units, four for a box holding a surrogate pair).
    public var range: Range<Int>
    /// The character between the brackets (`" "`, `"x"`, `"X"`, `"/"`, `"-"`,
    /// …). Always a single Unicode scalar.
    public var state: Character

    /// A box from its parts.
    public init(range: Range<Int>, state: Character) {
        self.range = range
        self.state = state
    }

    /// Anything but a space in the box.
    public var isChecked: Bool { state != " " }
}

/// A multi-line construct.
public struct Block: Sendable, Hashable {
    /// What the block is.
    public var kind: BlockKind
    /// Line indices (into `Document.lines`).
    public var lines: Range<Int>
    /// UTF-16 range from the first line's start to the last line's end.
    public var range: Range<Int>

    /// A block from its parts.
    public init(kind: BlockKind, lines: Range<Int>, range: Range<Int>) {
        self.kind = kind
        self.lines = lines
        self.range = range
    }
}

/// What a block is.
public enum BlockKind: Sendable, Hashable {
    /// Fenced code. `closed` is false when the closing fence is missing
    /// (the block then runs to the end of the document).
    case code(lang: String, closed: Bool)
    /// Display math (`$$ … $$`). `tex` is the TeX source without delimiters.
    case math(tex: String)
    /// `%% … %%` block comment.
    case comment
    /// YAML frontmatter at the top of the note, fences included.
    case frontmatter
    /// Header row, delimiter row and body rows.
    case table(aligns: [Align])
    /// Header line plus every following `>` line.
    case callout(callout: String, fold: Character?)
    /// Consecutive `>` lines that are not a callout.
    case quote
}

/// Column alignment from a table's delimiter row.
public enum Align: Sendable, Hashable {
    /// `---`
    case `default`
    /// `:--`
    case left
    /// `:-:`
    case center
    /// `--:`
    case right
}

/// An inline element.
public struct Inline: Sendable, Hashable {
    /// What the element is.
    public var kind: InlineKind
    /// The whole element including syntax.
    public var range: Range<Int>
    /// The part that stays visible in Live Preview.
    public var content: Range<Int>
    /// Syntax ranges hidden in Live Preview, in document order.
    public var marks: [Range<Int>]

    /// An inline from its parts.
    public init(kind: InlineKind, range: Range<Int>, content: Range<Int>, marks: [Range<Int>]) {
        self.kind = kind
        self.range = range
        self.content = content
        self.marks = marks
    }
}

/// What an inline element is.
public enum InlineKind: Sendable, Hashable {
    /// `**x**` / `__x__`
    case strong
    /// `*x*` / `_x_`
    case emphasis
    /// `~~x~~`
    case strike
    /// `==x==`
    case highlight
    /// `` `x` `` (marks are the backtick runs plus one stripped space on
    /// each side when both sides have one).
    case code
    /// `$x$`. `content` is the TeX.
    case math
    /// `%%x%%`
    case comment
    /// `[[target#heading|alias]]` or `![[…]]` (embed inside a paragraph).
    /// `target` is the note/file part without `#heading` and alias.
    /// `content` is the alias when present, otherwise everything between
    /// the brackets.
    case wikiLink(target: String, heading: String?, embed: Bool)
    /// `[text](url "title")`. `content` is the text.
    case link(url: String)
    /// `![alt](url)` inside a paragraph. `content` is the alt text.
    case image(url: String)
    /// `<https://…>` / `<me@example.com>`.
    case autolink(url: String)
    /// A bare `http(s)://` URL (no marks).
    case url(url: String)
    /// `#tag` / `#nested/tag` (no marks; content includes the `#`).
    case tag
    /// `[^label]`. Content is the label.
    case footnoteRef
    /// `^[note text]`. Content is the note text.
    case inlineFootnote
    /// `\*`: the mark is the backslash, the content the escaped character.
    case escape
    /// `^block-id` at the end of a line (no marks; content includes `^`).
    case blockId
    /// An inline HTML tag such as `<br>` or `<kbd>` (no marks).
    case html
}
