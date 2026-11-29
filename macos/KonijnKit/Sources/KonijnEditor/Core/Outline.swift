// Outlines: a note's list items as blocks, Logseq-style, over plain
// Markdown (spec-editor.md "Outliner"; the Rust `konijn_markdown::outline`
// finds them the same way).
//
// A block is a list item: its line, its continuation lines (indented text
// right below it, no blank line between) and its children (deeper items,
// with what is under them). Blank lines inside a list don't end it; a line
// at the left edge that isn't an item does.

public import Foundation
public import KonijnMarkdown

public struct OutlineItem: Sendable, Equatable {
    /// The item's own line.
    public var line: Int
    /// Nesting level, 0 at the top.
    public var level: Int
    /// After the item's own lines (its line and continuation lines).
    public var contentEnd: Int
    /// After its subtree (its last line that isn't blank, plus one).
    public var end: Int
    /// The item it is under (an index into `Outline.items`).
    public var parent: Int?
    /// Which list of the note it is in: siblings share it.
    public var list: Int

    /// Lines under it (its children and what is under them).
    public var childLines: Range<Int> { contentEnd..<max(contentEnd, end) }
}

public struct Outline: Sendable {
    public private(set) var items: [OutlineItem] = []
    /// Per line: the item whose own lines (or loose lines under it) it is.
    private var owners: [Int?]

    public init(doc: Document, text: NSString) {
        owners = Array(repeating: nil, count: doc.lines.count)
        var stack: [Int] = []
        var list = 0
        for (li, l) in doc.lines.enumerated() {
            if l.quote != nil && l.list == nil && l.indentLevel == 0 {
                if !stack.isEmpty { list += 1 }
                stack.removeAll()
                continue
            }
            var attached = false
            if case .listItem = l.kind, let m = l.list {
                while let t = stack.last, items[t].level >= m.level { stack.removeLast() }
                items.append(OutlineItem(line: li, level: m.level, contentEnd: li + 1, end: li + 1, parent: stack.last, list: list))
                stack.append(items.count - 1)
                owners[li] = items.count - 1
                attached = true
            } else if case .blank = l.kind, l.quote == nil {
                // (An empty `>` line of a quote under an item is its.)
                attached = false
            } else if !stack.isEmpty {
                let first = l.range.lowerBound < text.length ? text.character(at: l.range.lowerBound) : 0
                let indented = first == 0x20 || first == 0x09
                if l.indentLevel > 0 {
                    let want = l.indentLevel - 1
                    if let p = stack.lastIndex(where: { items[$0].level <= want }) {
                        stack.removeSubrange((p + 1)...)
                        let j = stack[p]
                        if items[j].contentEnd == li && items[j].end == li { items[j].contentEnd = li + 1 }
                        owners[li] = j
                        attached = true
                    } else {
                        list += 1
                        stack.removeAll()
                    }
                } else if indented, let j = stack.last {
                    owners[li] = j
                    attached = true
                } else {
                    list += 1
                    stack.removeAll()
                }
            }
            if attached {
                for s in stack { items[s].end = li + 1 }
            }
        }
    }

    /// The item whose line or continuation lines `line` is (also loose
    /// lines under it, such as code).
    public func owner(_ line: Int) -> Int? {
        line >= 0 && line < owners.count ? owners[line] : nil
    }

    /// The item at `line` or, on a blank line inside a list, the one above.
    public func atOrAbove(_ line: Int) -> Int? {
        if let i = owner(line) { return i }
        return items.lastIndex { $0.line < line && $0.end > line }
    }

    /// The item starting at `line`.
    public func item(at line: Int) -> Int? {
        items.firstIndex { $0.line == line }
    }

    public func hasChildren(_ i: Int) -> Bool {
        i + 1 < items.count && items[i + 1].parent == i
    }

    public func children(_ i: Int) -> [Int] {
        var out: [Int] = []
        var j = i + 1
        while j < items.count, items[j].line < items[i].end {
            if items[j].parent == i { out.append(j) }
            j += 1
        }
        return out
    }

    public func previousSibling(_ i: Int) -> Int? {
        let it = items[i]
        var j = i - 1
        while j >= 0, items[j].level >= it.level, items[j].list == it.list {
            if items[j].parent == it.parent && items[j].level == it.level { return j }
            j -= 1
        }
        return nil
    }

    public func nextSibling(_ i: Int) -> Int? {
        let it = items[i]
        guard let j = items.indices.first(where: { $0 > i && items[$0].line >= it.end }) else { return nil }
        let s = items[j]
        return s.parent == it.parent && s.level == it.level && s.list == it.list ? j : nil
    }

