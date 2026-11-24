// The editor's text as the editing commands see it: the note text, its
// parsed document and the selection. Everything here is plain values, so
// the commands are pure functions that tests can call without a window.
//
// Offsets are UTF-16 code units (NSString / NSRange), like the parser's.

public import Foundation
public import KonijnMarkdown

/// `anchor` stays put when extending; `head` is the caret.
public struct Selection: Equatable, Sendable, CustomStringConvertible {
    public var anchor: Int
    public var head: Int

    public init(_ anchor: Int, _ head: Int) {
        self.anchor = anchor
        self.head = head
    }

    public static func caret(_ at: Int) -> Selection { Selection(at, at) }

    public var range: Range<Int> { min(anchor, head)..<max(anchor, head) }
    public var isEmpty: Bool { anchor == head }
    /// The head is before the anchor.
    public var reversed: Bool { head < anchor }

    public var description: String { isEmpty ? "|\(head)" : "\(anchor)→\(head)" }
}

/// How an edit groups in undo: consecutive typing (or deleting) merges.
public enum EditKind: Sendable, Equatable {
    case typing, deleting, other
}

/// One replacement, in pre-edit coordinates.
public struct TextEdit: Equatable, Sendable {
    public var range: Range<Int>
    public var text: String

    public init(_ range: Range<Int>, _ text: String) {
        self.range = range
        self.text = text
    }
}

/// What a command does: change the text (edits are non-overlapping, in
/// pre-edit coordinates; `selection` is in post-edit coordinates), or only
/// move the selection.
public enum EditPlan: Equatable, Sendable {
    case edit([TextEdit], selection: Selection, kind: EditKind)
    case select(Selection)
    /// Nothing to do (the key is consumed).
    case none
}

/// Settings and state the commands depend on.
public struct EditOptions: Sendable {
    public var autoPair = true
    /// What one level of indentation inserts: "\t", "  " or "    ".
    public var indentUnit = "\t"
    /// Live Preview (tables are edited cell by cell) vs Reading.
    public var editing = true
    /// For completing tasks.
    public var today: Date = Date()
    /// Line starts of the folded items (Return at a folded item's end adds
    /// a sibling after what is under it).
    public var folded: Set<Int> = []
    /// Line start of the item the editor focuses on, if any (Return at its
    /// end adds a first child: its siblings aren't shown).
    public var focusRoot: Int?
    /// An outline note (a day's page, a new note, a note of list items):
    /// every new line goes into a block (see `Outline.swift`).
    public var outline = false

    public init(autoPair: Bool = true, indentUnit: String = "\t", editing: Bool = true, today: Date = Date(),
                folded: Set<Int> = [], focusRoot: Int? = nil, outline: Bool = false) {
        self.outline = outline
        self.autoPair = autoPair
        self.indentUnit = indentUnit
        self.editing = editing
        self.today = today
        self.folded = folded
        self.focusRoot = focusRoot
    }
}

public struct TextModel: @unchecked Sendable {
    public let text: NSString
    public let doc: Document
    public var selection: Selection

    public init(_ text: String, selection: Selection = .caret(0)) {
        let ns = text as NSString
        self.init(text: ns, doc: Markdown.parse(ns), selection: selection)
    }

    public init(text: NSString, doc: Document, selection: Selection) {
        self.text = text
        self.doc = doc
        self.selection = selection
    }

    public var length: Int { text.length }

    public var string: String { text as String }

    public func slice(_ r: Range<Int>) -> String {
        text.substring(with: NSRange(location: r.lowerBound, length: r.count))
    }

    // MARK: Lines

