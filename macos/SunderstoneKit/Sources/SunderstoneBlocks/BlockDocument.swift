// A note open in the editor: its blocks, every change to them, and undo.
//
// All changes go through `replace`, which keeps what Markdown needs right
// (blank lines between blocks, numbers of ordered items) and remembers how
// to go back.
//
// The note's name can be the first block. Nothing but typing in it changes
// it: whole-block operations leave it where it is, and it isn't in `text`.

import Foundation

/// Where the user is in the note.
public enum Place: Hashable, Sendable {
    /// Editing: a selection in a block's shown text, UTF-16.
    case text(NoteBlock.ID, Range<Int>)
    /// Editing: a selection in a cell of a table.
    case cell(NoteBlock.ID, CellIndex, Range<Int>)
    /// Navigating: whole blocks, from the one the selection started at.
    case blocks(anchor: NoteBlock.ID, head: NoteBlock.ID)
}

/// Blocks `at..<at + old.count` became `new`.
public struct BlockChange: Sendable {
    public var at: Int
    public var old: [NoteBlock]
    public var new: [NoteBlock]
}

public final class BlockDocument {
    public private(set) var blocks: [NoteBlock]
    /// Where the file's blocks start: after the name, if there is one.
    public let bodyStart: Int
    /// The note's properties, when they aren't among the blocks.
    private var front: NoteBlock?
    public private(set) var showsFrontmatter: Bool
    private var tail: String
    /// What stands before the first block.
    private var head: String
    private var crlf: Bool
    private var bom: Bool
    private var indentUnit: String

    private struct Step {
        var change: BlockChange
        var before: Place?
        var after: Place?
        /// Typing in one block joins into one step.
        var typing: NoteBlock.ID?
        var time: Date
        /// Properties that aren't among the blocks.
        var front: (old: NoteBlock?, new: NoteBlock?)?
    }
    private var undoSteps: [Step] = []
    private var redoSteps: [Step] = []
    /// Goes up with every change.
    public private(set) var version = 0
    /// Goes up with every change of the file's text.
    public private(set) var textVersion = 0

    /// The folded blocks (Folding.swift).
    public internal(set) var folds: Set<NoteBlock.ID> = [] { didSet { hiddenVersion = -1 } }
    /// It was shown once, folded as it had to be.
    var hasFolding = false
    /// What is under them, at `hiddenVersion`.
    var hidden: [Bool] = []
    var hiddenVersion = -1

    /// `title`: the note's name, to be the first block.
    public init(text: String, title: String? = nil, showsFrontmatter: Bool = true) {
        self.showsFrontmatter = showsFrontmatter
        bodyStart = title == nil ? 0 : 1
        var text = text
        bom = text.unicodeScalars.first == "\u{FEFF}"
        if bom { text.unicodeScalars.removeFirst() }
        // `\r\n` is one Character, so count units.
        let units = text.utf8
        var lf = 0, cr = 0, previous: UInt8 = 0
        for u in units {
            if u == 0x0A { lf += 1; if previous == 0x0D { cr += 1 } }
            previous = u
        }
        crlf = lf > 0 && lf == cr
        if crlf { text = text.replacingOccurrences(of: "\r\n", with: "\n") }
        let read = BlockReader.read(text)
        blocks = read.blocks
        tail = read.tail
        head = read.blocks.first?.gap ?? ""
        indentUnit = read.blocks.first { $0.type.isList && $0.depth == 1 && !$0.indent.isEmpty }?.indent ?? "\t"
        if !showsFrontmatter, blocks.first?.type == .frontmatter { front = blocks.removeFirst() }
        if blocks.isEmpty { blocks = [NoteBlock(.paragraph)] }
        if let title { blocks.insert(NoteBlock(.title, title), at: 0) }
    }

    public var hasTitle: Bool { bodyStart > 0 }
    /// The note's name; empty when it isn't among the blocks.
    public var title: String { hasTitle ? blocks[0].text : "" }

    /// How far the blocks are from their places in the file: the name is
    /// one more, properties that aren't shown are one less.
    public var fileOffset: Int { bodyStart - (front == nil ? 0 : 1) }

    /// Where the note's own text starts: after the name and the properties.
    public var textStart: Int { bodyStart < blocks.count && blocks[bodyStart].type == .frontmatter ? bodyStart + 1 : bodyStart }