    /// The items `i` is under, outermost first.
    public func ancestors(_ i: Int) -> [Int] {
        var out: [Int] = []
        var p = items[i].parent
        while let j = p {
            out.append(j)
            p = items[j].parent
        }
        return out.reversed()
    }
}

extension TextModel {
    public var outline: Outline { Outline(doc: doc, text: text) }

    /// The UTF-16 range of lines `lines` with the line break after them
    /// (none after the text's last line).
    func linesRange(_ lines: Range<Int>) -> Range<Int> {
        let start = lineRange(lines.lowerBound).lowerBound
        let end = lineRange(lines.upperBound - 1).upperBound
        return start..<min(end + 1, length)
    }

    /// The items the selection is in, as one run of siblings: the first's
    /// index and the last's.
    func selectedItems(_ o: Outline) -> (Int, Int)? {
        let sel = selection.range
        guard let first = o.atOrAbove(lineOf(sel.lowerBound)) else { return nil }
        var last = first
        let endLine = selectedLines.upperBound - 1
        while let next = o.nextSibling(last), o.items[next].line <= endLine { last = next }
        return (first, last)
    }

    /// Swaps the text of two adjacent line runs (`a` right above `b`); the
    /// selection moves with `b` (up) or `a` (down).
    func swap(_ a: Range<Int>, _ b: Range<Int>, selectionMoves delta: Int) -> EditPlan {
        var top = slice(linesRange(a))
        var bottom = slice(linesRange(b))
        let whole = linesRange(a.lowerBound..<b.upperBound)
        // The last line has no line break of its own: it borrows the other's.
        if !bottom.hasSuffix("\n") {
            bottom += "\n"
            if top.hasSuffix("\n") { top.removeLast() }
        }
        return .edit([TextEdit(whole, bottom + top)],
                     selection: Selection(selection.anchor + delta, selection.head + delta), kind: .other)
    }

    /// Move Item Up: the caret's block (or the selected sibling blocks),
    /// with what is under it, above its previous sibling. Outside a list,
    /// the lines move.
    public func moveBlockUp() -> EditPlan { moveBlock(-1).plan }

    /// Move Item Down: below its next sibling.
    public func moveBlockDown() -> EditPlan { moveBlock(1).plan }

    /// A block's move up (-1) or down (1), and which ranges of the text
    /// move by how much (so folds can follow).
    public func moveBlock(_ d: Int) -> (plan: EditPlan, moves: [(from: Range<Int>, by: Int)]) {
        let o = outline
        guard let (first, last) = selectedItems(o) else { return (d < 0 ? moveLineUp() : moveLineDown(), []) }
        let a: Range<Int>, b: Range<Int>
        if d < 0 {
            guard let prev = o.previousSibling(first) else { return (.none, []) }
            a = o.items[prev].line..<o.items[first].line
            b = o.items[first].line..<o.items[last].end
        } else {
            guard let next = o.nextSibling(last) else { return (.none, []) }
            a = o.items[first].line..<o.items[next].line
            b = o.items[next].line..<o.items[next].end
        }
        let ra = linesRange(a), rb = linesRange(b)
        // The last line has no line break of its own: it borrows the other's.
        let bLen = slice(rb).hasSuffix("\n") ? rb.count : rb.count + 1
        let moves = [(from: ra, by: bLen), (from: rb, by: -ra.count)]
        let delta = d < 0 ? -ra.count : bLen
        return (swap(a, b, selectionMoves: delta), moves)
    }

    /// The caret at the start of the text of the previous (-1) or next (1)
    /// block at the caret's block's level.
    public func stepBlock(_ d: Int) -> EditPlan {
        let o = outline
        let line = lineOf(selection.head)
        let target: Int?
        if let i = o.atOrAbove(line) {
            target = d < 0 ? (o.previousSibling(i) ?? o.items[i].parent) : o.nextSibling(i)
        } else {
            target = d < 0 ? o.items.lastIndex { $0.line < line && $0.level == 0 } : o.items.firstIndex { $0.line > line && $0.level == 0 }
        }
        guard let t = target else { return .none }
        let l = self.line(o.items[t].line)
        return .select(.caret(l.list?.prefix.upperBound ?? l.range.lowerBound))
    }

