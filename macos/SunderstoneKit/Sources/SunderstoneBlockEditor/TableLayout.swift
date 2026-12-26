// Where the cells of a table are. The same for measuring, drawing and
// editing, so a cell looks the same with a caret in it.

#if canImport(UIKit)
import SunderstoneBlocks
import UIKit

final class TableLayout: Sendable {
    let table: TableText
    /// Edges of columns and rows, from the corner of the table.
    let xs: [CGFloat], ys: [CGFloat]
    private let pad: UIEdgeInsets

    var width: CGFloat { xs[xs.count - 1] }
    var height: CGFloat { ys[ys.count - 1] }

    /// The type whose look a cell's text has.
    static func type(_ at: CellIndex) -> BlockType { at.row == 0 ? .heading(4) : .paragraph }

    static func text(_ table: TableText, _ at: CellIndex, _ style: EditorStyle) -> NSAttributedString {
        let s = table.cell(at), align = align(table, at.column)
        let key = TextKey(text: s, header: at.row == 0, align: align, style: style.serial)
        if let known = texts.with({ $0[key] }) { return known }
        let p = NoteBlock.parsedCell(s)
        let made = BlockText.make(p.text, p.decorations, type(at), style, align)
        let kept = NSAttributedString(attributedString: made)
        texts.with { all in
            if all.count > 40000 { all.removeAll() }
            all[key] = kept
        }
        return kept
    }
    private struct TextKey: Hashable { var text: String, header: Bool, align: NSTextAlignment, style: Int }
    private static let texts = Locked<[TextKey: NSAttributedString]>([:])

    static func align(_ table: TableText, _ column: Int) -> NSTextAlignment {
        switch table.alignment(column) {
        case .none, .left: .natural
        case .center: .center
        case .right: .right
        }
    }

    private struct Key: Hashable { var text: String, width: CGFloat, style: Int }
    private struct CellKey: Hashable { var text: String, header: Bool, width: CGFloat, style: Int }
    private static let made = Locked<[Key: TableLayout]>([:])
    private static let sizes = Locked<[CellKey: CGFloat]>([:])

    /// The table of `b`: `width` wide at most, unless its words don't fit;
    /// then it's wider and moves sideways. From any thread.
    static func of(_ b: NoteBlock, width: CGFloat, _ style: EditorStyle) -> TableLayout {
        let key = Key(text: b.text, width: width, style: style.serial)
        if let l = made.with({ $0[key] }) { return l }
        let l = TableLayout(b.table ?? TableText(rows: 2, columns: 1), width: width, style)
        made.with { all in
            if all.count > 200 { all.removeAll() }
            all[key] = l
        }
        return l
    }

    private init(_ t: TableText, width: CGFloat, _ style: EditorStyle) {
        table = t
        pad = style.cellPad
        let around = pad.left + pad.right
        /// `width` nil: as wide as the text would like to be (0: its longest word).
        @Sendable func size(_ at: CellIndex, _ width: CGFloat?) -> CGFloat {
            let s = t.cell(at)
            if s.isEmpty { return width == nil || width == 0 ? 0 : style.text(Self.type(at)).lineHeight }
            let key = CellKey(text: s, header: at.row == 0, width: width ?? -1, style: style.serial)
            if let known = Self.sizes.with({ $0[key] }) { return known }
            let text = Self.text(t, at, style)
            let value: CGFloat
            if width == nil {
                value = text.size().width.rounded(.up) + 2
            } else if width == 0 {
                // The longest word, by its letters.
                let u = text.string as NSString
                var best = NSRange(), from = 0
                for i in 0...u.length where i == u.length || u.character(at: i) <= 0x20 {
                    if i - from > best.length { best = NSRange(location: from, length: i - from) }
                    from = i + 1
                }
                value = best.length == 0 ? 0 : min(180, text.attributedSubstring(from: best).size().width.rounded(.up) + 2)
            } else {
                let stack = TextStack()
                stack.set(text, Self.type(at), style, width: width!)
                value = stack.height
            }
            Self.sizes.with { all in
                if all.count > 40000 { all.removeAll() }
                all[key] = value
            }
            return value
        }

        let n = t.columns, rows = t.rows
        /// Sizes of a large table are found on all cores first.
        func ahead(_ width: @escaping @Sendable (Int) -> CGFloat?) {
            guard rows * n > 80 else { return }
            let parts = 24
            DispatchQueue.concurrentPerform(iterations: parts) { p in
                for r in stride(from: p, to: rows, by: parts) { for c in 0..<n { _ = size(CellIndex(r, c), width(c)) } }
            }
        }
        ahead { _ in nil }
        var natural = (0..<n).map { c in max(44, (0..<rows).reduce(0) { max($0, size(CellIndex($1, c), nil)) }) + around }
        let all = natural.reduce(0, +)
        if all > width {
            // Long columns give, short ones stay whole.
            ahead { _ in 0 }
            let least = (0..<n).map { c in min(natural[c], max(44, (0..<rows).reduce(0) { max($0, size(CellIndex($1, c), 0)) }) + around) }
            let sum = least.reduce(0, +)
            if sum > width {
                // No word is cut, and long texts have room to be read.
                natural = zip(natural, least).map { max($1, min($0, 160 + around)).rounded(.up) }
            } else {
                let give = zip(natural, least).map { sqrt($0 - $1) }, total = max(1, give.reduce(0, +))
                var w = zip(least, give).map { $0 + (width - sum) * $1 / total }
                // Nobody gets more than it wants; what is left goes to the others.
                for _ in 0..<4 {
                    var spare: CGFloat = 0
                    for c in 0..<n where w[c] > natural[c] { spare += w[c] - natural[c]; w[c] = natural[c] }
                    let open = (0..<n).filter { w[$0] < natural[$0] }
                    guard spare > 1, !open.isEmpty else { break }
                    for c in open { w[c] += spare / CGFloat(open.count) }
                }
                natural = zip(w, natural).map { min($0, $1).rounded(.down) }
            }
        }
        let widths = natural.map { max(10, $0 - around) }
        ahead { widths[$0] }
        var x: [CGFloat] = [0], y: [CGFloat] = [0]
        for w in natural { x.append(x[x.count - 1] + w) }
        for r in 0..<rows {
            let h = (0..<n).reduce(style.lineHeight) { max($0, size(CellIndex(r, $1), widths[$1])) }
            y.append(y[y.count - 1] + h + pad.top + pad.bottom)
        }
        (xs, ys) = (x, y)
    }

    func cell(_ at: CellIndex) -> CGRect {
        CGRect(x: xs[at.column], y: ys[at.row], width: xs[at.column + 1] - xs[at.column], height: ys[at.row + 1] - ys[at.row])
    }

    /// Where the text of a cell is.
    func text(_ at: CellIndex) -> CGRect { cell(at).inset(by: pad) }

    func fits(_ at: CellIndex) -> CellIndex { CellIndex(min(max(at.row, 0), table.rows - 1), min(max(at.column, 0), table.columns - 1)) }

    /// The cell nearest to a point.
    func index(at p: CGPoint) -> CellIndex {
        fits(CellIndex((ys.lastIndex { $0 <= p.y } ?? 0), (xs.lastIndex { $0 <= p.x } ?? 0)))
    }

    func rows(in y: ClosedRange<CGFloat>) -> Range<Int> {
        let lo = max(0, (ys.lastIndex { $0 <= y.lowerBound } ?? 0)), hi = ys.firstIndex { $0 >= y.upperBound } ?? table.rows
        return lo..<max(lo, min(hi, table.rows))
    }
}
#endif
