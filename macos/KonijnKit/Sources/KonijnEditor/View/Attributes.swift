// The editor's own text attributes. The styler sets them on the text
// storage from the parsed document; the layout manager reads them to hide
// marks, draw replacements and decorations, and size lines.

public import KonijnPlatform
import UniformTypeIdentifiers

extension NSAttributedString.Key {
    /// `true`: the characters get no glyphs (hidden Markdown marks).
    static let konijnHidden = NSAttributedString.Key("KonijnHidden")
    /// A `Replacement`: the run's first character becomes a control glyph of
    /// the replacement's width that draws it; the rest get no glyphs.
    static let konijnReplace = NSAttributedString.Key("KonijnReplace")
    /// A `LineDecor` on a whole line (with its newline): its vertical
    /// geometry and what is drawn around its text.
    static let konijnLine = NSAttributedString.Key("KonijnLine")
    /// A `BlockDecor` shared by the lines of one boxed block (code, callout,
    /// table): the background drawn behind them.
    static let konijnBlock = NSAttributedString.Key("KonijnBlock")
    /// An `NSColor`: a rounded background behind the run (inline code, tags).
    static let konijnPill = NSAttributedString.Key("KonijnPill")
    /// A `LinkTarget` on a link's visible text.
    static let konijnLink = NSAttributedString.Key("KonijnLink")
    /// `true`: the run belongs to a revealed element whose marks show.
    static let konijnRevealed = NSAttributedString.Key("KonijnRevealed")
}

/// What a replaced run shows instead of its text. Identity matters: two
/// adjacent replacements must not merge into one attribute run, so this is
/// a class with reference equality.
public final class Replacement: NSObject, @unchecked Sendable {
    public enum Content {
        /// Drawn text, e.g. "21 Nov", a superscript "²", rendered TeX.
        case text(NSAttributedString)
        /// Only space (a table column stop, a property key column).
        case space
        /// A callout header's icon and default title.
        case calloutHeader(icon: NSAttributedString, title: NSAttributedString?)
        /// Property values as accent pills or plain text.
        case pills([NSAttributedString], pill: NSColor?)
        /// A `true`/`false` property: a checkbox.
        case checkbox(checked: Bool)
    }

    public let content: Content
    public let width: CGFloat
    /// Empty space before the drawn content (a property value's column).
    public var leading: CGFloat = 0
    /// A click puts the caret here (properties, rendered math).
    public var clickTarget: Int?
    /// A `true`/`false` property value's range: a click flips it.
    public var toggles: Range<Int>?

    public init(_ content: Content, width: CGFloat) {
        self.content = content
        self.width = width
    }

    /// A drawn text replacement sized to its text.
    public static func text(_ s: NSAttributedString) -> Replacement {
        Replacement(.text(s), width: ceil(s.size().width))
    }
}

/// A link's destination, for clicks.
public final class LinkTarget: NSObject, @unchecked Sendable {
    public enum Kind: Equatable, Sendable {
        case note(String)
        case url(String)
    }

    public let kind: Kind
    /// The whole element's range (for ⌘-click on revealed links).
    public let range: Range<Int>

    public init(_ kind: Kind, range: Range<Int>) {
        self.kind = kind
        self.range = range
    }
}

/// A line's vertical geometry and decorations.
public final class LineDecor: NSObject, @unchecked Sendable {
    public enum Gutter: Equatable {
        case none
        case bullet
        case ordered(String)
        /// A checkbox; `box` is the offset of its `[`.
        case task(checked: Bool, box: Int)
    }

    public enum Rule: Equatable {
        case none
        /// A thematic break: a line at mid-height.
        case hr
        /// The closing frontmatter fence: a separator at `y`.
        case separator(y: CGFloat)
    }

    /// The line's text height (the paragraph's line height).
    public var lineHeight: CGFloat
    /// Space above the line's first row and below its last.
    public var spaceBefore: CGFloat = 0
    public var spaceAfter: CGFloat = 0
    /// How much of `spaceBefore` / `spaceAfter` lies inside the line's block
    /// box (a callout header's top padding, a table row's cell padding).
    public var boxTop: CGFloat = 0
    public var boxBottom: CGFloat = 0
    /// Forced height of the whole line (hidden fences 8, frontmatter fences);
    /// 0 hides the line.
    public var fixedHeight: CGFloat?
    /// Extra height below the text (images).
    public var extraBelow: CGFloat = 0

    // Decorations
    public var gutter: Gutter = .none
    /// x of the gutter glyph's slot (the item's level × indent).
    public var gutterX: CGFloat = 0
    public var gutterColor: NSColor?
    /// x positions of the list indent guides.
    public var guides: [CGFloat] = []
    /// Number of quote bars.
    public var quoteBars = 0
    /// Where the quote bars start (a quote under a list item: its text's x).
    public var quoteX: CGFloat = 0
    public var rule: Rule = .none
    /// The language label of a hidden opening code fence.
    public var fenceLabel: String?
    /// A foldable callout header: whether it is folded, and its offset.
    public var chevron: (folded: Bool, header: Int)?
    /// A list item's line start (its bullet is a block's handle), or a
    /// heading's (`headingFold`: it folds its section), and whether what is
    /// under it is folded away.
    public var itemStart: Int?
    public var itemFolded = false
    public var headingFold = false
    /// Marks shown hanging in the margin (a heading's `#`s, a list marker as
    /// written while the caret is in it), right-aligned to `hangRight`, on
    /// the line's baseline.
    public var hang: String?
    public var hangRight: CGFloat = 0
    /// The hanging marks' font (nil: the line's).
    public var hangFont: NSFont?
    public var chevronColor: NSColor?
    /// An embedded image below the text.
    public var image: URL?
    public var imageSize: CGSize = .zero
    /// A gallery's images below the text (nil: a file that isn't an image
    /// or isn't there), each in its frame of the mosaic.
    public var gallery: [(url: URL?, frame: CGRect)] = []
    /// An embedded file (not an image) below the text, drawn as a card.
    public var file: FileCard?
    /// A click on the line puts the caret here (HR, images, rendered blocks).
    public var clickTarget: Int?

    public init(lineHeight: CGFloat) {
        self.lineHeight = lineHeight
    }

    public var isHidden: Bool { fixedHeight == 0 }
}

/// The background of a boxed block, shared by all its lines.
public final class BlockDecor: NSObject, @unchecked Sendable {
    public enum Kind {
        case code
        case callout(color: NSColor, depth: Int)
        case table(columns: [CGFloat], header: Bool)
    }

    public var kind: Kind
    /// The block's characters (set for tables, which scroll as one).
    public var range = NSRange(location: 0, length: 0)
    /// How far right it starts: a construct under a list item is drawn
    /// under the item's text.
    public var inset: CGFloat = 0
    public init(_ kind: Kind) {
        self.kind = kind
    }
}
/// A file embedded on a line of its own (`![[report.pdf]]`), shown as a
/// card: its icon, name, kind and size. A click opens it.
public struct FileCard: Sendable {
    public var url: URL
    public var link: LinkTarget.Kind
    public var name: String
    public var detail: String
    public static let height: CGFloat = 52

    public init(url: URL, link: LinkTarget.Kind) {
        self.url = url
        self.link = link
        name = url.lastPathComponent
        var parts: [String] = []
        if let kind = UTType(filenameExtension: url.pathExtension)?.localizedDescription { parts.append(kind.capitalizedFirst) }
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
        }
        detail = parts.joined(separator: " · ")
    }

    /// The card's width in a column `available` wide.
    public static func width(in available: CGFloat) -> CGFloat { min(available, 380) }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