    /// The blocks of `range` that can be moved, removed or changed whole:
    /// all but the name.
    public func body(_ range: Range<Int>) -> Range<Int>? {
        let r = max(range.lowerBound, bodyStart)..<max(range.upperBound, bodyStart)
        return r.isEmpty ? nil : r
    }

    /// The note for the file.
    public var text: String {
        var out = ""
        if let front {
            out += front.gap
            out += front.markdown
        }
        for i in bodyStart..<blocks.count {
            let lines = blocks[i].markdown
            out += gapWritten(i, empty: lines.isEmpty)
            out += lines
        }
        out += tail
        if crlf { out = out.replacingOccurrences(of: "\n", with: "\r\n") }
        return bom ? "\u{FEFF}" + out : out
    }

    /// What was only properties has text now: it's on a line of its own.
    private func gapWritten(_ i: Int, empty: Bool) -> String { i == bodyStart && front != nil && blocks[i].gap.isEmpty && !empty ? "\n" : blocks[i].gap }

    public func index(of id: NoteBlock.ID) -> Int? { blocks.firstIndex { $0.id == id } }

    // MARK: The one way to change blocks

    /// Puts `new` in place of `range`. Returns what changed, which can be
    /// more than was asked for (the gap or number of what follows).
    @discardableResult
    public func replace(_ range: Range<Int>, with new: [NoteBlock], before: Place? = nil, after: Place? = nil, typing: NoteBlock.ID? = nil) -> BlockChange {
        // The name stays, whatever is done to the blocks around it.
        let range = hasTitle && range.lowerBound == 0 && new.first?.type != .title ? 1..<max(1, range.upperBound) : range
        var change = BlockChange(at: range.lowerBound, old: Array(blocks[range]), new: new)
        blocks.replaceSubrange(range, with: new)
        if blocks.count == bodyStart {
            change.new.append(NoteBlock(.paragraph))
            blocks.append(change.new[change.new.count - 1])
        }
        // Typing changes no neighbours.
        if typing == nil || change.old.map(\.type) != change.new.map(\.type) { tidy(&change) }
        changed(change)
        let now = Date()
        redoSteps.removeAll()
        if let typing, let last = undoSteps.last, last.typing == typing, last.change.at == change.at, last.change.new.count == 1, change.new.count == 1, now.timeIntervalSince(last.time) < 1 {
            undoSteps[undoSteps.count - 1].change.new = change.new
            undoSteps[undoSteps.count - 1].after = after
            undoSteps[undoSteps.count - 1].time = now
        } else {
            undoSteps.append(Step(change: change, before: before, after: after, typing: typing, time: now))
        }
        return change
    }

    private func changed(_ c: BlockChange) {
        version += 1
        if !(hasTitle && c.at == 0 && c.old.count == 1 && c.new.count == 1) { textVersion += 1 }
    }

    /// The next typing starts an undo step of its own.
    public func endTyping() {
        if !undoSteps.isEmpty { undoSteps[undoSteps.count - 1].typing = nil }
    }

    /// Gaps and numbers around a change.
    private func tidy(_ change: inout BlockChange) {
        var last = change.at + change.new.count  // first block after it
        func update(_ i: Int, _ body: (inout NoteBlock) -> Void) {
            var b = blocks[i]
            body(&b)
            guard b != blocks[i] else { return }
            while last <= i {
                change.old.append(blocks[last])
                change.new.append(blocks[last])
                last += 1
            }
            blocks[i] = b
            change.new[i - change.at] = b
        }
        // An item that became something else stands apart from its list.
        let left = Set(change.new.filter { b in !b.type.isList && change.old.contains { $0.id == b.id && $0.type.isList } }.map(\.id))
        for i in change.at..<min(change.at + change.new.count + 1, blocks.count) {
            let gap = i > bodyStart && left.contains(blocks[i].id) && blocks[i].gap == "\n" ? "\n\n" : gap(before: i)
            update(i) { $0.gap = gap }
        }
        // Renumber the ordered lists the change is in.
        // The first item starts at 1, unless it was just typed as `7. `.
        let typed = Set(change.new.filter { b in b.type == .ordered && change.old.contains { $0.id == b.id && $0.type != .ordered } }.map(\.id))
        var next: [Int: Int] = [:]
        var i = change.at
        while i > 0, blocks[i - 1].type.isList || blocks[i - 1].depth > 0 { i -= 1 }
        while i < blocks.count {
            let b = blocks[i]
            if !b.type.isList, b.depth == 0 {
                if i > change.at + change.new.count { break }
                next.removeAll()
            } else if b.type.isList {
                next = next.filter { $0.key <= b.depth }
                if let number = b.number {
                    let want = next[b.depth] ?? (i >= change.at && i < last && !typed.contains(b.id) ? 1 : number)
                    let delimiter = String(b.marker.suffix(1))
                    if want != number { update(i) { $0.setMarker("\(want)\(delimiter)") } }
                    next[b.depth] = want + 1
                } else {
                    next[b.depth] = nil
                }
            }
            i += 1
        }
    }

