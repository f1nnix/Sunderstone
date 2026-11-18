#if os(iOS)
// Wide tables on iOS: a sideways swipe on a table wider than the column
// scrolls it (the note scrolls up and down as usual), and the caret moved
// into a cell out of view scrolls its table to show it.

public import UIKit

extension MobileEditorController {
    func installTableScroll() {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(tablePanned(_:)))
        pan.delegate = self
        textView.addGestureRecognizer(pan)
        textView.panGestureRecognizer.require(toFail: pan)
        tablePan = pan
    }

    /// The wide table under `point` (in the text view).
    func wideTable(at point: CGPoint) -> EditorLayoutManager.TableExtent? {
        let inset = textView.textContainerInset
        let p = CGPoint(x: point.x - inset.left, y: point.y - inset.top)
        guard let table = session.layout.table(atPoint: p), table.width > session.layout.columnWidth else { return nil }
        return table
    }

    /// Whether the pan starting now is a sideways one over a wide table.
    func tablePanShouldBegin(_ pan: UIPanGestureRecognizer) -> Bool {
        let v = pan.velocity(in: textView)
        guard abs(v.x) > abs(v.y) * 1.2 else { return false }
        return wideTable(at: pan.location(in: textView)) != nil
    }

    @objc func tablePanned(_ pan: UIPanGestureRecognizer) {
        let lm = session.layout
        switch pan.state {
        case .began:
            panTable = wideTable(at: pan.location(in: textView))
            panStart = panTable.map { lm.offset(of: $0) } ?? 0
        case .changed:
            guard let table = panTable else { return }
            if lm.setOffset(panStart - pan.translation(in: textView).x, of: table) { textView.setNeedsDisplay() }
        default:
            panTable = nil
        }
    }

    /// Scroll the table at `ci` by `dx`; its offset after, nil if it isn't a
    /// wide table (scenarios check this).
    @discardableResult
    public func scrollTable(at ci: Int, by dx: CGFloat) -> CGFloat? {
        let lm = session.layout
        guard let table = lm.table(at: ci), table.width > lm.columnWidth else { return nil }
        if lm.setOffset(lm.offset(of: table) + dx, of: table) { textView.setNeedsDisplay() }
        return lm.offset(of: table)
    }

    /// The caret moved: show it if it went into a hidden cell.
    func revealCaretInTable() {
        let r = textView.selectedRange
        guard r.length == 0 else { return }
        let before = session.layout.tableOffsets
        session.layout.reveal(r.location)
        if session.layout.tableOffsets != before { textView.setNeedsDisplay() }
    }
}
#endif