    /// Return at the end of an item's text when blocks are under it: a new
    /// first child (or, folded, a new sibling after what is under it).
    /// `nil` when Return isn't that.
    func newlineAtItemEnd(options: EditOptions) -> EditPlan? {
        let sel = selection.range
        guard sel.isEmpty else { return nil }
        let o = outline
        let li = lineOf(sel.lowerBound)
        guard let i = o.owner(li) else { return nil }
        let it = o.items[i]
        let isRoot = options.focusRoot == lineRange(it.line).lowerBound
        guard o.hasChildren(i) || isRoot else { return nil }
        guard li == it.contentEnd - 1, sel.lowerBound == lineRange(li).upperBound else { return nil }
        guard let m = line(it.line).list, sel.lowerBound >= (li == it.line ? m.prefix.upperBound : lineRange(li).lowerBound) else { return nil }
        let quote = line(it.line).quote.map { slice($0.range) } ?? ""
        if options.folded.contains(lineRange(it.line).lowerBound) && !isRoot {
            // A sibling after what is under it.
            let indent = slice(m.indent)
            var marker = slice(m.marker)
            if let n = m.ordered { marker = "\(n + 1)\(marker.last ?? ".")" }
            let task = m.task != nil ? "[ ] " : ""
            let at = lineRange(it.end - 1).upperBound
            let insert = "\n\(quote)\(indent)\(marker) \(task)"
            return .edit([TextEdit(at..<at, insert)], selection: .caret(at + insert.u16), kind: .other)
        }
        guard o.hasChildren(i) else {
            // The focused item's first child.
            let insert = "\n\(quote)\(slice(m.indent))\(options.indentUnit)- "
            return .edit([TextEdit(sel, insert)], selection: .caret(sel.lowerBound + insert.u16), kind: .other)
        }
        // A first child, like the child below it.
        let c = o.items[i + 1]
        guard let cm = line(c.line).list else { return nil }
        let indent = slice(cm.indent)
        var marker = slice(cm.marker)
        var edits: [TextEdit] = []
        if let n = cm.ordered {
            marker = "\(n)\(marker.last ?? ".")"
            edits += renumberEdits(after: c.line - 1, level: cm.level, from: n + 1)
        }
        let task = cm.task != nil ? "[ ] " : ""
        let insert = "\n\(quote)\(indent)\(marker) \(task)"
        edits.insert(TextEdit(sel, insert), at: 0)
        return .edit(edits, selection: .caret(sel.lowerBound + insert.u16), kind: .other)
    }
}

/// Headings as folds (spec-editor.md §9.3): a heading at the left edge
/// (not in a quote or a callout) folds its section, the lines under it up to
/// the next heading of the same or a higher level, or the end of the note.
public enum HeadingFolds {
    /// Whether line `li` is a heading that can fold (at the left edge).
    public static func isHeading(_ doc: Document, _ li: Int) -> Bool {
        guard li >= 0, li < doc.lines.count, case .heading = doc.lines[li].kind else { return false }
        return doc.lines[li].quote == nil
    }

    static func level(_ doc: Document, _ li: Int) -> Int? {
        guard isHeading(doc, li), case let .heading(level, _, _) = doc.lines[li].kind else { return nil }
        return level
    }

    /// The lines heading `li` folds away; nil when it isn't a heading or
    /// nothing but blank lines is under it.
    public static func section(_ doc: Document, _ li: Int) -> Range<Int>? {
        guard let level = level(doc, li) else { return nil }
        var end = li + 1
        var any = false
        while end < doc.lines.count {
            if let l = Self.level(doc, end), l <= level { break }
            if case .blank = doc.lines[end].kind {} else { any = true }
            end += 1
        }
        return any ? (li + 1)..<end : nil
    }

    /// The heading whose section line `li` is in (nil: above the first
    /// heading); a heading line is in its parent's.
    public static func heading(above li: Int, _ doc: Document) -> Int? {
        let own = level(doc, li) ?? Int.max
        var j = min(li, doc.lines.count) - 1
        while j >= 0 {
            if let l = level(doc, j), l < own { return j }
            j -= 1
        }
        return nil
    }

    /// The line that starts at `offset`, if one does.
    public static func line(startingAt offset: Int, _ doc: Document) -> Int? {
        var lo = 0, hi = doc.lines.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let s = doc.lines[mid].range.lowerBound
            if s == offset { return mid }
            if s < offset { lo = mid + 1 } else { hi = mid - 1 }
        }
        return nil
    }
}

/// What the outline hides from view: the lines under folded items and
/// folded headings and, with a block focused, every line outside it (whose
/// levels then start at the focused item's).
public struct OutlineView: Sendable, Equatable {
    /// Hidden lines.
    public var hidden = IndexSet()
    /// Lines of folded items (with something under them).
    public var foldedItems = Set<Int>()
    /// Lines of folded headings (with something in their sections).
    public var foldedHeadings = Set<Int>()
    /// The focused item's lines (it and what is under it), if any.
    public var focusLines: Range<Int>?
    /// The focused item's level: what shows is drawn this much to the left.
    public var focusLevel = 0

