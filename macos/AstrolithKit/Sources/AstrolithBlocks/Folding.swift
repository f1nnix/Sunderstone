// What is folded away: the text under a heading, the items under an item,
// the text of a callout. It is a way to look at the note: the file has
// nothing of it, and every block stays where it was.
//
// Levels are of what is seen, not of `#`: 1 for what is under nothing, 2 for
// what is under one heading, item or callout, and so on. A heading over the
// whole note is like its name and isn't counted.

import Foundation

extension NoteBlock {
    var headingLevel: Int? { if case .heading(let level) = type { level } else { nil } }

    /// `[!note]- Title`: folded, says the file.
    fileprivate var startsFolded: Bool {
        guard case .callout(let header) = type, let end = header.firstIndex(of: "]") else { return false }
        return header[header.index(after: end)...].first == "-"
    }

    /// To know the block again when the file was changed elsewhere.
    fileprivate var mark: Int {
        var h: UInt32 = 2_166_136_261
        for c in text.utf8.prefix(400) { h = (h ^ UInt32(c)) &* 16_777_619 }
        return Int(h)
    }
}

extension BlockDocument {
    // MARK: What is under what

    /// Whether block `i` has something to fold away.
    public func canFold(_ i: Int) -> Bool {
        guard i >= bodyStart, i < blocks.count else { return false }
        let b = blocks[i]
        if case .callout = b.type { return !b.text.isEmpty }
        guard i + 1 < blocks.count else { return false }
        if let level = b.headingLevel { return blocks[i + 1].headingLevel.map { $0 > level } ?? true }
        return b.type.isList && blocks[i + 1].depth > b.depth
    }

    /// The blocks below `i` that go away with it.
    public func under(_ i: Int) -> Range<Int> {
        let b = blocks[i]
        var j = i + 1
        if let level = b.headingLevel {
            while j < blocks.count, blocks[j].headingLevel.map({ $0 > level }) ?? true { j += 1 }
        } else if b.type.isList {
            while j < blocks.count, blocks[j].depth > b.depth { j += 1 }
        }
        return (i + 1)..<j
    }

    /// The headings and items `i` is under, the nearest first.
    public func over(_ i: Int) -> [Int] {
        var out: [Int] = [], level = blocks[i].headingLevel ?? 7, depth = blocks[i].depth
        for j in (bodyStart..<max(i, bodyStart)).reversed() {
            if let l = blocks[j].headingLevel {
                depth = 0
                guard l < level else { continue }
                out.append(j)
                level = l
                if l == 1 { break }
            } else if blocks[j].depth < depth {
                depth = blocks[j].depth
                if blocks[j].type.isList { out.append(j) }
            }
        }
        return out
    }

    /// The level of every block that folds; -1: it doesn't, 0: it's over the
    /// whole note.
    func foldLevels() -> [Int] {
        var out = [Int](repeating: -1, count: blocks.count), headings: [Int] = [], items: [Int] = []
        let first = textStart
        let whole = first < blocks.count && blocks[first].headingLevel != nil && canFold(first) && under(first).upperBound == blocks.count
        for i in bodyStart..<blocks.count {
            let b = blocks[i]
            if let l = b.headingLevel {
                while let last = headings.last, last >= l { headings.removeLast() }
                items.removeAll()
            } else {
                while let last = items.last, last >= b.depth { items.removeLast() }
            }
            guard canFold(i) else { continue }
            out[i] = headings.count + items.count + (whole ? 0 : 1)
            if let l = b.headingLevel { headings.append(l) } else if b.type.isList { items.append(b.depth) }
        }
        return out
    }

    /// How many levels there are to fold.
    public var deepestFold: Int { max(0, foldLevels().max() ?? 0) }

    // MARK: What is seen

    public func isFolded(_ i: Int) -> Bool { !folds.isEmpty && folds.contains(blocks[i].id) && canFold(i) }

    /// Under something folded.
    public func isHidden(_ i: Int) -> Bool {
        guard !folds.isEmpty else { return false }
        if hiddenVersion != version || hidden.count != blocks.count { findHidden() }
        return hidden[i]
    }

    private func findHidden() {
        hidden = [Bool](repeating: false, count: blocks.count)
        hiddenVersion = version
        var heading: Int?, item: Int?
        for i in bodyStart..<blocks.count {
            let b = blocks[i], level = b.headingLevel
            if let level {
                item = nil
                if let h = heading, level <= h { heading = nil }
            }
            if let d = item, b.depth <= d { item = nil }
            if heading != nil || item != nil { hidden[i] = true } else if isFolded(i) {
                if level != nil { heading = level } else if b.type.isList { item = b.depth }
            }
        }
    }

    /// The nearest block that is seen: `i`, or what it's folded into.
    public func shown(_ i: Int) -> Int {
        var i = i
        while i > 0, isHidden(i) { i -= 1 }
        return i
    }

    /// The next block that is seen, down or up.
    public func shown(after i: Int) -> Int? {
        var j = i + 1
        while j < blocks.count, isHidden(j) { j += 1 }
        return j < blocks.count ? j : nil
    }

