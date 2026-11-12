import AppKit

extension NSRange {
    var max: Int { location + length }
    func shifted(_ d: Int) -> NSRange { NSRange(location: location + d, length: length) }
    func contains(index: Int) -> Bool { index >= location && index < location + length }
    /// Inclusive touch test used for "cursor reveals markup" semantics.
    func touches(_ other: NSRange) -> Bool {
        other.location <= max && other.max >= location
    }
    static let zero = NSRange(location: 0, length: 0)
}

// MARK: - Render data

enum ConcealAction: Equatable {
    /// Characters are not drawn and take no space.
    case hide
    /// First character becomes a fixed-width space, the rest are hidden.
    case space(CGFloat)
}

struct Conceal {
    var range: NSRange
    var action: ConcealAction
    /// Range that reveals the markup when the selection touches it. `nil` means never revealed in Live Preview.
    var reveal: NSRange?
    /// Reveal only when the caret is strictly inside `reveal`.
    var strict: Bool = false
    /// Hidden only in Reading view (comments, block ids).
    var readingOnly: Bool = false

    mutating func shift(_ d: Int) {
        range.location += d
        if reveal != nil { reveal!.location += d }
    }
}

enum WidgetKind {
    case bullet(level: Int)
    case checkbox(state: unichar)
    case calloutHeader(type: String, title: String?)
    case horizontalRule
    case propertiesHeader
    case embed(EmbedInfo)
    case codeHeader(language: String, block: NSRange)
    case math(NSAttributedString)
}

struct Widget {
    var kind: WidgetKind
    /// Character range the widget is anchored to (its concealed source).
    var range: NSRange
    var reveal: NSRange?
    var strict: Bool = false

    mutating func shift(_ d: Int) {
        range.location += d
        if reveal != nil { reveal!.location += d }
        switch kind {
        case .embed(var e):
            e.range.location += d
            kind = .embed(e)
        case .codeHeader(let lang, let block):
            kind = .codeHeader(language: lang, block: block.shifted(d))
        default: break
        }
    }
}

enum LinkTarget: Equatable {
    case wiki(String)          // target incl. optional #heading / #^block
    case url(String)
    case tag(String)
    case footnote(String)
}

struct ActiveLink {
    var range: NSRange
    var target: LinkTarget
    mutating func shift(_ d: Int) { range.location += d }
}

struct EmbedInfo {
    var target: String
    var param: String?
    var isWiki: Bool
    var range: NSRange
}

struct ListInfo {
    var indentRange: NSRange
    var indentColumns: Int
    var level: Int
    var markerRange: NSRange
    var ordered: Bool
    var number: Int
    var delimiter: unichar
    var bullet: unichar
    var task: unichar?
    var taskRange: NSRange?
    var contentStart: Int

    mutating func shift(_ d: Int) {
        indentRange.location += d
        markerRange.location += d
        if taskRange != nil { taskRange!.location += d }
        contentStart += d
    }
}

struct CalloutInfo {
    var type: String
    var fold: unichar?
    var markerRange: NSRange
    var titleRange: NSRange
    var depth: Int

    mutating func shift(_ d: Int) {
        markerRange.location += d
        titleRange.location += d
    }
}

enum TableRowKind { case header, delimiter, body }

struct NestedCallout {
    var info: CalloutInfo
    var first: Int
    var last: Int
    var x: CGFloat = 0

    mutating func shift(_ d: Int) { info.shift(d) }
}

struct TableRow {
    var lineIndex: Int
    var kind: TableRowKind
    var pipes: [Int]
    var cells: [NSRange]

    mutating func shift(_ d: Int) {
        pipes = pipes.map { $0 + d }
        cells = cells.map { $0.shifted(d) }
    }
}

struct TableInfo {
    var alignments: [NSTextAlignment]
    var rows: [TableRow]
    var columnWidths: [CGFloat] = []

    mutating func shift(_ d: Int) {
        for i in rows.indices { rows[i].shift(d) }
    }
}

// MARK: - Lines and blocks

final class MDLine {
    var range: NSRange
    var fullRange: NSRange
    var quoteDepth = 0
    var quotePrefix = NSRange.zero
    var content: NSRange
    var list: ListInfo?
    var headingLevel = 0
    var headingMarker: NSRange?
    var isFence = false
    var embed: EmbedInfo?
    var callout: CalloutInfo?

    // Layout hints (selection dependent ones carry a reveal range).
    var concealedHeight: CGFloat?
    var concealReveal: NSRange?
    var padTop: CGFloat = 0
    var padBottom: CGFloat = 0
    var readingHidden = false

    init(range: NSRange, fullRange: NSRange) {
        self.range = range
        self.fullRange = fullRange
        self.content = range
    }