    private func gap(before i: Int) -> String {
        let b = blocks[i]
        guard i >= bodyStart else { return "" }
        guard let a = i > bodyStart ? blocks[i - 1] : front else { return head }
        let has = b.gap.utf8.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
        if has >= Self.newlinesNeeded(a, b) { return b.gap }
        return (a.type.isList || a.depth > 0) && b.type.isList || a.type == .frontmatter ? "\n" : "\n\n"
    }

    /// With fewer the two would read as something else.
    private static func newlinesNeeded(_ a: NoteBlock, _ b: NoteBlock) -> Int {
        switch (a.type, b.type) {
        case (.paragraph, .paragraph), (.paragraph, .rule), (.paragraph, .table): 2
        case (.table, .paragraph), (.table, .table), (.table, .image), (.table, .gallery), (.table, .embed), (.table, .math), (.table, .comment), (.table, .other): 2
        case (.quote, .quote), (.quote, .callout), (.callout, .quote), (.callout, .callout): 2
        case (_, .paragraph) where a.type.isList: 2
        default: 1
        }
    }

    // MARK: Changes from outside

    /// The note as someone else wrote it. Blocks that are the same stay
    /// (with their ids), so the user stays where they are; only what is
    /// between them is replaced. nil when nothing changed.
    public func merge(_ text: String) -> BlockChange? {
        let new = BlockDocument(text: text, title: hasTitle ? title : nil, showsFrontmatter: showsFrontmatter)
        (tail, head, crlf, bom, indentUnit) = (new.tail, new.head, new.crlf, new.bom, new.indentUnit)
        func same(_ a: NoteBlock, _ b: NoteBlock) -> Bool { a.gap == b.gap && a.type == b.type && a.depth == b.depth && a.markdown == b.markdown }
        let properties = front?.markdown != new.front?.markdown || front?.gap != new.front?.gap
        if properties {
            front = new.front.map { b in front.map { b.with(id: $0.id) } ?? b }
            // Going back would bring the old ones back.
            if let i = undoSteps.lastIndex(where: { $0.front != nil }) { undoSteps.removeSubrange(...i) }
            redoSteps.removeAll()
        }
        let most = min(blocks.count, new.blocks.count)
        var first = bodyStart
        while first < most, same(blocks[first], new.blocks[first]) { first += 1 }
        var last = 0
        while last < most - first, same(blocks[blocks.count - 1 - last], new.blocks[new.blocks.count - 1 - last]) { last += 1 }
        let old = Array(blocks[first..<(blocks.count - last)])
        var middle = Array(new.blocks[first..<(new.blocks.count - last)])
        guard !(old.isEmpty && middle.isEmpty) else {
            guard properties else { return nil }
            version += 1
            textVersion += 1
            return BlockChange(at: first, old: [], new: [])
        }
        // Which of the old blocks the new ones are: the same text first,
        // then those between them in order, if they are of one kind.
        var taken = Set<NoteBlock.ID>(), from = 0
        var match = [Int?](repeating: nil, count: middle.count)
        for i in middle.indices {
            if let j = old[from...].firstIndex(where: { $0.type == middle[i].type && $0.markdown == middle[i].markdown }) {
                match[i] = j
                from = j + 1
            }
        }
        var above = -1
        for i in middle.indices {
            if let j = match[i] { above = j; continue }
            let next = match[i...].lazy.compactMap { $0 }.first ?? old.count
            if above + 1 < next, old[above + 1].type == middle[i].type {
                match[i] = above + 1
                above += 1
            }
        }
        for i in middle.indices {
            guard let j = match[i], taken.insert(old[j].id).inserted else { continue }
            middle[i] = middle[i].with(id: old[j].id)
        }
        let change = BlockChange(at: first, old: old, new: middle)
        blocks.replaceSubrange(first..<(first + old.count), with: middle)
        changed(change)
        rebase(over: change)
        return change
    }

