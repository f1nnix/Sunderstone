// A note's contents: its headings, in order, as the inspector's Contents
// tab lists them (Mac PaneInspector.swift, iOS PanesView.swift). Made from
// the editor's parsed text as it is now, so the list follows typing.
//
// Only headings at the left edge count: not in a quote or a callout, not
// in code, math, a comment or the front matter (the parser makes none
// there). A heading's title is its text as Live Preview shows it: the
// syntax of links, emphasis and code left out, a block id and comments
// dropped.

public import Foundation
public import KonijnMarkdown

public struct NoteHeading: Sendable, Equatable {
    /// The heading's line (0-based).
    public var line: Int
    /// 1 to 6.
    public var level: Int
    /// What it reads.
    public var title: String

    public init(line: Int, level: Int, title: String) {
        self.line = line
        self.level = level
        self.title = title
    }
}

public enum NoteContents {
    /// The headings of `doc` (parsed from `text`), in order.
    public static func headings(_ doc: Document, text: NSString) -> [NoteHeading] {
        var out: [NoteHeading] = []
        for (i, l) in doc.lines.enumerated() {
            guard case let .heading(level, _, _) = l.kind, l.quote == nil else { continue }
            out.append(NoteHeading(line: i, level: level, title: title(l, text: text)))
        }
        return out
    }

    /// The heading's text without its syntax.
    static func title(_ l: Line, text: NSString) -> String {
        let r = l.content
        guard !r.isEmpty, r.upperBound <= text.length else { return "" }
        // Units left out: marks, and whole elements that don't read.
        var drop = IndexSet()
        for inline in l.inlines where inline.range.overlaps(r) {
            switch inline.kind {
            case .comment, .blockId:
                drop.insert(integersIn: inline.range)
            default:
                for m in inline.marks { drop.insert(integersIn: m) }
            }
        }
        var units: [unichar] = []
        units.reserveCapacity(r.count)
        for i in r where !drop.contains(i) { units.append(text.character(at: i)) }
        let s = String(utf16CodeUnits: units, count: units.count)
        return s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
