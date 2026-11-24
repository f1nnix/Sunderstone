#if os(iOS)
// The outline on iOS, as on the Mac (EditorController's "Outline"):
// folding what is under an item (its chevron, the keyboard bar's Outline
// menu, ⌃⌘← ⌃⌘→), focusing one block (a tap on its bullet, ⌃⌘↓ ⌃⌘↑),
// moving blocks with what is under them; the caret stays out of what is
// hidden; folds are kept per note between launches (FoldStore).

import UIKit
import KonijnMarkdown

extension MobileEditorController {
    /// The focused block: its item's line (0-based) and that line's text
    /// (trimmed); nil: the whole note shows.
    public var focusAnchor: (line: Int, text: String)? {
        guard let f = session.focusAnchor, f <= session.storage.length else { return nil }
        let m = model
        let li = m.lineOf(f)
        return (li, m.lineText(li).trimmingCharacters(in: .whitespaces))
    }

    /// The focused block's path: the items above it (outermost first), then
    /// it, each as its line and its text without the marker.
    public var focusPath: [(line: Int, title: String)] {
        guard let (o, i) = session.focusedItem else { return [] }
        let m = model
        return (o.ancestors(i) + [i]).map { j in
            let li = o.items[j].line
            return (li, m.slice(m.line(li).content).trimmingCharacters(in: .whitespaces))
        }
    }

    var selectionRange: Range<Int> {
        let r = textView.selectedRange
        return r.location..<NSMaxRange(r)
    }

    func setCaret(_ at: Int) {
        textView.selectedRange = NSRange(location: min(max(at, 0), session.storage.length), length: 0)
    }

    public func toggleItemFold(start: Int) {
        guard start <= session.storage.length else { return }
        let fold = !session.folded.contains(start)
        session.setFolded(start, fold)
        if fold { keepCaretVisible(item: start) }
        rememberFolds()
        reportHeight()
    }

    /// Focus on the item whose line is `line` (nil: the whole note), as the
    /// user asked (the path above the note).
    public func focus(line: Int?) {
        guard let line else { return setFocus(nil, notify: true) }
        guard line >= 0, line < session.doc.lines.count else { return }
        setFocus(session.doc.lines[line].range.lowerBound, notify: true)
    }

    /// The core's focus (a Back step, a link): the item that was `line`
    /// with `text`, found again (nil: none).
    public func applyFocus(line: Int?, text: String) {
        loadViewIfNeeded()
        guard let line else {
            if session.focusAnchor != nil { setFocus(nil, notify: false) }
            return
        }
        let m = model
        guard let found = TextModel.findItemLine(m, m.outline, line: line, text: text) else {
            if session.focusAnchor != nil { setFocus(nil, notify: false) }
            return
        }
        let start = m.lineRange(found).lowerBound
        guard start != session.focusAnchor else { return }
        setFocus(start, notify: false)
    }

    func setFocus(_ start: Int?, notify: Bool) {
        let old = session.focusAnchor
        session.focusAnchor = start
        session.restyleAll()
        if let start {
            let sel = selectionRange
            if session.isHidden(sel.lowerBound) || sel.lowerBound < start {
                let m = model
                setCaret(m.lineRange(m.lineOf(start)).upperBound)
            }
            textView.setContentOffset(CGPoint(x: 0, y: -textView.adjustedContentInset.top), animated: false)
        }
        reportHeight()
        if notify, old != start { delegate?.editorFocusChanged(self) }
    }

    public func runViewCommand(_ kind: ViewCommand.Kind) {
        let m = model
        let o = m.outline
        let li = m.lineOf(selectionRange.lowerBound)
        let start = { (i: Int) in m.lineRange(o.items[i].line).lowerBound }
        let here = o.atOrAbove(li)
        switch kind {
        case .fold:
            guard let i = here else { return }
            let focusLines = session.outlineView.focusLines
            let shown = { (j: Int) in focusLines?.contains(o.items[j].line) ?? true }
            if o.hasChildren(i), !session.folded.contains(start(i)), start(i) != session.focusAnchor {
                toggleItemFold(start: start(i))
            } else if let p = o.items[i].parent, start(i) != session.focusAnchor, shown(p) {
                setCaret(m.lineRange(o.items[p].contentEnd - 1).upperBound)
                if !session.folded.contains(start(p)) { toggleItemFold(start: start(p)) }
            }
        case .unfold:
            guard let i = here, session.folded.contains(start(i)) else { return }
            toggleItemFold(start: start(i))
        case .foldAll:
            session.folded.formUnion(o.items.indices.filter { o.hasChildren($0) }.map(start))
            session.restyleAll()
            keepCaretVisible()
            rememberFolds()
            reportHeight()
        case .unfoldAll:
            session.folded.subtract(o.items.indices.map(start))
            session.restyleAll()
            rememberFolds()
            reportHeight()
        case .focusIn:
            guard let i = here, start(i) != session.focusAnchor else { return }
            setFocus(start(i), notify: true)
        case .focusOut:
            guard let (fo, fi) = session.focusedItem else { return }
            setFocus(fo.items[fi].parent.map { session.doc.lines[fo.items[$0].line].range.lowerBound }, notify: true)
        }
    }