    /// Undo steps past a change from outside: those that touch other blocks
    /// stay, from the first one that touches the same blocks back they go.
    private func rebase(over change: BlockChange) {
        redoSteps.removeAll()
        var at = change.at
        let shift = change.new.count - change.old.count
        for i in undoSteps.indices.reversed() {
            let step = undoSteps[i].change
            if at >= step.at + step.new.count {
                at += step.old.count - step.new.count
            } else if at + change.old.count <= step.at {
                undoSteps[i].change.at += shift
            } else {
                undoSteps.removeSubrange(...i)
                return
            }
        }
    }

    /// The block that has line `line` (0-based) of the file, and the line's
    /// place in the block.
    public func block(atLine line: Int) -> (index: Int, line: Int)? {
        func lines(_ s: String) -> Int { s.utf8.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) } }
        var at = front.map { lines($0.gap) + lines($0.markdown) } ?? 0
        for i in bodyStart..<blocks.count {
            let b = blocks[i].markdown
            let start = at + lines(gapWritten(i, empty: b.isEmpty))
            let end = start + lines(b)
            if line <= end { return (i, max(0, line - start)) }
            at = end
        }
        return blocks.isEmpty ? nil : (blocks.count - 1, 0)
    }

    // MARK: Undo

    public var canUndo: Bool { !undoSteps.isEmpty }
    public var canRedo: Bool { !redoSteps.isEmpty }

    /// Takes the last step back: the change that did it, and where the user
    /// was before the step.
    public func undo() -> (change: BlockChange, place: Place?)? {
        guard let step = undoSteps.popLast() else { return nil }
        redoSteps.append(step)
        let back = BlockChange(at: step.change.at, old: step.change.new, new: step.change.old)
        blocks.replaceSubrange(back.at..<(back.at + back.old.count), with: back.new)
        if let f = step.front { front = f.old }
        changed(back)
        return (back, step.before)
    }

    public func redo() -> (change: BlockChange, place: Place?)? {
        guard var step = redoSteps.popLast() else { return nil }
        step.typing = nil
        undoSteps.append(step)
        blocks.replaceSubrange(step.change.at..<(step.change.at + step.change.old.count), with: step.change.new)
        if let f = step.front { front = f.new }
        changed(step.change)
        return (step.change, step.after)
    }

    // MARK: The name

    /// The name the file has, when it isn't what is in the first block: the
    /// file was renamed, or it couldn't be called that. Not a step of the
    /// user's: the steps that led to the name lead to this one.
    public func setTitle(_ new: String) -> BlockChange? {
        guard hasTitle, new != title else { return nil }
        let old = blocks[0]
        blocks[0].setText(new)
        if let i = undoSteps.lastIndex(where: { $0.change.at == 0 && $0.change.new.first?.type == .title }) { undoSteps[i].change.new[0] = blocks[0] }
        if let i = redoSteps.lastIndex(where: { $0.change.at == 0 && $0.change.old.first?.type == .title }) { redoSteps[i].change.old[0] = blocks[0] }
        let change = BlockChange(at: 0, old: [old], new: [blocks[0]])
        changed(change)
        return change
    }

    // MARK: Properties

    /// The lines of the note's front matter, `---` included; empty if it
    /// has none.
    public var frontmatter: String {
        if let front { return front.text }
        let b = blocks[bodyStart]
        return b.type == .frontmatter ? b.text : ""
    }

    /// Whether the properties are among the blocks. Undo starts anew.
    public func showFrontmatter(_ on: Bool) -> BlockChange? {
        guard on != showsFrontmatter else { return nil }
        showsFrontmatter = on
        let s = bodyStart
        var change: BlockChange
        if on {
            guard let b = front else { return nil }
            if blocks[s].gap.isEmpty {
                blocks[s].gap = "\n"
                if blocks[s].markdown.isEmpty, tail.hasPrefix("\n") { tail.removeFirst() }
            }
            front = nil
            change = BlockChange(at: s, old: [], new: [b])
        } else {
            guard blocks[s].type == .frontmatter else { return nil }
            front = blocks[s]
            change = BlockChange(at: s, old: [blocks[s]], new: blocks.count == s + 1 ? [NoteBlock(.paragraph)] : [])
        }
        blocks.replaceSubrange(s..<(s + change.old.count), with: change.new)
        undoSteps.removeAll()
        redoSteps.removeAll()
        version += 1
        return change
    }

    /// Other front matter (as `frontmatter` has it).
    public func setFrontmatter(_ text: String, place: Place?) -> BlockChange? {
        let text = text.trimmingCharacters(in: .newlines)
        guard text != frontmatter else { return nil }
        let s = bodyStart
        guard showsFrontmatter else {
            let old = front
            if text.isEmpty { front = nil } else if front == nil {
                head = ""
                front = NoteBlock(.frontmatter, text)
            } else {
                front!.setText(text)
            }
            var b = blocks[s]
            // Nothing after the properties needs no line of its own.
            if front == nil || b.type != .paragraph || !b.text.isEmpty { b.gap = gap(before: s) }
            let change = b == blocks[s] ? BlockChange(at: s, old: [], new: []) : BlockChange(at: s, old: [blocks[s]], new: [b])
            blocks[s] = b
            version += 1
            textVersion += 1
            redoSteps.removeAll()
            undoSteps.append(Step(change: change, before: place, after: place, typing: nil, time: Date(), front: (old, front)))
            return change
        }
        let has = blocks[s].type == .frontmatter
        guard !text.isEmpty else { return has ? replace(s..<(s + 1), with: [], before: place, after: place) : nil }
        if has {
            var b = blocks[s]
            b.setText(text)
            return replace(s..<(s + 1), with: [b], before: place, after: place)
        }
        head = ""
        return replace(s..<s, with: [NoteBlock(.frontmatter, text)], before: place, after: place)
    }

    // MARK: Lists

    /// The block at `i` and everything nested under it or folded into it.
    public func subtree(_ i: Int) -> Range<Int> {
        var j = i + 1
        while i >= bodyStart, j < blocks.count, blocks[j].depth > blocks[i].depth { j += 1 }
        return whole(i..<j)
    }

    /// `range` with everything nested under its last blocks or folded into
    /// them.
    public func withSubtrees(_ range: Range<Int>) -> Range<Int> {
        guard let depth = blocks[range].map(\.depth).min() else { return range }
        var j = range.upperBound
        while j < blocks.count, blocks[j].depth > depth { j += 1 }
        return whole(range.lowerBound..<j)
    }

    /// Nests items (`by` 1) or takes them out (-1), with what is under them.
    /// nil when they can't go there.
    public func nest(_ range: Range<Int>, by: Int, place: Place?) -> BlockChange? {
        guard let whole = body(range).map(withSubtrees), let first = blocks[whole].first, first.type.isList || first.depth > 0 else { return nil }
        if by > 0 {
            guard whole.lowerBound > bodyStart else { return nil }
            let above = blocks[whole.lowerBound - 1]
            guard above.type.isList || above.depth > 0, first.depth < above.depth + (above.type.isList ? 1 : 0) else { return nil }
        } else if first.depth == 0 {
            return nil
        }
        let moved = blocks[whole].map { b in (b, b.type.isList || b.depth > 0 ? max(0, b.depth + by) : 0) }
        return replace(whole, with: placed(moved, at: whole.lowerBound), before: place, after: place)
    }

    /// Blocks with new depths, their white space made to fit what is above.
    private func placed(_ list: [(NoteBlock, Int)], at: Int) -> [NoteBlock] {
        var out: [NoteBlock] = []
        for (b, depth) in list {
            var b = b
            b.setPlace(depth: depth, indent: indent(depth: depth, above: out, at: at))
            out.append(b)
        }
        return out
    }

    private func indent(depth: Int, above: [NoteBlock], at: Int) -> String {
        guard depth > 0 else { return "" }
        for b in above.reversed() + blocks[..<at].reversed() {
            if b.depth == depth, b.type.isList { return b.indent }
            if b.depth < depth { return b.indent + indentUnit }
            if b.depth == 0 { break }
        }
        return String(repeating: indentUnit, count: depth)
    }

    /// Moves blocks over the sibling above or below. nil at the end.
    public func move(_ range: Range<Int>, up: Bool, place: Place?) -> BlockChange? {
        guard let whole = body(range).map(withSubtrees), let depth = blocks[whole].first?.depth else { return nil }
        if isFolded(whole.lowerBound), let level = blocks[whole.lowerBound].headingLevel { return moveSection(whole, level, up: up, place: place) }
        if up {
            guard whole.lowerBound > bodyStart else { return nil }
            var j = shown(whole.lowerBound - 1)
            while j > bodyStart, blocks[j].depth > depth { j -= 1 }
            guard blocks[j].depth == depth, blocks[j].type != .frontmatter else { return nil }
            return replace(j..<whole.upperBound, with: Array(blocks[whole]) + Array(blocks[j..<whole.lowerBound]), before: place, after: place)
        }
        guard whole.upperBound < blocks.count, blocks[whole.upperBound].depth == depth, blocks[whole.lowerBound].type != .frontmatter else { return nil }
        let below = subtree(whole.upperBound)
        return replace(whole.lowerBound..<below.upperBound, with: Array(blocks[below]) + Array(blocks[whole]), before: place, after: place)
    }

    /// A folded heading goes over the whole section beside it.
    private func moveSection(_ whole: Range<Int>, _ level: Int, up: Bool, place: Place?) -> BlockChange? {
        if up {
            guard let j = (bodyStart..<whole.lowerBound).last(where: { blocks[$0].headingLevel.map { $0 <= level } ?? false }), blocks[j].headingLevel == level else { return nil }
            return replace(j..<whole.upperBound, with: Array(blocks[whole]) + Array(blocks[j..<whole.lowerBound]), before: place, after: place)
        }
        guard whole.upperBound < blocks.count, blocks[whole.upperBound].headingLevel == level else { return nil }
        let below = whole.upperBound..<under(whole.upperBound).upperBound
        return replace(whole.lowerBound..<below.upperBound, with: Array(blocks[below]) + Array(blocks[whole]), before: place, after: place)
    }

    /// Moves blocks to stand before `target` (a drag), `depth` deep.
    public func move(_ range: Range<Int>, to target: Int, depth: Int, place: Place?) -> BlockChange? {
        let target = max(target, textStart)
        guard let whole = body(range).map(withSubtrees), target <= whole.lowerBound || target >= whole.upperBound, let first = blocks[whole].first, first.type != .frontmatter else { return nil }
        let by = (first.type.isList ? depth : 0) - first.depth
        if by == 0, target == whole.lowerBound || target == whole.upperBound { return nil }
        let lo = min(target, whole.lowerBound), hi = max(target, whole.upperBound)
        let list = blocks[whole].map { ($0, max(0, $0.depth + by)) }
        if target <= whole.lowerBound {
            return replace(lo..<hi, with: placed(list, at: target) + Array(blocks[target..<whole.lowerBound]), before: place, after: place)
        }
        let between = Array(blocks[whole.upperBound..<target])
        // What is above the new place is `between`, not the moved blocks.
        var out = between
        for (b, d) in list {
            var b = b
            b.setPlace(depth: d, indent: indent(depth: d, above: out, at: whole.lowerBound))
            out.append(b)
        }
        return replace(lo..<hi, with: out, before: place, after: place)
    }

    // MARK: Clipboard

    public func markdown(_ range: Range<Int>) -> String {
        guard !range.isEmpty else { return "" }
        // The name by itself is only words.
        if blocks[range].allSatisfy({ $0.type == .title }) { return title }
        let base = blocks[range].map(\.depth).min() ?? 0
        var out = ""
        for (n, b) in blocks[range].enumerated() {
            var b = b
            if base > 0 { b.setPlace(depth: b.depth - base, indent: String(repeating: "\t", count: b.depth - base)) }
            if n > 0 { out += range.lowerBound + n == bodyStart ? "\n\n" : b.gap }
            out += b.markdown
        }
        return out
    }

    /// What other programs get of copied blocks: Markdown, but code by
    /// itself is only the code, ready to run.
    public func plain(_ range: Range<Int>) -> String {
        if range.count == 1, case .code = blocks[range.lowerBound].type, !blocks[range.lowerBound].text.isEmpty { return blocks[range.lowerBound].text }
        return markdown(range)
    }

    /// Blocks from pasted Markdown, `depth` deeper.
    public func pasted(_ text: String, depth: Int, at: Int) -> [NoteBlock] {
        let read = BlockReader.read(text.replacingOccurrences(of: "\r\n", with: "\n")).blocks
        return placed(read.map { ($0, $0.type.isList || $0.depth > 0 ? $0.depth + depth : 0) }, at: at)
    }
}