    /// The line holding `offset` (a line's end, before its "\n", belongs to it).
    public func lineOf(_ offset: Int) -> Int {
        let lines = doc.lines
        var lo = 0, hi = lines.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if lines[mid].range.lowerBound <= offset { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    public func line(_ ix: Int) -> Line {
        doc.lines[min(max(ix, 0), doc.lines.count - 1)]
    }

    public func lineRange(_ ix: Int) -> Range<Int> { line(ix).range }

    public func lineText(_ ix: Int) -> String { slice(lineRange(ix)) }

    public var lineCount: Int { doc.lines.count }

    // MARK: Characters

    public func char(at offset: Int) -> unichar? {
        offset >= 0 && offset < text.length ? text.character(at: offset) : nil
    }

    /// The Unicode scalar before `offset` (whole surrogate pairs).
    public func scalarBefore(_ offset: Int) -> Unicode.Scalar? {
        guard offset > 0, offset <= text.length else { return nil }
        let r = text.rangeOfComposedCharacterSequence(at: offset - 1)
        let s = text.substring(with: r)
        return s.unicodeScalars.last
    }

    /// The Unicode scalar after `offset`.
    public func scalarAfter(_ offset: Int) -> Unicode.Scalar? {
        guard offset >= 0, offset < text.length else { return nil }
        let r = text.rangeOfComposedCharacterSequence(at: offset)
        return text.substring(with: r).unicodeScalars.first
    }

    /// The previous extended grapheme cluster boundary.
    public func previousBoundary(_ offset: Int) -> Int {
        guard offset > 0 else { return 0 }
        return text.rangeOfComposedCharacterSequence(at: offset - 1).location
    }

    /// The next extended grapheme cluster boundary.
    public func nextBoundary(_ offset: Int) -> Int {
        guard offset < text.length else { return text.length }
        let r = text.rangeOfComposedCharacterSequence(at: offset)
        return r.location + r.length
    }

    /// The nearest boundary at or before `offset` (never inside a surrogate
    /// pair or cluster).
    public func clamp(_ offset: Int) -> Int {
        let o = min(max(offset, 0), text.length)
        guard o > 0, o < text.length else { return o }
        return text.rangeOfComposedCharacterSequence(at: o).location
    }

    // MARK: Words

    /// Word ranges (UAX #29 words, i.e. segments with letters or digits) in `r`.
    func words(in r: Range<Int>) -> [Range<Int>] {
        var out: [Range<Int>] = []
        text.enumerateSubstrings(in: NSRange(location: r.lowerBound, length: r.count), options: [.byWords, .substringNotRequired]) { _, range, _, _ in
            out.append(range.location..<(range.location + range.length))
        }
        return out
    }

    /// The start of the last word before `offset`. Crossing the start of
    /// the line stops there; from exactly the line start it goes to the
    /// previous line's last word.
    public func wordLeft(_ offset: Int) -> Int {
        let last = words(in: 0..<offset).last?.lowerBound ?? 0
        let lineStart = lineRange(lineOf(offset)).lowerBound
        return offset > lineStart && last < lineStart ? lineStart : last
    }

    /// The end of the first word after `offset`, stopping at the line end
    /// when the next word is on a later line.
    public func wordRight(_ offset: Int) -> Int {
        let lineEnd = lineRange(lineOf(offset)).upperBound
        guard let next = words(in: offset..<text.length).first else {
            return offset < lineEnd ? lineEnd : text.length
        }
        if next.lowerBound >= lineEnd && offset < lineEnd { return lineEnd }
        return next.upperBound
    }

    // MARK: Selected lines

    /// The lines the selection covers; a last line whose start equals the
    /// selection end is not included.
    public var selectedLines: Range<Int> {
        let sel = selection.range
        let first = lineOf(sel.lowerBound)
        var last = lineOf(sel.upperBound)
        if last > first && lineRange(last).lowerBound == sel.upperBound { last -= 1 }
        return first..<(last + 1)
    }

    /// The selected lines and their text range (without the final "\n").
    var linesBlock: (lines: Range<Int>, range: Range<Int>) {
        let lines = selectedLines
        return (lines, lineRange(lines.lowerBound).lowerBound..<lineRange(lines.upperBound - 1).upperBound)
    }
}

/// Shift an offset through edits given in pre-edit coordinates. An offset
/// inside a replaced range moves to the end of the replacement; insertions
/// exactly at the offset push it right.
public func mapOffset(_ offset: Int, through edits: [TextEdit]) -> Int {
    var delta = 0
    for e in edits {
        let len = e.text.utf16.count
        if e.range.upperBound <= offset {
            delta += len - e.range.count
        } else if e.range.lowerBound < offset {
            delta += e.range.lowerBound + len - offset
        }
    }
    return max(offset + delta, 0)
}

public func mapSelection(_ s: Selection, through edits: [TextEdit]) -> Selection {
    Selection(mapOffset(s.anchor, through: edits), mapOffset(s.head, through: edits))
}

/// Apply non-overlapping edits (pre-edit coordinates) to a string.
public func applying(_ edits: [TextEdit], to text: String) -> String {
    let s = NSMutableString(string: text)
    for e in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
        s.replaceCharacters(in: NSRange(location: e.range.lowerBound, length: e.range.count), with: e.text)
    }
    return s as String
}

func isURL(_ s: String) -> Bool {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return (t.hasPrefix("http://") || t.hasPrefix("https://")) && !t.contains(where: \.isWhitespace)
}

extension String {
    var u16: Int { utf16.count }
}