    /// Move Block Up (-1) / Down (1), its folds going with it.
    public func moveBlock(_ d: Int) {
        guard textView.isEditable else { return }
        let (plan, moves) = model.moveBlock(d)
        if case .none = plan { return }
        session.pendingMoves = moves
        perform(plan)
    }

    /// The caret out of what is folded away: at the end of the folded
    /// item's own text (`item`), else before what hides it.
    func keepCaretVisible(item: Int? = nil) {
        let at = selectionRange.lowerBound
        guard session.isHidden(at) else { return }
        let m = model
        if let item, item <= m.length, let i = m.outline.item(at: m.lineOf(item)) {
            setCaret(m.lineRange(m.outline.items[i].contentEnd - 1).upperBound)
            return
        }
        if let v = session.visibleOffset(at, forward: false) { setCaret(v) }
    }

    /// After the selection moved: out of hidden text (the way it moved), or
    /// the folds around it open (Find, a link); outside the focused block,
    /// the focus goes.
    func keepSelectionVisible(from old: Int) {
        guard !session.hiddenOffsets.isEmpty else { return }
        let r = textView.selectedRange
        guard r.length == 0, session.isHidden(r.location) else { return }
        let m = model
        let li = m.lineOf(r.location)
        let moved = abs(r.location - old) <= (m.lineRange(li).count + 2) * 2
        if moved, let v = session.visibleOffset(r.location, forward: r.location > old) {
            setCaret(v)
            return
        }
        if let lines = session.outlineView.focusLines, !lines.contains(li) { setFocus(nil, notify: true) }
        let o = m.outline
        guard let i = o.atOrAbove(li) else { return }
        var opened = false
        for j in o.ancestors(i) + [i] {
            let s = m.lineRange(o.items[j].line).lowerBound
            if session.folded.contains(s), o.items[j].line != li {
                session.folded.remove(s)
                opened = true
            }
        }
        if opened {
            session.restyleAll()
            rememberFolds()
            reportHeight()
        }
    }

    func rememberFolds() {
        guard let url, !embedded else { return }
        FoldStore.remember(session.folded, of: url, model: model)
    }

    func restoreFolds() {
        guard let url, !embedded else { return }
        let folds = FoldStore.folds(of: url, model: model)
        guard !folds.isEmpty else { return }
        session.folded = folds
        session.restyleAll()
        keepCaretVisible()
    }

    /// The keyboard bar's Outline menu.
    func outlineMenu() -> UIMenu {
        func view(_ kind: ViewCommand.Kind, _ id: String, _ symbol: String) -> UIAction {
            UIAction(title: EditorCommands.viewCommand(id)?.name ?? id, image: UIImage(systemName: symbol)) { [weak self] _ in self?.runViewCommand(kind) }
        }
        return UIMenu(children: [
            UIMenu(options: .displayInline, children: [
                UIAction(title: "Move Block Up", image: UIImage(systemName: "arrow.up")) { [weak self] _ in self?.moveBlock(-1) },
                UIAction(title: "Move Block Down", image: UIImage(systemName: "arrow.down")) { [weak self] _ in self?.moveBlock(1) },
            ]),
            UIMenu(options: .displayInline, children: [
                view(.fold, "outline.fold", "chevron.right"), view(.unfold, "outline.unfold", "chevron.down"),
                view(.foldAll, "outline.fold-all", "rectangle.compress.vertical"), view(.unfoldAll, "outline.unfold-all", "rectangle.expand.vertical"),
            ]),
            UIMenu(options: .displayInline, children: [
                view(.focusIn, "outline.focus", "scope"), view(.focusOut, "outline.unfocus", "arrow.up.left.and.arrow.down.right"),
            ]),
            UIMenu(options: .displayInline, children: [
                UIAction(title: "Convert to Outline", image: UIImage(systemName: "list.bullet.indent")) { [weak self] _ in
                    guard let self else { return }
                    _ = self.perform(self.model.convertToOutline())
                },
            ]),
        ])
    }
}
#endif
