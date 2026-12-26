// Turning one text into another as small edits: the editors take the
// core's text for a note (a change on disk, a merge, a pane's edit) this
// way, so the caret, the scroll position and undo stay meaningful. The
// merging itself is the core's (`sunderstone-app` `merge.rs`).

public enum Merge {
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
}