    func shift(_ d: Int) {
        range.location += d
        fullRange.location += d
        quotePrefix.location += d
        content.location += d
        list?.shift(d)
        if headingMarker != nil { headingMarker!.location += d }
        if embed != nil { embed!.range.location += d }
        callout?.shift(d)
        if concealReveal != nil { concealReveal!.location += d }
    }
}

enum BlockKind: Equatable {
    case blank
    case paragraph
    case heading(Int)
    case setextHeading(Int)
    case frontmatter
    case code(String)
    case math
    case comment
    case quote
    case callout
    case list
    case table
    case horizontalRule
    case footnote
}

struct HeadingInfo {
    var level: Int
    var text: String
    var lineRange: NSRange   // full line range of the heading
}

final class MDBlock {
    var kind: BlockKind
    var range: NSRange
    var lines: [MDLine]
    var callout: CalloutInfo?
    var nested: [NestedCallout] = []
    var table: TableInfo?
    var codeClosed = true

    // Render data produced by the styler.
    var conceals: [Conceal] = []
    var widgets: [Widget] = []
    var links: [ActiveLink] = []
    var heading: HeadingInfo?
    var styled = false

    init(kind: BlockKind, lines: [MDLine]) {
        self.kind = kind
        self.lines = lines
        let first = lines.first!.fullRange.location
        let last = lines.last!.fullRange.max
        self.range = NSRange(location: first, length: last - first)
    }

    func shift(_ d: Int) {
        guard d != 0 else { return }
        range.location += d
        for l in lines { l.shift(d) }
        callout?.shift(d)
        for i in nested.indices { nested[i].shift(d) }
        table?.shift(d)
        for i in conceals.indices { conceals[i].shift(d) }
        for i in widgets.indices { widgets[i].shift(d) }
        for i in links.indices { links[i].shift(d) }
        if heading != nil { heading!.lineRange.location += d }
    }

    func line(containing index: Int) -> MDLine? {
        var lo = 0, hi = lines.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let l = lines[mid]
            if index < l.fullRange.location { hi = mid - 1 }
            else if index >= l.fullRange.max { lo = mid + 1 }
            else { return l }
        }
        if let last = lines.last, index == last.fullRange.max { return last }
        return nil
    }

    func lineIndex(containing index: Int) -> Int? {
        var lo = 0, hi = lines.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let l = lines[mid]
            if index < l.fullRange.location { hi = mid - 1 }
            else if index >= l.fullRange.max { lo = mid + 1 }
            else { return mid }
        }
        return nil
    }

    func conceal(at index: Int) -> Conceal? {
        // conceals are sorted by location and non-overlapping
        var lo = 0, hi = conceals.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let c = conceals[mid]
            if index < c.range.location { hi = mid - 1 }
            else if index >= c.range.max { lo = mid + 1 }
            else { return c }
        }
        return nil
    }

    var isRevealScopeBlock: Bool {
        switch kind {
        case .code, .math, .table, .frontmatter, .callout, .setextHeading: return true
        default: return false
        }
    }
}

/// The parsed document: a contiguous array of blocks that covers the whole text.
final class MarkdownModel {
    var blocks: [MDBlock] = []

    func blockIndex(containing index: Int) -> Int? {
        guard !blocks.isEmpty else { return nil }
        var lo = 0, hi = blocks.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let b = blocks[mid]
            if index < b.range.location { hi = mid - 1 }
            else if index >= b.range.max { lo = mid + 1 }
            else { return mid }
        }
        if index >= (blocks.last?.range.max ?? 0) { return blocks.count - 1 }
        return nil
    }

    func block(containing index: Int) -> MDBlock? {
        blockIndex(containing: index).map { blocks[$0] }
    }

    func line(containing index: Int) -> MDLine? {
        block(containing: index)?.line(containing: index)
    }

    func blocks(intersecting range: NSRange) -> ArraySlice<MDBlock> {
        guard let first = blockIndex(containing: range.location) else { return [] }
        var last = first
        while last + 1 < blocks.count && blocks[last + 1].range.location < range.max { last += 1 }
        return blocks[first...last]
    }

    var headings: [HeadingInfo] { blocks.compactMap { $0.heading } }

    /// Heading section ranges used for folding: from the end of the heading line to the next heading of same or higher level.
    func headingFoldRange(forHeadingAt lineStart: Int, textLength: Int) -> NSRange? {
        guard let idx = blockIndex(containing: lineStart), let h = blocks[idx].heading else { return nil }
        var end = textLength
        for j in (idx + 1)..<blocks.count {
            if let h2 = blocks[j].heading, h2.level <= h.level { end = blocks[j].range.location; break }
        }
        let start = h.lineRange.max
        // keep a trailing blank line visible so folded sections stay separated
        guard end > start else { return nil }
        return NSRange(location: start, length: end - start)
    }
}
