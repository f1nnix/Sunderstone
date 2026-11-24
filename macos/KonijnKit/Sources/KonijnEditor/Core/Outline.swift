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

    /// Move Block Up: the caret's block (or the selected sibling blocks),
    /// with what is under it, above its previous sibling. Outside a list,
    /// the lines move.
    public func moveBlockUp() -> EditPlan { moveBlock(-1).plan }

    /// Move Block Down: below its next sibling.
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

// MARK: - Outline notes

extension TextModel {
    /// Every line after the frontmatter is part of a block (an item, its
    /// continuation lines, what is under it) or blank: an outline note.
    public var isOutlineShaped: Bool {
        let o = outline
        var start = 0
        if let b = doc.blocks.first, case .frontmatter = b.kind, b.lines.lowerBound == 0 { start = b.lines.upperBound }
        for li in start..<doc.lines.count {
            if case .blank = doc.lines[li].kind { continue }
            if o.owner(li) == nil { return false }
        }
        return true
    }

    /// Convert to Outline: the note as blocks, the caret on its line, as
    /// far from the line's end.
    public func convertToOutline() -> EditPlan {
        let converted = Markdown.convertToOutline(string)
        guard converted != string else { return .none }
        let li = lineOf(selection.head)
        let fromEnd = max(0, lineRange(li).upperBound - selection.head)
        let after = TextModel(converted)
        let caret = li < after.doc.lines.count
            ? max(after.lineRange(li).lowerBound, after.lineRange(li).upperBound - fromEnd)
            : after.length
        return .edit([difference(string, converted)], selection: .caret(caret), kind: .other)
    }

    /// Outline notes: what is typed on an empty line starts a block there
    /// (the marker first, then what typing does after it, pairs and all).
    func outlineType(_ typed: String, options: EditOptions) -> EditPlan? {
        let sel = selection.range
        // (A marker typed by hand starts the item itself.)
        guard options.outline, sel.isEmpty, !typed.trimmingCharacters(in: .whitespaces).isEmpty, !typed.contains("\n"),
              !["-", "*", "+"].contains(typed) else { return nil }
        let l = line(lineOf(sel.lowerBound))
        guard l.range.isEmpty, l.quote == nil, l.block == nil else { return nil }
        let with = applying([TextEdit(sel, "- ")], to: string)
        var plain = options
        plain.outline = false
        let after = TextModel(with, selection: .caret(sel.lowerBound + 2))
        guard case let .edit(edits, selection, _) = after.type(typed, options: plain) else {
            let insert = "- " + typed
            return .edit([TextEdit(sel, insert)], selection: .caret(sel.lowerBound + insert.u16), kind: .typing)
        }
        let text = applying(edits, to: with)
        return .edit([difference(string, text)], selection: selection, kind: .typing)
    }

    /// Outline notes: Return makes a block wherever it is (outside code and
    /// tables): after a block's continuation line, its item's sibling; on
    /// text outside the blocks, a new item.
    func outlineNewline(options: EditOptions) -> EditPlan? {
        guard options.outline else { return nil }
        let sel = selection.range
        let li = lineOf(sel.lowerBound)
        let l = line(li)
        guard l.list == nil, l.block == nil, l.quote == nil else { return nil }
        let insert: String
        if l.indentLevel > 0 {
            let o = outline
            guard let i = o.owner(li), let m = line(o.items[i].line).list else { return nil }
            insert = "\n\(slice(m.indent))- "
        } else {
            insert = "\n- "
        }
        return .edit([TextEdit(sel, insert)], selection: .caret(sel.lowerBound + insert.u16), kind: .other)
    }

    /// ⇧Return: in an outline note's block, a line of the block (its item's
    /// indentation and two spaces); elsewhere a plain line break.
    public func softNewline(options: EditOptions) -> EditPlan {
        let sel = selection.range
        if options.outline {
            let li = lineOf(sel.lowerBound)
            let o = outline
            if let i = o.owner(li), let m = line(o.items[i].line).list, line(li).block == nil {
                let insert = "\n\(slice(m.indent))  "
                return .edit([TextEdit(sel, insert)], selection: .caret(sel.lowerBound + insert.u16), kind: .other)
            }
        }
        return softNewline()
    }

    /// Outline notes: ⌫ at the start of a top-level item's text joins it to
    /// the line above (an empty item goes); at the note's first block,
    /// nothing.
    func outlineBackspace(options: EditOptions) -> EditPlan? {
        let sel = selection.range
        guard options.outline, sel.isEmpty else { return nil }
        let li = lineOf(sel.lowerBound)
        let l = line(li)
        guard let m = l.list, sel.lowerBound == m.prefix.upperBound, m.task == nil, m.indent.isEmpty, l.quote == nil else { return nil }
        var above: Int?
        var k = li - 1
        while k >= 0 {
            switch doc.lines[k].kind {
            case .blank, .frontmatterFence, .frontmatter: k -= 1; continue
            default: above = k
            }
            break
        }
        guard let p = above else { return EditPlan.none }
        let prev = line(p)
        let end = prev.range.upperBound
        let empty = slice(m.prefix.upperBound..<l.range.upperBound).trimmingCharacters(in: .whitespaces).isEmpty
        // Not into code or a table (the caret goes there), nor into a title
        // above the blocks.
        if prev.block != nil && !empty { return .select(.caret(end)) }
        if outline.owner(p) == nil && !empty { return EditPlan.none }
        return .edit([TextEdit(end..<m.prefix.upperBound, "")], selection: .caret(end), kind: .deleting)
    }