    public init() {}

    /// `folded`: line starts of folded items and headings; `focus`: the
    /// focused item's.
    public init(outline o: Outline, doc: Document, folded: Set<Int>, focus: Int?) {
        var byStart: [Int: Int] = [:]
        for (i, it) in o.items.enumerated() { byStart[doc.lines[it.line].range.lowerBound] = i }
        for at in folded {
            if let i = byStart[at] {
                guard o.hasChildren(i) else { continue }
                foldedItems.insert(o.items[i].line)
                hidden.insert(integersIn: o.items[i].childLines)
            } else if let li = HeadingFolds.line(startingAt: at, doc), let section = HeadingFolds.section(doc, li) {
                foldedHeadings.insert(li)
                hidden.insert(integersIn: section)
            }
        }
        if let f = focus, let i = byStart[f] {
            let it = o.items[i]
            focusLines = it.line..<it.end
            focusLevel = it.level
            hidden.insert(integersIn: 0..<it.line)
            hidden.insert(integersIn: it.end..<doc.lines.count)
            // The focused item itself always shows.
            hidden.remove(it.line)
        }
    }

    /// The caret positions inside hidden lines, as runs (a run of lines
    /// `a..<b` hides from the start of `a` through the end of `b - 1`).
    public func hiddenOffsets(_ doc: Document) -> [Range<Int>] {
        hidden.rangeView.map { r in
            let start = doc.lines[r.lowerBound].range.lowerBound
            let end = doc.lines[r.upperBound - 1].range.upperBound
            return start..<(end + 1)
        }
    }
}

/// A block as block mode steps through them (spec-editor.md §9.6): a list
/// item (`lines`: it with what is under it), a paragraph, a heading, or a
/// multi-line construct (code, a table, a quote, a callout, math).
public struct BlockRef: Sendable, Equatable {
    /// Its first line.
    public var line: Int
    /// The lines it covers (an item: with what is under it).
    public var lines: Range<Int>
    /// Its outline item, if it is one.
    public var item: Int?
}

extension TextModel {
    /// The blocks in document order whose first line isn't `hidden`.
    public func blockRefs(hidden: IndexSet = IndexSet()) -> [BlockRef] {
        let o = outline
        var out: [BlockRef] = []
        var li = 0
        let n = lineCount
        func isPara(_ k: Int) -> Bool {
            let l = line(k)
            if case .paragraph = l.kind { return l.indentLevel == 0 && l.block == nil }
            return false
        }
        while li < n {
            if let i = o.item(at: li) {
                if !hidden.contains(li) { out.append(BlockRef(line: li, lines: li..<max(o.items[i].end, li + 1), item: i)) }
                li = max(o.items[i].contentEnd, li + 1)
                continue
            }
            let l = line(li)
            if case .blank = l.kind { li += 1; continue }
            if o.owner(li) != nil || hidden.contains(li) { li += 1; continue }
            if let b = l.block {
                let end = max(doc.blocks[b].lines.upperBound, li + 1)
                out.append(BlockRef(line: li, lines: li..<end, item: nil))
                li = end
                continue
            }
            if isPara(li) {
                var end = li + 1
                while end < n, isPara(end), !hidden.contains(end) { end += 1 }
                out.append(BlockRef(line: li, lines: li..<end, item: nil))
                li = end
                continue
            }
            out.append(BlockRef(line: li, lines: li..<(li + 1), item: nil))
            li += 1
        }
        return out
    }

    /// The index in `blocks` of the block the line `li` is in (the
    /// innermost; on a blank line, the one above), if any.
    public static func blockIndex(_ blocks: [BlockRef], at li: Int) -> Int? {
        blocks.lastIndex { $0.line <= li && $0.lines.contains(li) } ?? blocks.lastIndex { $0.line <= li } ?? (blocks.isEmpty ? nil : 0)
    }

    /// The text range blocks `range` (indices into `blocks`) cover: from
    /// the first one's start to the furthest end, without the last line break.
    public func blocksRange(_ blocks: [BlockRef], _ range: ClosedRange<Int>) -> Range<Int> {
        let start = lineRange(blocks[range.lowerBound].line).lowerBound
        let lastLine = range.map { blocks[$0].lines.upperBound - 1 }.max() ?? blocks[range.lowerBound].line
        return start..<lineRange(lastLine).upperBound
    }
}
