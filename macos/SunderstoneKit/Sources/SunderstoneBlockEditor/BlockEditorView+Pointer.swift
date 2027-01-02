// The mouse and fingers: clicks, dragging blocks, the handle on hover.

#if canImport(UIKit)
import SunderstoneBlocks
public import UIKit

struct DragState {
    var range: Range<Int>
    var ghost: UIView
    /// From the pointer to the ghost's origin.
    var grip: CGPoint
    var target: Int
    var depth: Int
}

extension BlockChange {
    var isEmpty: Bool { old.isEmpty && new.isEmpty }
}

extension BlockEditorView: UIGestureRecognizerDelegate {
    func setUpPointer() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        tap.name = "click"
        addGestureRecognizer(tap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        pan.allowedTouchTypes = [UITouch.TouchType.indirectPointer.rawValue as NSNumber]
        pan.allowedScrollTypesMask = []
        pan.delegate = self
        pan.name = "drag"
        addGestureRecognizer(pan)

        let press = UILongPressGestureRecognizer(target: self, action: #selector(dragged(_:)))
        press.allowedTouchTypes = [UITouch.TouchType.direct.rawValue as NSNumber]
        press.minimumPressDuration = 0.35
        press.delegate = self
        press.name = "drag"
        addGestureRecognizer(press)

        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovering(_:))))
        panGestureRecognizer.addTarget(self, action: #selector(userScrolled(_:)))
        setUpTables()
    }

    @objc private func userScrolled(_ g: UIGestureRecognizer) { lastUserScroll = CACurrentMediaTime() }

    public override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === panGestureRecognizer, goesSideways(panGestureRecognizer) { return false }
        if g.name == "sideways" { return goesSideways(g as! UIPanGestureRecognizer) }
        guard g.name == "drag" else { return super.gestureRecognizerShouldBegin(g) }
        let p = g.location(in: self)
        guard let i = block(at: p.y, near: false) else { return false }
        // The name stays where it is; a mouse selects its text.
        if i < document.bodyStart { return !isFixed(i) && document.blocks[i].id != editedID && g is UIPanGestureRecognizer && textFrame(i).insetBy(dx: -20, dy: -style.topMargin).contains(p) }
        // In the block being edited the same movement selects text.
        return document.blocks[i].id != editedID || !textView.frame.insetBy(dx: -4, dy: 0).contains(p)
    }

    public func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool {
        pressed = event.modifierFlags
        return true
    }

    public func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let v = touch.view else { return true }
        if g.name != nil, file(taking: touch) { return false }
        if v.isDescendant(of: panel) || v.isDescendant(of: bar) || foot.map(v.isDescendant) == true { return false }
        if v.isDescendant(of: handle) { return g.name == "drag" }
        // ⌘-click opens a link of the block being edited too.
        if g.name == "click", pressed.contains(.command) && link(at: touch.location(in: self)) != nil || foldMark(at: touch.location(in: self)) != nil { return true }
        return g.name == "drag" || !(v.isDescendant(of: textView) && !textView.isHidden) || repeatsClick(touch.location(in: self))
    }

    public func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        g.name == "click" && other.view?.isDescendant(of: textView) == true
    }

    /// The block at `y`; with `near`, the closest one.
    func block(at y: CGFloat, near: Bool = true) -> Int? {
        guard !rows.isEmpty else { return nil }
        var i = 0
        var lo = 0, hi = rows.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if tops[mid] <= y { i = mid; lo = mid + 1 } else { hi = mid }
        }
        i = document.shown(i)
        let f = frame(i)
        if y >= f.minY, y <= f.maxY { return i }
        guard near else { return nil }
        if y > f.maxY, let next = document.shown(after: i), frame(next).minY - y < y - f.maxY { return next }
        return i
    }

    // MARK: Clicks

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        let p = g.location(in: self)
        if !g.modifierFlags.contains(.shift), let i = foldMark(at: p) {
            lastClick.count = 0
            return turnFold(i, alike: g.modifierFlags.contains(.alternate))
        }
        if repeatsClick(p), editedID != nil {
            lastClick = (CACurrentMediaTime(), p, lastClick.count + 1)
            let count = lastClick.count
            // After the text view's own answer to this click.
            return DispatchQueue.main.async { self.selectMore(at: p, clicks: count) }
        }
        lastClick = (CACurrentMediaTime(), p, 1)
        if !g.modifierFlags.contains(.shift), let link = link(at: p) {
            lastClick.count = 0
            return onOpen(link, g.modifierFlags.contains(.command))
        }
        click(p, extend: g.modifierFlags.contains(.shift))
        shape(at: p)
    }

    private func repeatsClick(_ p: CGPoint) -> Bool {
        lastClick.count > 0 && CACurrentMediaTime() - lastClick.time < 0.4 && hypot(p.x - lastClick.at.x, p.y - lastClick.at.y) < 8
    }

    /// The second click selects the word, the third the whole block.
    private func selectMore(at p: CGPoint, clicks: Int) {
        guard let i = edited else { return }
        if clicks > 2 { return textView.selectedRange = NSRange(location: 0, length: textView.stack.storage.length) }
        let at = character(at: p, in: i, cell: editedCell), t = textView.tokenizer
        guard let q = textView.position(from: textView.beginningOfDocument, offset: at),
              let word = t.rangeEnclosingPosition(q, with: .word, inDirection: .storage(.forward)) ?? t.rangeEnclosingPosition(q, with: .word, inDirection: .storage(.backward)) else { return }
        textView.selectedTextRange = word
    }

    /// An empty block is only there to be written in.
    func hasNothingToPick(_ i: Int) -> Bool { document.blocks[i].type.isEditable && document.blocks[i].text.isEmpty }

    /// Whether a click on block `i` puts the caret in it. The first one only
    /// picks the block; who writes already goes on writing.
    private func clickWrites(_ i: Int) -> Bool {
        let id = document.blocks[i].id
        return !isFixed(i) && (editedID != nil || hasNothingToPick(i) || !isAsleep && place == .blocks(anchor: id, head: id))
    }

    /// The task whose box is meant at `p`. A finger gets 44 points both ways,
    /// more than a row has: to the left, where nothing is, and a little over
    /// and under the row. Between two boxes the nearer one is meant.
    func taskBox(at p: CGPoint) -> Int? {
        let least: CGFloat = UIDevice.current.userInterfaceIdiom == .mac ? 0 : 44
        func middle(_ i: Int) -> CGFloat { frame(i).minY + style.padY + style.lineHeight / 2 }
        func isMeant(_ i: Int) -> Bool {
            guard case .task = document.blocks[i].type else { return false }
            let f = frame(i), end = textFrame(i).minX - 2
            guard p.x < end, p.x > min(f.minX, end - least) else { return false }
            return p.y < max(f.minY + style.lineHeight + 2, middle(i) + least / 2)
        }
        if let i = block(at: p.y), isMeant(i) { return i }
        return [-least / 2, least / 2].compactMap { block(at: p.y + $0) }
            .filter { isMeant($0) && abs(middle($0) - p.y) < least / 2 }
            .min { abs(middle($0) - p.y) < abs(middle($1) - p.y) }
    }

    public func click(_ p: CGPoint, extend: Bool = false) {
        guard let i = block(at: p.y) else { return }
        panel.close()
        goalX = nil
        if !readOnly, !(extend && !isAsleep && place != nil), let t = taskBox(at: p) { return toggleTasks(t..<(t + 1)) }
        // What is written under a folded heading would be in it.
        let b = document.blocks[i], last = document.shown(after: i) == nil && !(document.isFolded(i) && !b.type.isList && canWrite(i))
        if b.type == .frontmatter, p.y <= frame(i).maxY, !readOnly || isLocked {
            go(to: .blocks(anchor: b.id, head: b.id), reveal: false)
            return onProperties()
        }
        if extend, !isAsleep, let place {
            let anchor = if case .blocks(let a, _) = place { a } else { place.id }
            return go(to: .blocks(anchor: anchor, head: b.id), reveal: false)
        }
        // Under the last block: a new paragraph to write in.
        if last, !readOnly, p.y > frame(i).maxY + 12, !(b.type == .paragraph && b.text.isEmpty) {
            let new = NoteBlock(.paragraph), to = Place.text(new.id, 0..<0)
            let end = rows.count
            return show(Edit(change: document.replace(end..<end, with: [new], before: place, after: to), place: to))
        }
        guard clickWrites(i) else { return go(to: .blocks(anchor: b.id, head: b.id), reveal: false) }
        if b.type == .table {
            let t = tableLayout(i), f = frame(i), q = CGPoint(x: p.x - f.minX - style.padX + shift(i), y: p.y - f.minY - style.padY)
            guard q.x >= -8, q.x <= t.width + 8 else { return go(to: .blocks(anchor: b.id, head: b.id), reveal: false) }
            let cell = t.index(at: q), at = character(at: p, in: i, cell: cell)
            return go(to: .cell(b.id, cell, at..<at), reveal: false)
        }
        guard b.type.isEditable else { return go(to: .blocks(anchor: b.id, head: b.id), reveal: false) }
        let at = character(at: p, in: i)
        go(to: .text(b.id, at..<at), reveal: false)
    }

    // MARK: Dragging

    @objc private func dragged(_ g: UIGestureRecognizer) {
        let p = g.location(in: self)
        switch g.state {
        case .began:
            var start = p
            if let pan = g as? UIPanGestureRecognizer { start.y -= pan.translation(in: self).y }
            if let pan = g as? UIPanGestureRecognizer { start.x -= pan.translation(in: self).x }
            guard let i = hovered.flatMap({ handle.isUnder(p) ? document.index(of: $0) : nil }) ?? block(at: start.y) else { return }
            if i < document.bodyStart {
                nameAnchor = character(at: start, in: i)
                selectName(to: p)
            } else {
                beginDrag(i, at: p)
            }
        case .changed: if nameAnchor == nil { moveDrag(p) } else { selectName(to: p) }
        case .ended:
            nameAnchor = nil
            endDrag(drop: true)
        default:
            nameAnchor = nil
            endDrag(drop: false)
        }
    }

    /// A drag over the name selects in it, as it would in any text.
    private func selectName(to p: CGPoint) {
        guard let from = nameAnchor, let i = document.blocks.indices.first else { return }
        let to = character(at: p, in: i)
        go(to: .text(document.blocks[i].id, min(from, to)..<max(from, to)), reveal: false)
    }

    func beginDrag(_ i: Int, at p: CGPoint) {
        guard !readOnly else { return }
        var range = i..<(i + 1)
        if let s = selection, s.contains(i) { range = s.lowerBound..<(s.upperBound + 1) } else { go(to: .blocks(anchor: document.blocks[i].id, head: document.blocks[i].id), reveal: false) }
        guard let body = document.body(range) else { return }
        range = document.withSubtrees(body)
        // A picture of the blocks follows the pointer.
        let shown = range.filter { !rows[$0].hidden && views[document.blocks[$0].id] != nil }
        guard let first = shown.first, let last = shown.last else { return }
        let area = shown.reduce(frame(first)) { $0.union(frame($1)) }
        let image = UIGraphicsImageRenderer(size: CGSize(width: area.width, height: min(area.height, 400))).image { c in
            for j in first...last {
                guard let v = views[document.blocks[j].id] else { continue }
                c.cgContext.saveGState()
                c.cgContext.translateBy(x: v.frame.minX - area.minX, y: v.frame.minY - area.minY)
                style.selection.resolvedColor(with: traitCollection).setFill()
                UIBezierPath(roundedRect: v.bounds, cornerRadius: Corner.mark).fill()
                // A film or a page isn't in the layers themselves.
                if v.file != nil { v.drawHierarchy(in: v.bounds, afterScreenUpdates: false) } else { v.layer.render(in: c.cgContext) }
                c.cgContext.restoreGState()
            }
        }
        let ghost = UIImageView(image: image)
        ghost.frame = CGRect(origin: area.origin, size: image.size)
        ghost.layer.shadowOpacity = 0.25
        ghost.layer.shadowRadius = 10
        ghost.layer.shadowOffset = CGSize(width: 0, height: 4)
        ghost.alpha = 0.92
        addSubview(ghost)
        for j in shown { views[document.blocks[j].id]?.alpha = 0.35 }
        drag = DragState(range: range, ghost: ghost, grip: CGPoint(x: area.minX - p.x, y: area.minY - p.y), target: range.lowerBound, depth: document.blocks[range.lowerBound].depth)
        handle.hide()
        moveDrag(p)
    }

    func moveDrag(_ p: CGPoint) {
        guard var d = drag else { return }
        d.ghost.frame.origin = CGPoint(x: p.x + d.grip.x, y: p.y + d.grip.y)
        // Between which two blocks.
        let i = block(at: p.y) ?? 0, f = frame(i)
        var target = p.y > f.midY ? document.shown(after: i) ?? rows.count : i
        if target > d.range.lowerBound, target < d.range.upperBound { target = d.range.lowerBound }
        target = max(target, document.textStart)
        // How deep: between what is under and what can be over it.
        let moved = document.blocks[d.range.lowerBound]
        var depth = 0
        if moved.type.isList {
            var above = document.shown(before: target) ?? -1
            if d.range.contains(above) { above = document.shown(before: d.range.lowerBound) ?? -1 }
            var below = target
            if d.range.contains(below) { below = d.range.upperBound }
            let most = above >= 0 && (document.blocks[above].type.isList || document.blocks[above].depth > 0) ? document.blocks[above].depth + (document.blocks[above].type.isList ? 1 : 0) : 0
            let least = below < rows.count ? min(document.blocks[below].depth, most) : 0
            let wanted = Int(((p.x + d.grip.x - frame(0).minX + CGFloat(document.blocks[0].depth) * style.indentStep) / style.indentStep).rounded())
            depth = min(max(wanted, least), most)
        }
        d.target = target
        d.depth = depth
        drag = d
        let y = target < rows.count ? (target == 0 ? tops[0] - 3 : (frame(target - 1).maxY + tops[target]) / 2) : frame(document.shown(rows.count - 1)).maxY + 3
        let x = frame(0).minX - CGFloat(document.blocks[0].depth) * style.indentStep + CGFloat(depth) * style.indentStep + style.padX
        let line = CGRect(x: x, y: y - 1, width: frame(0).maxX - style.padX - x, height: 2)
        if dropLine.isHidden {
            dropLine.frame = line
            dropLine.isHidden = false
        } else {
            Motion.glide(dropLine, to: line)
        }
        autoscroll(p)
    }

    /// Near the edge of the screen the note moves under the dragged block.
    private func autoscroll(_ p: CGPoint) {
        let top = p.y - bounds.minY - adjustedContentInset.top, bottom = bounds.maxY - adjustedContentInset.bottom - p.y
        let step: CGFloat = top < 40 ? -8 : bottom < 40 ? 8 : 0
        guard step != 0 else { return }
        let y = max(-adjustedContentInset.top, min(contentOffset.y + step, contentSize.height - bounds.height))
        guard y != contentOffset.y else { return }
        let moved = y - contentOffset.y
        scroll(to: y, .user)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
            guard let self, drag != nil, step < 0 ? top < 40 : bottom < 40 else { return }
            moveDrag(CGPoint(x: p.x, y: p.y + moved))
        }
    }

    func endDrag(drop: Bool) {
        guard let d = drag else { return }
        drag = nil
        dropLine.isHidden = true
        let ids = d.range.map { document.blocks[$0].id }
        Motion.fade { d.ghost.alpha = 0 } done: { _ in d.ghost.removeFromSuperview() }
        for id in ids { views[id]?.alpha = 1 }
        guard drop, let change = document.move(d.range, to: d.target, depth: d.depth, place: place) else { return }
        show(change, animated: true)
        changed()
    }

    // MARK: Hover

    @objc private func hovering(_ g: UIHoverGestureRecognizer) {
        guard drag == nil, g.state == .began || g.state == .changed else {
            Pointer.arrow.set()
            pointed = nil
            return handle.hide()
        }
        let p = g.location(in: self)
        shape(at: p)
        hover(p)
    }

    /// The pointer says what a click here does: opens a link, writes, or
    /// picks the block.
    private func shape(at p: CGPoint) {
        if handle.isOver(p) || isOnFile(p) || foldMark(at: p) != nil || panel.isOpen && panel.frame.contains(p) || bar.isShown && bar.frame.contains(p) { Pointer.arrow.set() } else if link(at: p) != nil { Pointer.hand.set() } else if block(at: p.y).map({ (document.blocks[$0].type.isEditable || document.blocks[$0].type == .table) && clickWrites($0) }) ?? false, abs(p.x - frame(0).midX) < column / 2 + 20 { Pointer.text.set() } else { Pointer.arrow.set() }
    }

    func hover(_ p: CGPoint) {
        guard let i = block(at: p.y, near: false), abs(p.x - frame(i).midX) < frame(i).width / 2 + 40 + FoldMark.width else {
            pointed = nil
            return handle.hide()
        }
        hovered = document.blocks[i].id
        guard i >= document.bodyStart, !readOnly else {
            pointed = nil
            return handle.hide()
        }
        pointed = document.canFold(i) ? hovered : nil
        let arrow = if case .callout = document.blocks[i].type { false } else { pointed != nil }
        handle.show(beside: frame(i), line: style.text(document.blocks[i].type).lineHeight, count: selection.map { s in s.contains(i) ? s.count { !rows[$0].hidden } : 1 } ?? 1, arrow: arrow)
    }

    /// The menu of a block (the `…` on its right).
    func blockMenu(at p: CGPoint? = nil) -> UIMenu {
        guard let id = hovered, let i = document.index(of: id) else { return UIMenu() }
        var range = i..<(i + 1)
        if let s = selection, s.contains(i) { range = s.lowerBound..<(s.upperBound + 1) }
        func action(_ title: String, _ icon: String, _ body: @escaping (BlockEditorView, Range<Int>) -> Void) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: icon)) { [weak self] _ in if let self { body(self, range) } }
        }
        func to(_ title: String, _ icon: String, _ type: BlockType) -> UIAction { action(title, icon) { e, r in e.show(e.document.convert(r, to: type, before: e.place)) } }
        // The name is only words.
        if range.upperBound <= document.bodyStart {
            return UIMenu(children: [action(tr("Скопировать"), "doc.on.doc") { e, r in e.copyBlocks(r) }])
        }
        let kinds = UIMenu(title: tr("Превратить в"), image: UIImage(systemName: "arrow.triangle.2.circlepath"), children: [
            to(tr("Текст"), "text.alignleft", .paragraph), to(tr("Заголовок 1"), "textformat.size.larger", .heading(1)), to(tr("Заголовок 2"), "textformat.size", .heading(2)), to(tr("Заголовок 3"), "textformat.size.smaller", .heading(3)),
            to(tr("Список"), "list.bullet", .bullet), to(tr("Нумерованный список"), "list.number", .ordered), to(tr("Задача"), "checkmark.circle", .task(" ")), to(tr("Цитата"), "text.quote", .quote),
        ])
        if document.blocks[i].type == .table, range.count == 1 {
            let here = editedID == id ? editedCell : nil
            func item(_ a: TableAction) -> UIAction { UIAction(title: a.title, image: UIImage(systemName: a.icon)) { [weak self] _ in self?.run(a, i, at: here) } }
            return UIMenu(children: [
                UIMenu(options: .displayInline, children: [item(.rowBelow), item(.rowAbove), item(.columnRight), item(.columnLeft)]),
                UIMenu(options: .displayInline, children: [item(.rowUp), item(.rowDown), item(.columnBack), item(.columnForward)]),
                UIMenu(title: tr("Выравнивание столбца"), image: UIImage(systemName: "text.aligncenter"), children: [item(.left), item(.center), item(.right)]),
                UIMenu(options: .displayInline, children: [
                    action(tr("Скопировать"), "doc.on.doc") { e, r in e.copyBlocks(r) },
                    action(tr("Дублировать"), "plus.square.on.square") { e, r in e.show(e.document.duplicate(r, before: e.place)) },
                    item(.removeRow), item(.removeColumn),
                    UIAction(title: tr("Удалить таблицу"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                        guard let self else { return }
                        show(document.remove(range, before: place))
                    },
                ]),
            ])
        }
        return UIMenu(children: (range.count == 1 ? fileMenu(i, at: p) : []) + (range.count == 1 || document.isFolded(i) ? foldMenu(i) : []) + [
            kinds,
            action(tr("Скопировать"), "doc.on.doc") { e, r in e.copyBlocks(e.document.withSubtrees(r)) },
            action(tr("Дублировать"), "plus.square.on.square") { e, r in e.show(e.document.duplicate(e.document.withSubtrees(r), before: e.place)) },
            action(tr("Переместить выше"), "arrow.up") { e, r in e.moveBlocks(r, up: true) },
            action(tr("Переместить ниже"), "arrow.down") { e, r in e.moveBlocks(r, up: false) },
            UIAction(title: tr("Удалить"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                guard let self else { return }
                show(document.remove(range, before: place))
            },
        ])
    }
}
#endif
