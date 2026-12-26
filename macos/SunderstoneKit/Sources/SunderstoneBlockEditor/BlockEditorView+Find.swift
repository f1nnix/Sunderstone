// Finding in the note: every place is lit, the current one brighter.

#if canImport(UIKit)
import SunderstoneBlocks
public import UIKit

struct FoundPlace: Hashable {
    var block: NoteBlock.ID
    var cell: CellIndex?
    var range: Range<Int>
}

extension BlockEditorView {
    /// Looks for `text` (any case; `ё` is `е`) and shows the first place at
    /// or below the top of the screen. Returns how many there are.
    @discardableResult
    public func find(_ text: String) -> Int {
        let old = finding.places.indices.contains(finding.current) ? finding.places[finding.current] : nil
        finding.text = text
        search()
        guard !finding.places.isEmpty else { return 0 }
        let top = topBlock
        finding.current = old.flatMap { o in finding.places.firstIndex { $0.block == o.block && $0.cell == o.cell && $0.range.lowerBound == o.range.lowerBound } }
            ?? finding.places.firstIndex { (document.index(of: $0.block) ?? 0) >= top } ?? 0
        showFound()
        return finding.places.count
    }

    /// The current place, from 1; 0 when nothing is found.
    public var foundNumber: Int { finding.places.isEmpty ? 0 : finding.current + 1 }

    public var foundCount: Int { finding.places.count }

    public func findNext(_ by: Int = 1) {
        guard !finding.places.isEmpty else { return }
        finding.current = (finding.current + by + finding.places.count) % finding.places.count
        showFound()
    }

    /// Closes the search; the caret goes to the place shown.
    public func endFind(goThere: Bool = true) {
        let last = finding.places.indices.contains(finding.current) ? finding.places[finding.current] : nil
        if !goThere { foldBack(but: nil) }
        finding = Finding()
        placeFound()
        guard goThere, let last, let i = document.index(of: last.block) else { return }
        if let cell = last.cell { go(to: .cell(last.block, cell, last.range)) } else if document.blocks[i].type.isEditable { go(to: .text(last.block, last.range)) } else { go(to: .blocks(anchor: last.block, head: last.block)) }
    }

    /// Puts `new` over the current place, or over all.
    public func replaceFound(with new: String, all: Bool) {
        guard !finding.places.isEmpty, !readOnly else { return }
        let list = all ? finding.places : [finding.places[finding.current]]
        document.endTyping()
        if place != nil { stopEditing(); place = nil; paintSelection() }
        // From the end, so that places before stay right; one undo step for all.
        let touched = Set(list.map(\.block)).compactMap(document.index(of:)).sorted()
        guard let lo = touched.first, let hi = touched.last else { return }
        var blocks = Array(document.blocks[lo...hi])
        for f in list.reversed() {
            guard let n = blocks.firstIndex(where: { $0.id == f.block }) else { continue }
            var b = blocks[n]
            if let cell = f.cell, let t = b.table {
                b.setCell(cell, NoteBlock.parsedCell(t.cell(cell)).text.replacing(f.range, with: RichText(new)))
            } else if b.type.isRich {
                b.setRich(b.parsed.text.replacing(f.range, with: RichText(new)))
            } else {
                b.setText(RichText(b.text).replacing(f.range, with: RichText(new)).string)
            }
            blocks[n] = b
        }
        show(document.replace(lo..<(hi + 1), with: blocks, before: nil, after: nil), animated: true)
        changed()
        let next = finding.current
        search()
        finding.current = finding.places.isEmpty ? 0 : min(next, finding.places.count - 1)
        if finding.places.isEmpty { placeFound() } else { showFound() }
    }