    /// Paste: in an outline note, pasted paragraphs and lists become blocks
    /// (the first goes where the caret is).
    public func paste(_ pasted: String, plain: Bool = false, options: EditOptions) -> EditPlan {
        let t = pasted.replacing("\r\n", with: "\n")
        let sel = selection.range
        let li = lineOf(sel.lowerBound)
        let l = line(li)
        var trimmed = t
        while trimmed.hasSuffix("\n") { trimmed.removeLast() }
        guard options.outline, trimmed.contains("\n"), l.block == nil, l.quote == nil, lineOf(sel.upperBound) == li else {
            return paste(pasted, plain: plain)
        }
        // The item's own indentation (its tabs: the depth of new items).
        let tabs: String
        let inline: Bool
        if let m = l.list {
            guard sel.lowerBound >= m.prefix.upperBound else { return paste(pasted, plain: plain) }
            tabs = slice(m.indent)
            inline = true
        } else if case .blank = l.kind {
            tabs = ""
            inline = false
        } else {
            return paste(pasted, plain: plain)
        }
        let level = tabs.allSatisfy { $0 == "\t" } ? tabs.count : (l.list?.level ?? 0)
        if isCodeLike(t) {
            // Code without fences: its lines as the block's, as they are.
            var body = t
            while body.hasSuffix("\n") { body.removeLast() }
            let lines = body.split(separator: "\n", omittingEmptySubsequences: false)
            var insert = inline ? "" : "\(tabs)- "
            insert += lines.first.map(String.init) ?? ""
            for l in lines.dropFirst() {
                insert += "\n"
                if !l.trimmingCharacters(in: .whitespaces).isEmpty { insert += "\(tabs)  \(l)" }
            }
            return .edit([TextEdit(sel, insert)], selection: .caret(sel.lowerBound + insert.u16), kind: .other)
        }
        let items = Markdown.outlineItems(t, depth: level)
        guard let first = items.first else { return paste(pasted, plain: plain) }
        var insert: String
        if inline {
            let body = first.drop { $0 == "\t" }
            insert = body.firstIndex(of: " ").map { String(body[body.index(after: $0)...]) } ?? ""
        } else {
            insert = first
        }
        for r in items.dropFirst() { insert += "\n" + r }
        return .edit([TextEdit(sel, insert)], selection: .caret(sel.lowerBound + insert.u16), kind: .other)
    }
}

/// Lines indented that aren't list items (and no fences): code, say.
private func isCodeLike(_ text: String) -> Bool {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    let trimmed = { (l: Substring) in l.drop { $0 == " " || $0 == "\t" } }
    if lines.contains(where: { trimmed($0).hasPrefix("```") || trimmed($0).hasPrefix("~~~") }) { return false }
    return lines.contains { l in
        (l.hasPrefix(" ") || l.hasPrefix("\t")) && !l.trimmingCharacters(in: .whitespaces).isEmpty && !isListLine(trimmed(l))
    }
}

private func isListLine(_ t: Substring) -> Bool {
    if t.hasPrefix("- ") || t.hasPrefix("* ") || t.hasPrefix("+ ") || ["-", "*", "+"].contains(String(t)) { return true }
    let digits = t.prefix { $0.isASCII && $0.isNumber }.count
    let rest = t.dropFirst(digits)
    return digits > 0 && (rest.hasPrefix(". ") || rest.hasPrefix(") "))
}

/// One edit that turns `a` into `b`.
private func difference(_ a: String, _ b: String) -> TextEdit {
    let x = Array(a.utf16), y = Array(b.utf16)
    var head = 0
    while head < x.count, head < y.count, x[head] == y[head] { head += 1 }
    var tail = 0
    while tail < x.count - head, tail < y.count - head, x[x.count - 1 - tail] == y[y.count - 1 - tail] { tail += 1 }
    let inserted = String(utf16CodeUnits: Array(y[head..<(y.count - tail)]), count: y.count - tail - head)
    return TextEdit(head..<(x.count - tail), inserted)
}

/// What the outline hides from view: the lines under folded items and,
/// with a block focused, every line outside it (whose levels then start at
/// the focused item's).
public struct OutlineView: Sendable, Equatable {
    /// Hidden lines.
    public var hidden = IndexSet()
    /// Lines of folded items (with something under them).
    public var foldedItems = Set<Int>()
    /// The focused item's lines (it and what is under it), if any.
    public var focusLines: Range<Int>?
    /// The focused item's level: what shows is drawn this much to the left.
    public var focusLevel = 0

    public init() {}

    /// `folded`: line starts of folded items; `focus`: the focused item's.
    public init(outline o: Outline, doc: Document, folded: Set<Int>, focus: Int?) {
        var byStart: [Int: Int] = [:]
        for (i, it) in o.items.enumerated() { byStart[doc.lines[it.line].range.lowerBound] = i }
        for at in folded {
            guard let i = byStart[at], o.hasChildren(i) else { continue }
            foldedItems.insert(o.items[i].line)
            hidden.insert(integersIn: o.items[i].childLines)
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