    public func shown(before i: Int) -> Int? { i > 0 ? shown(i - 1) : nil }

    /// `range` with all that is folded into its blocks: what is done to a
    /// folded block is done to all of it.
    public func whole(_ range: Range<Int>) -> Range<Int> {
        var j = range.upperBound
        while j < blocks.count, isHidden(j) { j += 1 }
        return range.lowerBound..<j
    }

    // MARK: Folding

    /// Each of these says whether anything is folded otherwise now.
    @discardableResult
    public func fold(_ list: [Int], _ on: Bool = true) -> Bool {
        var new = folds
        for i in list where canFold(i) || !on { if on { new.insert(blocks[i].id) } else { new.remove(blocks[i].id) } }
        return take(new)
    }

    private func take(_ new: Set<NoteBlock.ID>) -> Bool {
        guard new != folds else { return false }
        folds = new
        return true
    }

    /// Opens whatever hides block `i`; with `inside`, the block's own text too.
    @discardableResult
    public func unfold(toShow i: Int, inside: Bool = true) -> Bool {
        guard !folds.isEmpty else { return false }
        var list = isHidden(i) ? over(i) : []
        if inside, case .callout = blocks[i].type { list.append(i) }
        return fold(list, false)
    }

    /// What is of level `level` and deeper is folded, the rest is open.
    @discardableResult
    public func fold(toLevel level: Int) -> Bool {
        let levels = foldLevels()
        return take(Set(blocks.indices.filter { levels[$0] >= max(1, level) }.map { blocks[$0].id }))
    }

    @discardableResult
    public func unfoldAll() -> Bool { take([]) }

    /// One level more is folded: the deepest that is open.
    @discardableResult
    public func foldMore() -> Bool {
        let levels = foldLevels()
        guard let level = blocks.indices.filter({ levels[$0] > 0 && !isHidden($0) && !isFolded($0) }).map({ levels[$0] }).max() else { return false }
        return fold(blocks.indices.filter { levels[$0] == level })
    }

    /// One level more is open: the outermost that is folded.
    @discardableResult
    public func foldLess() -> Bool {
        let levels = foldLevels()
        guard let level = blocks.indices.filter({ levels[$0] >= 0 && !isHidden($0) && isFolded($0) }).map({ levels[$0] }).min() else { return false }
        return fold(blocks.indices.filter { levels[$0] == level }, false)
    }

    /// The blocks that fold like `i`: headings with as many `#`, items as
    /// deep, callouts.
    public func alike(_ i: Int) -> [Int] {
        blocks.indices.filter { j in
            guard canFold(j) else { return false }
            switch (blocks[i].type, blocks[j].type) {
            case (.heading(let a), .heading(let b)): return a == b
            case (.callout, .callout): return true
            default: return blocks[i].type.isList && blocks[j].type.isList && blocks[i].depth == blocks[j].depth
            }
        }
    }

    /// After a change: what was seen isn't lost in a folded block that is
    /// over it now.
    public func keepSeen(from start: Int, _ wasSeen: (Int) -> Bool) {
        guard !folds.isEmpty else { return }
        for i in max(start, bodyStart)..<max(blocks.count, max(start, bodyStart)) where isHidden(i) && wasSeen(i) { unfold(toShow: i, inside: false) }
    }

    // MARK: Between visits

    /// How a note is folded that the user never folded otherwise.
    func startFolds(all: Bool) -> Set<NoteBlock.ID> {
        if all {
            let levels = foldLevels()
            return Set(blocks.indices.filter { levels[$0] > 0 }.map { blocks[$0].id })
        }
        return Set(blocks.lazy.filter(\.startsFolded).map(\.id))
    }

    /// The user's own folding, by places in the file; nil when the note is
    /// folded as any other.
    public func ownFolds(all: Bool) -> [[Int]]? {
        let now = Set(blocks.indices.filter(isFolded).map { blocks[$0].id })
        guard now != startFolds(all: all).filter({ id in index(of: id).map(canFold) ?? false }) else { return nil }
        return blocks.indices.filter { now.contains(blocks[$0].id) }.map { [$0 - fileOffset, blocks[$0].mark] }
    }

    /// The first time a note is shown: as the user left it, or as any other.
    public func startFolding(own: [[Int]]?, all: Bool) {
        guard !hasFolding else { return }
        hasFolding = true
        guard let own else { return folds = startFolds(all: all) }
        var new = Set<NoteBlock.ID>()
        for f in own where f.count == 2 {
            let at = f[0] + fileOffset
            // The file may have more or fewer blocks by now: the nearest one
            // with the same words.
            func same(_ i: Int) -> Bool { blocks.indices.contains(i) && blocks[i].mark == f[1] && canFold(i) }
            if let i = (0..<max(1, blocks.count)).lazy.flatMap({ [at - $0, at + $0] }).first(where: same) { new.insert(blocks[i].id) }
        }
        folds = new
    }

    /// Other folding for notes the user never folded. false: this one is
    /// folded by the user.
    @discardableResult
    public func changeStart(all: Bool) -> Bool {
        guard hasFolding, ownFolds(all: !all) == nil else { return false }
        return take(startFolds(all: all))
    }
}