    func search() {
        finding.places = []
        finding.version = document.version
        let want = finding.text.replacingOccurrences(of: "ё", with: "е").replacingOccurrences(of: "Ё", with: "е")
        guard !want.isEmpty else { return }
        func look(_ text: String, _ id: NoteBlock.ID, _ cell: CellIndex?) {
            let s = text.replacingOccurrences(of: "ё", with: "е").replacingOccurrences(of: "Ё", with: "Е") as NSString
            var from = 0
            while from < s.length {
                let r = s.range(of: want, options: .caseInsensitive, range: NSRange(location: from, length: s.length - from))
                guard r.location != NSNotFound, r.length > 0 else { return }
                finding.places.append(FoundPlace(block: id, cell: cell, range: r.location..<(r.location + r.length)))
                from = r.location + r.length
            }
        }
        for b in document.blocks.dropFirst(document.bodyStart) {
            if b.type == .table, let t = b.table {
                for r in 0..<t.rows { for c in 0..<t.columns { look(NoteBlock.parsedCell(t.cell(CellIndex(r, c))).text.string, b.id, CellIndex(r, c)) } }
            } else if b.type.isEditable {
                look(b.parsed.text.string, b.id, nil)
            }
        }
    }

    private func showFound() {
        let f = finding.places[finding.current]
        guard let i = document.index(of: f.block) else { return }
        foldBack(but: i)
        measure(max(0, i - 8)..<min(rows.count, i + 40))
        if let cell = f.cell { showCell(i, cell) }
        reveal(rects(f).first ?? frame(i))
        placeFound()
    }

    /// What was opened only to show a place is folded again when the next
    /// one is somewhere else.
    private func foldBack(but i: Int?) {
        let was = finding.opened
        refold { d in
            let before = d.folds
            d.fold(was.compactMap(d.index(of:)))
            if let i { d.unfold(toShow: i) }
            finding.opened = before.union(was).subtracting(d.folds)
            return d.folds != before
        }
    }

    private func rects(_ f: FoundPlace) -> [CGRect] {
        guard let i = document.index(of: f.block), !rows[i].hidden, canWrite(i) || !document.isFolded(i) else { return [] }
        let b = document.blocks[i], at = textFrame(i, f.cell)
        let stack: TextStack
        if editedID == b.id, editedCell == f.cell { stack = textView.stack } else if f.cell == nil, let s = views[b.id]?.stack { stack = s } else if let cell = f.cell, let s = views[b.id]?.cell(cell) { stack = s } else {
            stack = TextStack()
            if let cell = f.cell { stack.set(TableLayout.text(tableLayout(i).table, cell, style), TableLayout.type(cell), style, width: at.width) } else { stack.set(BlockText.make(b, style), b.type, style, width: at.width) }
        }
        guard f.range.upperBound <= stack.storage.length else { return [] }
        _ = stack.height
        var out: [CGRect] = []
        stack.manager.enumerateEnclosingRects(forGlyphRange: stack.manager.glyphRange(forCharacterRange: NSRange(f.range), actualCharacterRange: nil), withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: stack.container) { r, _ in
            out.append(r.offsetBy(dx: at.minX, dy: at.minY).insetBy(dx: -1.5, dy: 2))
        }
        return out
    }

    /// Lights for the places on screen.
    func placeFound() {
        guard !finding.places.isEmpty || !foundViews.isEmpty else { return }
        if finding.version != document.version { search() }
        let shown = Set(views.keys)
        var n = 0
        for (k, f) in finding.places.enumerated() where shown.contains(f.block) {
            for r in rects(f) {
                let v: UIView
                if n < foundViews.count { v = foundViews[n] } else {
                    v = UIView()
                    v.isUserInteractionEnabled = false
                    v.layer.round(Corner.mark)
                    foundViews.append(v)
                    insertSubview(v, at: 0)
                }
                n += 1
                v.isHidden = false
                v.frame = r
                v.backgroundColor = k == finding.current ? UIColor.systemOrange.withAlphaComponent(0.55) : style.highlight
            }
        }
        for v in foundViews[n...] { v.isHidden = true }
    }
}

struct Finding {
    var text = ""
    var places: [FoundPlace] = []
    var current = 0
    var version = -1
    /// Folded blocks opened to show a place.
    var opened: Set<NoteBlock.ID> = []
}
#endif
