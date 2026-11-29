// What the fold commands fold, for both editors (spec-editor.md §9.3): list
// items with what is under them and headings with their sections
// (`HeadingFolds`), as line starts in the editor's `folded` set. Folds are
// view state: nothing here changes the text.
//
// Fold (⌃⌘←) at the caret: its item when that has children; from an item
// without children (or one folded already), its parent, the caret moving to
// the end of the parent's text; outside an item, or from a top-level one,
// the heading whose section the caret is in (the heading's own line: that
// heading), and from a folded one the heading above it, the caret moving to
// the heading. Unfold (⌃⌘→): the caret's folded item, or the folded heading
// it is on. Fold All / Unfold All: every item and heading.

import Foundation
import KonijnMarkdown

extension TextModel {
    /// What Fold folds at the caret: the line start to fold, and where the
    /// caret goes first (nil: it stays); nil when nothing folds.
    /// `focus`: the focused item's line start; `focusLines`: its lines.
    public func foldTarget(folded: Set<Int>, focus: Int?, focusLines: Range<Int>?) -> (start: Int, caret: Int?)? {
        let o = outline
        let li = lineOf(selection.range.lowerBound)
        let start = { (i: Int) in self.lineRange(o.items[i].line).lowerBound }
        if let i = o.atOrAbove(li) {
            let shown = { (j: Int) in focusLines?.contains(o.items[j].line) ?? true }
            if o.hasChildren(i), !folded.contains(start(i)), start(i) != focus {
                return (start(i), nil)
            }
            if let p = o.items[i].parent, start(i) != focus, shown(p) {
                return (start(p), lineRange(o.items[p].contentEnd - 1).upperBound)
            }
        }
        // Headings show only with no block focused.
        guard focus == nil else { return nil }
        var h: Int? = HeadingFolds.isHeading(doc, li) ? li : HeadingFolds.heading(above: li, doc)
        while let hh = h {
            if HeadingFolds.section(doc, hh) != nil, !folded.contains(lineRange(hh).lowerBound) {
                return (lineRange(hh).lowerBound, hh == li ? nil : lineRange(hh).upperBound)
            }
            h = HeadingFolds.heading(above: hh, doc)
        }
        return nil
    }

    /// What Unfold opens at the caret: the folded item it is in, or the
    /// folded heading it is on.
    public func unfoldTarget(folded: Set<Int>) -> Int? {
        let o = outline
        let li = lineOf(selection.range.lowerBound)
        if let i = o.atOrAbove(li), folded.contains(lineRange(o.items[i].line).lowerBound) {
            return lineRange(o.items[i].line).lowerBound
        }
        if HeadingFolds.isHeading(doc, li), folded.contains(lineRange(li).lowerBound) { return lineRange(li).lowerBound }
        return nil
    }

    /// Every item with children and every heading with a section (Fold All).
    public var foldableStarts: [Int] {
        let o = outline
        let items = o.items.indices.filter { o.hasChildren($0) }.map { lineRange(o.items[$0].line).lowerBound }
        let headings = (0..<lineCount).filter { HeadingFolds.section(doc, $0) != nil }.map { lineRange($0).lowerBound }
        return items + headings
    }

    /// Every item's and heading's line start (Unfold All).
    public var foldStarts: [Int] {
        let items = outline.items.map { lineRange($0.line).lowerBound }
        let headings = (0..<lineCount).filter { HeadingFolds.isHeading(doc, $0) }.map { lineRange($0).lowerBound }
        return items + headings
    }

    /// Whether line `li` is an item with children or a heading with a
    /// section (what can fold).
    public func canFold(line li: Int) -> Bool {
        let o = outline
        if let i = o.item(at: li) { return o.hasChildren(i) }
        return HeadingFolds.section(doc, li) != nil
    }
}

extension EditorSession {
    /// The folded headings whose sections line `li` is in, as line starts.
    func headingFolds(around li: Int) -> [Int] {
        outlineView.foldedHeadings.filter { h in HeadingFolds.section(doc, h)?.contains(li) == true }
            .map { doc.lines[$0].range.lowerBound }
    }

    /// Return at the end of a folded heading (the caret at `offset`): its
    /// section opens first, so the new line shows. Whether it opened one.
    public func openHeadingFold(endingAt offset: Int) -> Bool {
        guard let li = outlineView.foldedHeadings.first(where: { $0 < doc.lines.count && doc.lines[$0].range.upperBound == offset }) else { return false }
        setFolded(doc.lines[li].range.lowerBound, false)
        return true
    }
}
