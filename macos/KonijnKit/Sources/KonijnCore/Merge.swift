// Reconciling the editor's text with changes made on disk.
//
// `base` is the last text the editor and the file agreed on, `ours` is the
// editor's current text and `theirs` is what is on disk now. Changes on
// different lines merge automatically (a three-way merge, as in git); edits
// to the same or neighbouring lines are a conflict.

public enum Reconcile: Equatable, Sendable {
    /// Nothing to bring in: the disk has nothing new, or already has our text.
    case nothing
    /// Only the disk changed: take its text.
    case takeTheirs
    /// Both changed in different places; this is the combined text.
    case merged(String)
    /// Both changed the same lines.
    case conflict
}

public enum Merge {
    public static func reconcile(base: String, ours: String, theirs: String) -> Reconcile {
        if theirs == ours || theirs == base { return .nothing }
        if ours == base { return .takeTheirs }
        guard let merged = merge(base: base, ours: ours, theirs: theirs) else { return .conflict }
        return merged == ours ? .nothing : .merged(merged)
    }

    /// The three-way merge of line changes, or nil when both sides changed
    /// the same (or touching) lines differently.
    public static func merge(base: String, ours: String, theirs: String) -> String? {
        let b = lines(base), o = lines(ours), t = lines(theirs)
        let ho = hunks(from: b, to: o), ht = hunks(from: b, to: t)
        var out: [Substring] = []
        var at = 0  // next base line to copy
        var i = 0, j = 0
        while i < ho.count || j < ht.count {
            // The next group: hunks from either side whose base ranges overlap or touch.
            let first: Hunk
            var mine: [Hunk] = [], others: [Hunk] = []
            if j >= ht.count || (i < ho.count && ho[i].old.lowerBound <= ht[j].old.lowerBound) {
                first = ho[i]; mine.append(first); i += 1
            } else {
                first = ht[j]; others.append(first); j += 1
            }
            var end = first.old.upperBound
            var start = first.old.lowerBound
            while true {
                if i < ho.count, touches(ho[i].old, start..<end) {
                    mine.append(ho[i]); start = min(start, ho[i].old.lowerBound); end = max(end, ho[i].old.upperBound); i += 1
                } else if j < ht.count, touches(ht[j].old, start..<end) {
                    others.append(ht[j]); start = min(start, ht[j].old.lowerBound); end = max(end, ht[j].old.upperBound); j += 1
                } else {
                    break
                }
            }
            out.append(contentsOf: b[at..<start])
            let ourText = apply(mine, base: b, side: o, range: start..<end)
            let theirText = apply(others, base: b, side: t, range: start..<end)
            if others.isEmpty {
                out.append(contentsOf: ourText)
            } else if mine.isEmpty {
                out.append(contentsOf: theirText)
            } else if ourText == theirText {
                out.append(contentsOf: ourText)
            } else {
                return nil
            }
            at = end
        }
        out.append(contentsOf: b[at...])
        return out.joined()
    }

    /// Edits (UTF-16 ranges in `old`) that turn `old` into `new`, one per
    /// changed group of lines. Applying them instead of replacing the whole
    /// text keeps the caret, scroll position and undo history meaningful.
    public static func edits(from old: String, to new: String) -> [(range: Range<Int>, text: String)] {
        let a = lines(old), b = lines(new)
        let oldAt = offsets(a)
        return hunks(from: a, to: b).map { h in
            (oldAt[h.old.lowerBound]..<oldAt[h.old.upperBound], b[h.new].joined())
        }
    }

    // MARK: - Lines and hunks

    /// A changed region: base lines `old` became side lines `new`.
    struct Hunk: Equatable {
        var old: Range<Int>
        var new: Range<Int>
    }

    /// Lines including their trailing newline (the last may have none).
    static func lines(_ s: String) -> [Substring] {
        var out: [Substring] = []
        var start = s.startIndex
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "\n" || s[i] == "\r\n" {
                let next = s.index(after: i)
                out.append(s[start..<next])
                start = next
                i = next
            } else {
                i = s.index(after: i)
            }
        }
        if start < s.endIndex { out.append(s[start...]) }
        return out
    }

    /// UTF-16 offset of the start of every line, plus the end.
    static func offsets(_ lines: [Substring]) -> [Int] {
        var acc = [0]
        acc.reserveCapacity(lines.count + 1)
        var total = 0
        for line in lines {
            total += line.utf16.count
            acc.append(total)
        }
        return acc
    }

    /// The changed regions between two line arrays, in order.
    static func hunks(from a: [Substring], to b: [Substring]) -> [Hunk] {
        let diff = b.difference(from: a)
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in diff {
            switch change {
            case let .remove(offset, _, _): removed.insert(offset)
            case let .insert(offset, _, _): inserted.insert(offset)
            }
        }
        var out: [Hunk] = []
        var x = 0, y = 0
        while x < a.count || y < b.count {
            if x < a.count, y < b.count, !removed.contains(x), !inserted.contains(y) {
                x += 1; y += 1
                continue
            }
            let sx = x, sy = y
            while x < a.count, removed.contains(x) { x += 1 }
            while y < b.count, inserted.contains(y) { y += 1 }
            if sx == x && sy == y { break }  // not reachable with a consistent diff
            out.append(Hunk(old: sx..<x, new: sy..<y))
        }
        return out
    }

    /// Whether a hunk belongs to the group spanning `range` of base lines:
    /// overlapping, or touching it (edits on neighbouring lines conflict, as in git).
    static func touches(_ r: Range<Int>, _ range: Range<Int>) -> Bool {
        r.lowerBound <= range.upperBound && range.lowerBound <= r.upperBound
    }

    /// The side's text for base lines `range`, given that side's hunks inside it.
    static func apply(_ hunks: [Hunk], base: [Substring], side: [Substring], range: Range<Int>) -> [Substring] {
        var out: [Substring] = []
        var at = range.lowerBound
        for h in hunks {
            out.append(contentsOf: base[at..<h.old.lowerBound])
            out.append(contentsOf: side[h.new])
            at = h.old.upperBound
        }
        out.append(contentsOf: base[at..<range.upperBound])
        return out
    }
}
