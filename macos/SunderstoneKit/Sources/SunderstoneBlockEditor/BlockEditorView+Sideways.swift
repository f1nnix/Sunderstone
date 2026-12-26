// Tables wider than the column: they move sideways under a finger or the
// wheel, and by themselves to the cell the caret goes to.

#if canImport(UIKit)
import SunderstoneBlocks
import UIKit

extension BlockEditorView {
    func setUpTables() {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(movedSideways(_:)))
        pan.allowedTouchTypes = [UITouch.TouchType.direct.rawValue as NSNumber]
        pan.allowedScrollTypesMask = .all
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        pan.name = "sideways"
        addGestureRecognizer(pan)
    }

    /// How much of the table doesn't fit.
    private func room(_ i: Int) -> CGFloat {
        guard document.blocks[i].type == .table else { return 0 }
        return max(0, tableLayout(i).width - (frame(i).width - 2 * style.padX))
    }

    func shift(_ i: Int) -> CGFloat {
        guard let s = shifts[document.blocks[i].id] else { return 0 }
        return min(s, room(i))
    }

    func setShift(_ i: Int, _ to: CGFloat) {
        let id = document.blocks[i].id
        shifts[id] = min(max(0, to), room(i))
        let x = shift(i)
        views[id]?.shift = x
        if editedID == id, let at = editedCell {
            textView.frame = textFrame(i, at)
            maskEdited(i)
            placeCaret(.settle)
        }
        placeFound()
    }

    /// The text of the edited cell ends where the table is cut.
    func maskEdited(_ i: Int) {
        guard editedCell != nil, room(i) > 0 else {
            if textView.layer.mask != nil { textView.layer.mask = nil }
            return
        }
        let f = textView.frame, clip = frame(i)
        guard f.minX < clip.minX || f.maxX > clip.maxX else {
            if textView.layer.mask != nil { textView.layer.mask = nil }
            return
        }
        let mask = textView.layer.mask ?? CALayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.backgroundColor = UIColor.black.cgColor
        mask.frame = CGRect(x: clip.minX - f.minX, y: -20, width: clip.width, height: f.height + 40)
        if textView.layer.mask == nil { textView.layer.mask = mask }
        CATransaction.commit()
    }

    /// Moves the table until the whole cell is seen.
    func showCell(_ i: Int, _ at: CellIndex) {
        guard room(i) > 0 else { return }
        let t = tableLayout(i), c = t.cell(t.fits(at)), width = frame(i).width - 2 * style.padX, now = shift(i)
        var to = now
        if c.maxX > now + width { to = c.maxX - width }
        if c.minX < to { to = c.minX }
        guard to != now else { return }
        let i = i
        Motion.move { self.setShift(i, to) }
    }

    func goesSideways(_ g: UIPanGestureRecognizer) -> Bool {
        let v = g.velocity(in: self), t = g.translation(in: self)
        guard abs(v.x) > abs(v.y) || (v == .zero && abs(t.x) > abs(t.y)), let i = block(at: g.location(in: self).y, near: false) else { return false }
        return room(i) > 0
    }

    /// A wheel with steps begins and ends at once, so each state moves the table.
    private func follow(_ g: UIPanGestureRecognizer) {
        guard let s = sideways, let i = document.index(of: s.id) else { return }
        UIView.performWithoutAnimation { setShift(i, s.from - g.translation(in: self).x) }
    }

    @objc private func movedSideways(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            guard let i = block(at: g.location(in: self).y, near: false) else { return }
            sideways = (document.blocks[i].id, shift(i))
            follow(g)
        case .changed: follow(g)
        case .ended:
            guard let s = sideways, let i = document.index(of: s.id) else { return }
            follow(g)
            sideways = nil
            let v = -g.velocity(in: self).x
            guard abs(v) > 60, !Motion.still else { return }
            // It rolls on a little, as everything that is scrolled.
            UIView.animate(withDuration: 0.55, delay: 0, options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]) { self.setShift(i, self.shift(i) + v * 0.16) }
        default: sideways = nil
        }
    }
}
#endif
