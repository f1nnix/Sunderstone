#if os(macOS)
// The editor's NSTextView: native text input, selection, scrolling and find,
// with Konijn's editing rules on top (docs/spec-editor.md §3–4).

public import AppKit
import KonijnMarkdown

/// What a key does in block mode.
public enum BlockKey: Sendable {
    case up, down, extendUp, extendDown, first, last, all
    /// ← folds (or selects the parent), → unfolds.
    case left, right
    case indent, outdent, delete, paste
    /// Return or Escape: edit the block. `leave`: block mode ends where the
    /// selection is (a click).
    case edit, leave
}

@MainActor
public protocol EditorTextViewDelegate: AnyObject {
    /// The text model now (text, parse, selection).
    func model(for view: EditorTextView) -> TextModel
    var editOptions: EditOptions { get }
    var isReading: Bool { get }
    func openLink(_ target: LinkTarget.Kind)
    func toggleFold(header: Int)
    /// A list item's or a heading's chevron: fold or unfold what is under it.
    func toggleItemFold(start: Int)
    /// Marks hang in the margin (spec-editor.md §2.3).
    var hangsMarks: Bool { get }
    /// Return at a folded heading's end (`offset`): its section opens first.
    func openHeadingFold(endingAt offset: Int)
    /// A list item's bullet: show that block alone.
    func focusItem(start: Int)
    /// Fold, unfold, focus in or out (menus and keys).
    func runViewCommand(_ kind: ViewCommand.Kind)
    /// Block mode (spec-editor.md §9.6): keys act on whole blocks.
    var blockMode: Bool { get }
    func enterBlockMode()
    func blockKey(_ key: BlockKey)
    /// A block moved (Move Item Up / Down): which old ranges move by how
    /// much, just before the edit goes in.
    func blocksMoving(_ moves: [(from: Range<Int>, by: Int)])
    /// Files or a picture pasted or dropped, to land at `range` once the
    /// host has put them in the vault; `fallback` goes in instead if
    /// nothing could be attached; `cleanup` (a temporary folder) is removed
    /// once the answer is in. False: no answer will come (no vault).
    func attach(_ items: [PastedItem], at range: NSRange, fallback: String?, cleanup: URL?) -> Bool
    /// The wiki-link completion popup, if open, gets the keys first.
    func completionHandles(_ selector: Selector) -> Bool
    /// Edits that work in Reading view too, without scrolling (checkboxes).
    func applyEdits(_ edits: [TextEdit], selection: Selection?)
    func appearanceChanged()
    /// The text view got or lost the keyboard.
    func focusChanged()
}

@MainActor
public final class EditorTextView: NSTextView {
    public weak var editor: (any EditorTextViewDelegate)?
    public var style = EditorStyle()
    /// Readable line length on.
    public var readable = true
    /// An inspector pane's text (`EditorController(embedded: true)`): the
    /// column is the view's width less these margins, and there is no
    /// overscroll; the view grows with its text.
    public var sideMargins: (leading: CGFloat, trailing: CGFloat)?
    /// Items the host adds at the top of the context menu for a click at a
    /// character.
    public var contextMenuItems: ((Int) -> [NSMenuItem])?

    var layoutManagerTK: EditorLayoutManager { layoutManager as! EditorLayoutManager }

    // Markdown is plain text: `--` stays two hyphens (a table's rule needs
    // them), quotes stay straight and nothing is replaced as you type,
    // whatever was asked (the context menu has no Substitutions).
    public override var isAutomaticDashSubstitutionEnabled: Bool { get { false } set {} }
    public override var isAutomaticQuoteSubstitutionEnabled: Bool { get { false } set {} }
    public override var isAutomaticTextReplacementEnabled: Bool { get { false } set {} }
    private static let substitutions: Set<Selector?> = [
        #selector(NSTextView.orderFrontSubstitutionsPanel(_:)),
        #selector(NSTextView.toggleAutomaticDashSubstitution(_:)),
        #selector(NSTextView.toggleAutomaticQuoteSubstitution(_:)),
    ]

    // MARK: - Geometry

    /// The text column's x and width for the current bounds.
    public var column: (x: CGFloat, width: CGFloat) {
        let available = bounds.width
        if let m = sideMargins {
            return (m.leading, max(available - m.leading - m.trailing, 60))
        }
        // The marks hang left of the column: room for them on the left.
        let maxWidth = readable ? style.readableWidth : .greatestFiniteMagnitude
        let margin = EditorStyle.hangMargin
        let width = max(min(available - margin - 20, maxWidth), 160)
        let x = max(((available - width) / 2).rounded(), min(margin, max(available - width, 16)))
        return (x, width)
    }

    public override var textContainerOrigin: NSPoint {
        NSPoint(x: column.x, y: style.topInset)
    }

    /// Below the last line: 40% of the viewport to scroll into.
    var bottomOverscroll: CGFloat {
        if sideMargins != nil { return 0 }
        return ((enclosingScrollView?.contentSize.height ?? 600) * 0.4).rounded()
    }

    /// The space above the first line and below the last, as an inset the
    /// text view sizes itself with (never forcing layout from a frame
    /// change, which TextKit may be in the middle of): half of the total
    /// each side, with `textContainerOrigin` putting the top where it goes.
    public func updateInsets() {
        let h = ((style.topInset + bottomOverscroll) / 2).rounded()
        if textContainerInset.height != h { textContainerInset = NSSize(width: 0, height: h) }
        let visible = sideMargins != nil ? 0 : enclosingScrollView?.contentSize.height ?? 0
        if minSize.height != visible { minSize = NSSize(width: 0, height: visible) }
    }

    public override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        if widthChanged { updateContainerWidth() }
    }

    public func updateContainerWidth() {
        guard let tc = textContainer else { return }
        let width = column.width
        if tc.size.width != width {
            tc.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        }
        layoutManagerTK.containerOrigin = textContainerOrigin
        updateInsets()
        needsDisplay = true
    }

    // MARK: - Applying commands

    public var model: TextModel? { editor?.model(for: self) }

    /// Set while `perform` applies a plan (its selection changes are its own).
    public internal(set) var isApplyingPlan = false

    /// Do what a command planned.
    @discardableResult
    public func perform(_ plan: EditPlan, scroll: Bool = true) -> Bool {
        isApplyingPlan = true
        defer { isApplyingPlan = false }
        switch plan {
        case .none:
            return true
        case let .select(sel):
            select(sel)
            if scroll { scrollRangeToVisible(selectedRange()) }
            return true
        case let .edit(edits, sel, kind):
            guard !edits.isEmpty else {
                select(sel)
                return true
            }
            let sorted = edits.sorted { $0.range.lowerBound < $1.range.lowerBound }
            let ranges = sorted.map { NSValue(range: NSRange(location: $0.range.lowerBound, length: $0.range.count)) }
            let strings = sorted.map(\.text)
            if kind == .other { breakUndoCoalescing() }
            guard shouldChangeText(inRanges: ranges, replacementStrings: strings), let storage = textStorage else { return false }
            pendingSelection = sel
            storage.beginEditing()
            for e in sorted.reversed() {
                storage.replaceCharacters(in: NSRange(location: e.range.lowerBound, length: e.range.count), with: e.text)
            }
            storage.endEditing()
            didChangeText()
            pendingSelection = nil
            select(sel)
            if kind == .other { breakUndoCoalescing() }
            if scroll { scrollRangeToVisible(selectedRange()) }
            return true
        }
    }

    /// The selection the next text change ends with (for styling during it).
    public var pendingSelection: Selection?

    public func select(_ sel: Selection) {
        let len = (string as NSString).length
        let a = min(max(sel.anchor, 0), len), h = min(max(sel.head, 0), len)
        let r = NSRange(location: min(a, h), length: abs(a - h))
        // Keep the head where the caret is drawn: affinity follows direction.
        setSelectedRange(r, affinity: h < a ? .upstream : .downstream, stillSelecting: false)
    }

    var currentSelection: Selection {
        let r = selectedRange()
        // NSTextView keeps no anchor; extending uses its own state.
        return selectionAffinity == .upstream && r.length > 0
            ? Selection(NSMaxRange(r), r.location)
            : Selection(r.location, NSMaxRange(r))
    }

    func run(_ make: (TextModel, EditOptions) -> EditPlan) {
        guard var m = model, let options = editor?.editOptions else { return }
        m.selection = currentSelection
        perform(make(m, options))
    }

    var editingAllowed: Bool { isEditable && !(editor?.isReading ?? false) }

    // MARK: - Typing

    public override func insertText(_ string: Any, replacementRange: NSRange) {
        // Block mode: typing doesn't replace the blocks.
        if editor?.blockMode == true, !hasMarkedText() { return }
        typeText(string, replacementRange: replacementRange)
        // Typing in a `[[` link opens the note list.
        if editingAllowed, !hasMarkedText() { showLinkCompletion() }
    }

    func typeText(_ string: Any, replacementRange: NSRange) {
        // Key presses (not IME commits or explicit replacements) get auto-pairs.
        if !hasMarkedText(), replacementRange.location == NSNotFound, editingAllowed,
           let s = (string as? String) ?? (string as? NSAttributedString)?.string,
           var m = model, let o = editor?.editOptions {
            m.selection = currentSelection
            let plan = m.type(s, options: o)
            // Plain typing and pair insertions go through the text system, so
            // consecutive typing undoes as one step, as everywhere on the Mac.
            if case let .edit(edits, sel, .typing) = plan, edits.count == 1, edits[0].range == m.selection.range,
               sel.isEmpty, sel.head >= edits[0].range.lowerBound, sel.head <= edits[0].range.lowerBound + edits[0].text.utf16.count {
                let caret = sel.head
                pendingSelection = sel
                super.insertText(edits[0].text, replacementRange: NSRange(location: NSNotFound, length: 0))
                pendingSelection = nil
                if selectedRange().location != caret { setSelectedRange(NSRange(location: caret, length: 0)) }
                return
            }
            perform(plan)
            return
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    public override func insertNewline(_ sender: Any?) {
        if editor?.completionHandles(#selector(insertNewline(_:))) == true { return }
        if let e = editor, e.blockMode { return e.blockKey(.edit) }
        guard editingAllowed else { return }
        // At a folded heading's end: its section opens, so the new line shows.
        if selectedRange().length == 0 { editor?.openHeadingFold(endingAt: selectedRange().location) }
        if NSApp.currentEvent?.modifierFlags.contains(.shift) == true, NSApp.currentEvent?.type == .keyDown {
            run { m, _ in m.softNewline() }
            return
        }
        run { m, o in m.newline(options: o) }
    }

    public override func insertLineBreak(_ sender: Any?) {
        guard editingAllowed else { return }
        run { m, _ in m.softNewline() }
    }

    public override func insertTab(_ sender: Any?) {
        if editor?.completionHandles(#selector(insertTab(_:))) == true { return }
        if let e = editor, e.blockMode { return e.blockKey(.indent) }
        guard editingAllowed else { return }
        run { m, o in m.tab(options: o) }
    }

    public override func insertBacktab(_ sender: Any?) {
        if let e = editor, e.blockMode { return e.blockKey(.outdent) }
        guard editingAllowed else { return }
        run { m, o in m.shiftTab(options: o) }
    }

    public override func deleteBackward(_ sender: Any?) {
        if let e = editor, e.blockMode { return e.blockKey(.delete) }
        guard editingAllowed else { return }
        if hasMarkedText() { return super.deleteBackward(sender) }
        run { m, o in m.backspace(options: o) }
    }

    public override func deleteForward(_ sender: Any?) {
        if let e = editor, e.blockMode { return e.blockKey(.delete) }
        guard editingAllowed else { return }
        run { m, o in m.deleteForward(options: o) }
    }

    public override func deleteWordBackward(_ sender: Any?) {
        guard editingAllowed else { return }
        run { m, _ in m.deleteWordLeft() }
    }

    public override func deleteWordForward(_ sender: Any?) {
        guard editingAllowed else { return }
        run { m, _ in m.deleteWordRight() }
    }

    public override func deleteToBeginningOfLine(_ sender: Any?) {
        guard editingAllowed else { return }
        let rowStart = rowEdgeStart(selectedRange().location, intoMarks: true)
        run { m, _ in m.deleteToLineStart(rowStart: rowStart) }
    }

    public override func deleteToEndOfLine(_ sender: Any?) {
        guard editingAllowed else { return }
        run { m, _ in m.deleteToLineEnd() }
    }

    public override func deleteToEndOfParagraph(_ sender: Any?) {
        deleteToEndOfLine(sender)
    }

    public override func cancelOperation(_ sender: Any?) {
        if editor?.completionHandles(#selector(cancelOperation(_:))) == true { return }
        // Escape: the caret's block is selected (block mode); again, back
        // to editing it.
        guard let e = editor else { return }
        if e.blockMode { e.blockKey(.edit) } else { e.enterBlockMode() }
    }

    /// Escape and ⌥⎋ open NSTextView's word completion; not here.
    public override func complete(_ sender: Any?) {
        cancelOperation(sender)
    }

    public override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { editor?.focusChanged() }
        return ok
    }

    public override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { editor?.focusChanged() }
        return ok
    }

    /// Light ↔ dark: the colours the styler picked per appearance.
    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        editor?.appearanceChanged()
    }

    /// Edit ▸ Spelling ▸ Check Spelling While Typing is remembered.
    public override func toggleContinuousSpellChecking(_ sender: Any?) {
        super.toggleContinuousSpellChecking(sender)
        UserDefaults.standard.set(isContinuousSpellCheckingEnabled, forKey: "KonijnSpellChecking")
    }

    // MARK: - IME

    /// The range shown as being composed (an input method's marked text).
    var shownMarked: NSRange?

    /// Marked text is underlined (1 pt, text colour at 60%) with temporary
    /// attributes, which the styler's restyling of the line can't wipe.
    public override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        showMarked()
    }

    public override func unmarkText() {
        super.unmarkText()
        showMarked()
    }

    func showMarked() {
        guard let lm = layoutManager else { return }
        let len = (string as NSString).length
        if let old = shownMarked, NSMaxRange(old) <= len {
            lm.removeTemporaryAttribute(.underlineStyle, forCharacterRange: old)
            lm.removeTemporaryAttribute(.underlineColor, forCharacterRange: old)
        }
        shownMarked = nil
        let m = markedRange()
        guard hasMarkedText(), m.location != NSNotFound, m.length > 0, NSMaxRange(m) <= len else { return }
        lm.addTemporaryAttributes([.underlineStyle: NSUnderlineStyle.single.rawValue,
                                   .underlineColor: NSColor.textColor.withAlphaComponent(0.6)], forCharacterRange: m)
        shownMarked = m
    }

    // MARK: - Wiki-link completion

    lazy var linkCompletion = LinkCompletion(textView: self)

    /// After a key press typed text: open or refresh the note list.
    func showLinkCompletion() {
        linkCompletion.update(open: true)
    }

    // MARK: - Movement

    public override func moveUp(_ sender: Any?) {
        if editor?.completionHandles(#selector(moveUp(_:))) == true { return }
        if let e = editor, e.blockMode { return e.blockKey(.up) }
        if editor?.isReading == true { return scrollBy(lines: -2) }
        let r = selectedRange()
        if r.length == 0, isOnFirstRow(r.location) {
            setSelectedRange(NSRange(location: 0, length: 0))
            return
        }
        super.moveUp(sender)
    }

    public override func moveDown(_ sender: Any?) {
        if editor?.completionHandles(#selector(moveDown(_:))) == true { return }
        if let e = editor, e.blockMode { return e.blockKey(.down) }
        if editor?.isReading == true { return scrollBy(lines: 2) }
        super.moveDown(sender)
    }

    public override func moveUpAndModifySelection(_ sender: Any?) {
        if let e = editor, e.blockMode { return e.blockKey(.extendUp) }
        super.moveUpAndModifySelection(sender)
    }

    public override func moveDownAndModifySelection(_ sender: Any?) {
        if let e = editor, e.blockMode { return e.blockKey(.extendDown) }
        super.moveDownAndModifySelection(sender)
    }

    public override func moveLeft(_ sender: Any?) {
        if let e = editor, e.blockMode { return e.blockKey(.left) }
        super.moveLeft(sender)
    }

    public override func moveRight(_ sender: Any?) {
        if let e = editor, e.blockMode { return e.blockKey(.right) }
        super.moveRight(sender)
    }

    public override func selectAll(_ sender: Any?) {
        if let e = editor, e.blockMode { return e.blockKey(.all) }
        super.selectAll(sender)
    }

    public override func moveToBeginningOfDocument(_ sender: Any?) {
        if let e = editor, e.blockMode { return e.blockKey(.first) }
        if editor?.isReading == true { return scroll(NSPoint(x: 0, y: 0)) }
        super.moveToBeginningOfDocument(sender)
    }

    public override func moveToEndOfDocument(_ sender: Any?) {
        if let e = editor, e.blockMode { return e.blockKey(.last) }
        if editor?.isReading == true { return scroll(NSPoint(x: 0, y: bounds.height)) }
        super.moveToEndOfDocument(sender)
    }

    /// ⌘← / ⌃A: the visual row's start; pressed again at a list item's
    /// content start, before its marker (which reveals it) — unless the
    /// marks hang in the margin.
    public override func moveToBeginningOfLine(_ sender: Any?) {
        guard model != nil else { return super.moveToBeginningOfLine(sender) }
        setSelectedRange(NSRange(location: rowEdgeStart(selectedRange().location), length: 0))
    }

    /// Where a row starts for ⌘←, ⇧⌘← and ⌘⌫ (the Rust editor's `row_edge`):
    /// the row's first shown character, at least the line start. On a list
    /// item's first row, when the caret is already there, before the whole
    /// prefix — and since the indent stays hidden once the marker shows, nested
    /// items alternate between the marker and the indent.
    /// `intoMarks`: before hanging marks too (⌘⌫ deletes a marker).
    func rowEdgeStart(_ offset: Int, intoMarks: Bool = false) -> Int {
        guard let m = model else { return offset }
        let li = m.lineOf(offset)
        let line = m.lineRange(li)
        let start = max(visualRowStart(offset), line.lowerBound)
        // (Marks that hang in the margin are never stepped into: the text's
        // start is the row's.)
        if editor?.isReading != true, intoMarks || editor?.hangsMarks != true, start == offset, isFirstRowOfLine(offset, lineStart: line.lowerBound),
           let list = m.line(li).list {
            return max(list.prefix.lowerBound, line.lowerBound)
        }
        return start
    }

    public override func moveToLeftEndOfLine(_ sender: Any?) {
        moveToBeginningOfLine(sender)
    }

    public override func moveToBeginningOfLineAndModifySelection(_ sender: Any?) {
        guard model != nil else { return super.moveToBeginningOfLineAndModifySelection(sender) }
        let s = currentSelection
        select(Selection(s.anchor, rowEdgeStart(s.head)))
    }

    public override func moveToLeftEndOfLineAndModifySelection(_ sender: Any?) {
        moveToBeginningOfLineAndModifySelection(sender)
    }

    /// Word moves as the Rust editor makes them: words with letters or digits,
    /// stopping at line edges.
    public override func moveWordLeft(_ sender: Any?) {
        guard let m = model else { return super.moveWordLeft(sender) }
        let r = selectedRange()
        setSelectedRange(NSRange(location: m.wordLeft(r.location), length: 0))
    }

    public override func moveWordRight(_ sender: Any?) {
        guard let m = model else { return super.moveWordRight(sender) }
        let r = selectedRange()
        setSelectedRange(NSRange(location: m.wordRight(NSMaxRange(r)), length: 0))
    }

    public override func moveWordLeftAndModifySelection(_ sender: Any?) {
        guard let m = model else { return super.moveWordLeftAndModifySelection(sender) }
        let s = currentSelection
        select(Selection(s.anchor, m.wordLeft(s.head)))
    }

    public override func moveWordRightAndModifySelection(_ sender: Any?) {
        guard let m = model else { return super.moveWordRightAndModifySelection(sender) }
        let s = currentSelection
        select(Selection(s.anchor, m.wordRight(s.head)))
    }

    public override func moveWordBackward(_ sender: Any?) { moveWordLeft(sender) }
    public override func moveWordForward(_ sender: Any?) { moveWordRight(sender) }

    public override func pageUp(_ sender: Any?) {
        if editor?.isReading == true { return scrollBy(points: -(enclosingScrollView?.contentSize.height ?? 400) * 0.85) }
        super.pageUp(sender)
    }

    public override func pageDown(_ sender: Any?) {
        if editor?.isReading == true { return scrollBy(points: (enclosingScrollView?.contentSize.height ?? 400) * 0.85) }
        super.pageDown(sender)
    }

    func scrollBy(lines: Int) {
        scrollBy(points: CGFloat(lines) * style.lineHeight)
    }

    func scrollBy(points: CGFloat) {
        guard let clip = enclosingScrollView?.contentView else { return }
        var origin = clip.bounds.origin
        origin.y = min(max(origin.y + points, 0), max(bounds.height - clip.bounds.height, 0))
        clip.animator().setBoundsOrigin(origin)
        enclosingScrollView?.reflectScrolledClipView(clip)
    }

    /// The first character of the visual row holding `offset`.
    func visualRowStart(_ offset: Int) -> Int {
        guard let lm = layoutManager, lm.numberOfGlyphs > 0 else { return offset }
        let len = (string as NSString).length
        let gi = lm.glyphIndexForCharacter(at: min(offset, max(len - 1, 0)))
        var range = NSRange()
        _ = lm.lineFragmentRect(forGlyphAt: min(gi, lm.numberOfGlyphs - 1), effectiveRange: &range)
        if offset >= len, len > 0, (string as NSString).character(at: len - 1) == 10 { return len }
        let chars = lm.characterRange(forGlyphRange: range, actualGlyphRange: nil)
        // Skip characters hidden at the row's start (list prefixes, quote
        // marks, an opening `[[`): the row shows from the first one after them.
        var i = chars.location
        let storage = textStorage!
        while i < min(NSMaxRange(chars), len), storage.attribute(.konijnHidden, at: i, effectiveRange: nil) != nil,
              (string as NSString).character(at: i) != 10 {
            i += 1
        }
        return i
    }

    /// Whether `offset` is on the first visual row of its line.
    func isFirstRowOfLine(_ offset: Int, lineStart: Int) -> Bool {
        guard let lm = layoutManager, lm.numberOfGlyphs > 0 else { return true }
        let text = string as NSString
        let len = text.length
        // At the very end: an empty last line, or the last row of the line before.
        if offset >= len, len == 0 || text.character(at: len - 1) == 10 { return true }
        var range = NSRange()
        _ = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: min(offset, len - 1)), effectiveRange: &range)
        return lm.characterRange(forGlyphRange: range, actualGlyphRange: nil).location <= lineStart
    }

    /// No visible row above the caret's row.
    func isOnFirstRow(_ offset: Int) -> Bool {
        guard let lm = layoutManager, let tc = textContainer else { return true }
        let len = (string as NSString).length
        if len == 0 { return true }
        let gi = lm.glyphIndexForCharacter(at: min(offset, len - 1))
        var range = NSRange()
        let frag = offset >= len && lm.extraLineFragmentTextContainer != nil ? lm.extraLineFragmentRect : lm.lineFragmentRect(forGlyphAt: min(gi, max(lm.numberOfGlyphs - 1, 0)), effectiveRange: &range)
        // Any line above with height?
        var above = false
        lm.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: lm.glyphIndexForCharacter(at: min(offset, len - 1)))) { r, used, _, _, stop in
            if r.maxY <= frag.minY + 0.5, used.height > 0.5 {
                above = true
                stop.pointee = true
            }
        }
        _ = tc
        return !above
    }

    // MARK: - Wide tables (TableScroll.swift)

    /// A sideways swipe (or Shift with a wheel) over a wide table scrolls it.
    public override func scrollWheel(with event: NSEvent) {
        let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
        if abs(dx) > abs(dy) {
            // An event without a window carries a screen location.
            let inWindow = event.window == nil ? (window?.convertPoint(fromScreen: event.locationInWindow) ?? event.locationInWindow) : event.locationInWindow
            let p = convert(inWindow, from: nil)
            let inContainer = NSPoint(x: p.x - textContainerOrigin.x, y: p.y - textContainerOrigin.y)
            if let table = layoutManagerTK.table(atPoint: inContainer), table.width > layoutManagerTK.columnWidth {
                let lm = layoutManagerTK
                if lm.setOffset(lm.offset(of: table) - (event.hasPreciseScrollingDeltas ? dx : dx * 12), of: table) { needsDisplay = true }
                return
            }
        }
        super.scrollWheel(with: event)
    }

    /// Scroll the wide table holding character `ci` sideways by `dx` points
    /// (scripts); its new offset, or nil if there is no wide table there.
    @discardableResult
    public func scrollTable(at ci: Int, by dx: CGFloat) -> CGFloat? {
        let lm = layoutManagerTK
        guard let table = lm.table(at: ci), table.width > lm.columnWidth else { return nil }
        if lm.setOffset(lm.offset(of: table) + dx, of: table) { needsDisplay = true }
        return lm.offset(of: table)
    }

    /// Moving the caret into a cell out of view scrolls its table to show
    /// it, however the caret got there (keys, Tab between cells, a click).
    public override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        guard !stillSelecting, ranges.count == 1, let caret = ranges.first?.rangeValue, caret.length == 0 else { return }
        let before = layoutManagerTK.tableOffsets
        layoutManagerTK.reveal(caret.location)
        if layoutManagerTK.tableOffsets != before { needsDisplay = true }
    }

    // MARK: - Mouse

    public override func mouseDown(with event: NSEvent) {
        // A click edits again.
        if let e = editor, e.blockMode { e.blockKey(.leave) }
        let pInView = convert(event.locationInWindow, from: nil)
        let p = NSPoint(x: pInView.x - textContainerOrigin.x, y: pInView.y - textContainerOrigin.y)
        let plain = !event.modifierFlags.contains(.shift) && !event.modifierFlags.contains(.command)
        if plain, event.clickCount == 1, let hit = layoutManagerTK.hit(at: p) {
            switch hit {
            case let .open(kind):
                editor?.openLink(kind)
                return
            case let .checkbox(box):
                // Checkboxes work in Reading view too.
                if var m = model, let o = editor?.editOptions {
                    m.selection = currentSelection
                    if case let .edit(edits, sel, _) = m.clickCheckbox(at: box, options: o) {
                        editor?.applyEdits(edits, selection: sel)
                    }
                }
                return
            case let .chevron(header):
                editor?.toggleFold(header: header)
                return
            case let .itemChevron(start):
                editor?.toggleItemFold(start: start)
                return
            case let .bullet(start):
                editor?.focusItem(start: start)
                return
            case let .toggleProperty(r):
                guard let m = model else { return }
                let v = m.slice(r).lowercased() == "true" ? "false" : "true"
                editor?.applyEdits([TextEdit(r, v)], selection: nil)
                return
            case let .caret(at):
                window?.makeFirstResponder(self)
                setSelectedRange(NSRange(location: at, length: 0))
                return
            }
        }
        // Links: a plain click opens a rendered one, ⌘-click any.
        if event.clickCount == 1, let target = linkTarget(at: pInView, any: event.modifierFlags.contains(.command)) {
            if plain || event.modifierFlags.contains(.command) {
                editor?.openLink(target.kind)
                return
            }
        }
        super.mouseDown(with: event)
    }

    func linkTarget(at pointInView: NSPoint, any: Bool) -> LinkTarget? {
        guard let storage = textStorage, storage.length > 0, let lm = layoutManager, let tc = textContainer else { return nil }
        let p = NSPoint(x: pointInView.x - textContainerOrigin.x, y: pointInView.y - textContainerOrigin.y)
        var fraction: CGFloat = 0
        let gi = lm.glyphIndex(for: p, in: tc, fractionOfDistanceThroughGlyph: &fraction)
        let rect = lm.boundingRect(forGlyphRange: NSRange(location: gi, length: 1), in: tc)
        guard rect.insetBy(dx: -1, dy: -1).contains(p) else { return nil }
        let ci = lm.characterIndexForGlyph(at: gi)
        guard ci < storage.length, let target = storage.attribute(.konijnLink, at: ci, effectiveRange: nil) as? LinkTarget else { return nil }
        let revealed = storage.attribute(.konijnRevealed, at: ci, effectiveRange: nil) != nil
        if revealed && !any { return nil }
        return target
    }

    public override func resetCursorRects() {
        super.resetCursorRects()
    }

    public override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let inText = NSPoint(x: p.x - textContainerOrigin.x, y: p.y - textContainerOrigin.y)
        updateHoverItem(inText)
        if linkTarget(at: p, any: event.modifierFlags.contains(.command)) != nil || layoutManagerTK.hit(at: inText).map(Self.isPointing) == true {
            NSCursor.pointingHand.set()
            return
        }
        super.mouseMoved(with: event)
    }

    public override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        setHoverItem(nil)
    }

    /// Hover tracking for the fold chevrons (the text view's own areas
    /// stay: they set the I-beam).
    private var hoverArea: NSTrackingArea?

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    /// The pointer is over a list item's or a heading's line: its chevron
    /// shows when it has something under it.
    func updateHoverItem(_ inText: NSPoint) {
        guard let storage = textStorage, storage.length > 0, let lm = layoutManager, let tc = textContainer else { return setHoverItem(nil) }
        let gi = lm.glyphIndex(for: inText, in: tc, fractionOfDistanceThroughGlyph: nil)
        let frag = lm.lineFragmentRect(forGlyphAt: gi, effectiveRange: nil)
        guard inText.y >= frag.minY, inText.y <= frag.maxY else { return setHoverItem(nil) }
        let ci = lm.characterIndexForGlyph(at: gi)
        guard ci <= storage.length, let m = model else { return setHoverItem(nil) }
        let li = m.lineOf(min(ci, storage.length))
        guard m.canFold(line: li) else { return setHoverItem(nil) }
        setHoverItem(m.lineRange(li).lowerBound)
    }

    func setHoverItem(_ start: Int?) {
        guard layoutManagerTK.hoverItem != start else { return }
        layoutManagerTK.hoverItem = start
        needsDisplay = true
    }

    static func isPointing(_ hit: EditorLayoutManager.Hit) -> Bool {
        switch hit {
        case .open, .checkbox, .chevron, .itemChevron, .bullet, .toggleProperty: true
        case .caret: false
        }
    }

    // MARK: - Clipboard

    public override func copy(_ sender: Any?) {
        guard let m = model else { return super.copy(sender) }
        var mm = m
        mm.selection = currentSelection
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(mm.copyText, forType: .string)
    }

    public override func cut(_ sender: Any?) {
        if let e = editor, e.blockMode {
            copy(sender)
            return e.blockKey(.delete)
        }
        guard editingAllowed, var m = model else { return super.cut(sender) }
        m.selection = currentSelection
        let (text, plan) = m.cut()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        perform(plan)
    }

    public override func paste(_ sender: Any?) {
        if let e = editor, e.blockMode { return e.blockKey(.paste) }
        guard editingAllowed, var m = model else { return }
        m.selection = currentSelection
        let pb = NSPasteboard.general
        let range = selectedRange()
        // An image on the clipboard becomes an attachment (its link comes
        // back from the host and goes where the selection was).
        if let type = pb.availableType(from: [.png, .tiff]), pb.string(forType: .string) == nil,
           let data = pb.data(forType: type) {
            let bytes = type == .png ? data : (NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) ?? data)
            if editor?.attach([.image(bytes, ext: "png")], at: range, fallback: nil, cleanup: nil) == true { return }
        }
        // Files copied in Finder: links or embeds.
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty,
           pb.string(forType: .string) == nil || urls.count > 0 && pb.types?.contains(.fileURL) == true {
            if editor?.attach(urls.map(PastedItem.file), at: range, fallback: pb.string(forType: .string), cleanup: nil) == true { return }
        }
        guard let s = pb.string(forType: .string) else { return }
        perform(m.paste(s))
    }

    public override func pasteAsPlainText(_ sender: Any?) {
        guard editingAllowed, var m = model, let s = NSPasteboard.general.string(forType: .string) else { return }
        m.selection = currentSelection
        perform(m.paste(s, plain: true))
    }

    public override func pasteAsRichText(_ sender: Any?) {
        paste(sender)
    }

    /// The host's links for a paste or drop (or the fallback text), where
    /// it happened.
    func insertPasted(_ text: String, at range: NSRange, plain: Bool) {
        guard editingAllowed, var m = model else { return }
        let length = (string as NSString).length
        m.selection = Selection(min(range.location, length), min(NSMaxRange(range), length))
        perform(m.paste(text, plain: plain))
    }

    // MARK: - Drop

    /// Files from Finder, files promised by other apps (Photos, Mail, a
    /// picture dragged out of Safari) and bare image data all drop in as
    /// attachments, besides the text a plain-text view takes.
    static let fileDragTypes: [NSPasteboard.PasteboardType] =
        [.fileURL, .png, .tiff] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }

    public override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        var types = super.acceptableDragTypes
        for t in Self.fileDragTypes where !types.contains(t) { types.append(t) }
        return types
    }

    public override func dragOperation(for dragInfo: any NSDraggingInfo, type: NSPasteboard.PasteboardType) -> NSDragOperation {
        Self.fileDragTypes.contains(type) ? (editingAllowed ? .copy : []) : super.dragOperation(for: dragInfo, type: type)
    }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let pb = sender.draggingPasteboard
        guard editingAllowed, model != nil else { return super.performDragOperation(sender) }
        let p = convert(sender.draggingLocation, from: nil)
        let index = characterIndexForInsertion(at: p)
        let at = NSRange(location: index == NSNotFound ? selectedRange().location : index, length: 0)
        // Files (Finder).
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return editor?.attach(urls.map(PastedItem.file), at: at, fallback: nil, cleanup: nil) ?? false
        }
        // Promised files: written to a temporary folder, then copied in
        // like any file from outside the vault. A link or text dragged out
        // of Safari is promised as a .webloc too: that stays text.
        let isImage = pb.availableType(from: [.png, .tiff]) != nil
        let isText = pb.availableType(from: [.URL, .string]) != nil
        if !isText || isImage,
           let promises = pb.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver], !promises.isEmpty {
            let dir = FileManager.default.temporaryDirectory.appending(path: "konijn-drop-\(UUID().uuidString)", directoryHint: .isDirectory)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            // The folder goes once the host has copied the files in.
            let pending = PromisedFiles(count: promises.count) { [weak self] files in
                if self?.editor?.attach(files.map(PastedItem.file), at: at, fallback: nil, cleanup: dir) != true {
                    try? FileManager.default.removeItem(at: dir)
                }
            }
            for (i, promise) in promises.enumerated() {
                promise.receivePromisedFiles(atDestination: dir, options: [:], operationQueue: .main) { url, error in
                    MainActor.assumeIsolated { pending.received(error == nil ? url : nil, order: i) }
                }
            }
            return true
        }
        // Bare image data: saved like a pasted image.
        if let type = pb.availableType(from: [.png, .tiff]), let data = pb.data(forType: type) {
            let png = type == .png ? data : (NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) ?? data)
            if editor?.attach([.image(png, ext: "png")], at: at, fallback: nil, cleanup: nil) == true { return true }
        }
        return super.performDragOperation(sender)
    }

    // MARK: - Menu validation

    public override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if editor?.isReading == true {
            switch item.action {
            case #selector(cut(_:)), #selector(paste(_:)), #selector(pasteAsPlainText(_:)), #selector(delete(_:)):
                return false
            default: break
            }
        }
        return super.validateMenuItem(item)
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        // A right-click outside the selection moves the caret there first.
        let p = convert(event.locationInWindow, from: nil)
        let at = characterIndexForInsertion(at: p)
        let r = selectedRange()
        if at != NSNotFound, !(r.length > 0 && NSLocationInRange(at, r)) {
            setSelectedRange(NSRange(location: at, length: 0))
        }
        guard let menu = super.menu(for: event) else { return nil }
        // No Substitutions (smart dashes would break a table's rule).
        for item in menu.items where item.submenu?.items.contains(where: { Self.substitutions.contains($0.action) }) == true {
            menu.removeItem(item)
        }
        // The host's own items for that place first (a pane's embed: its source).
        if at != NSNotFound, let items = contextMenuItems?(at), !items.isEmpty {
            for (i, item) in items.enumerated() { menu.insertItem(item, at: i) }
            menu.insertItem(.separator(), at: items.count)
        }
        if editor?.isReading == true {
            // Reading view: only Copy and Select All.
            let keep: Set<Selector> = [#selector(copy(_:)), #selector(selectAll(_:))]
            for item in menu.items where item.action.map({ !keep.contains($0) }) ?? !item.isSeparatorItem {
                menu.removeItem(item)
            }
            return menu
        }
        menu.addItem(.separator())
        if model?.inTable == true {
            menu.addItem(withTitle: "Add Row Below", action: #selector(tableAddRow(_:)), keyEquivalent: "")
            menu.addItem(withTitle: "Delete Row", action: #selector(tableDeleteRow(_:)), keyEquivalent: "")
            menu.addItem(withTitle: "Add Column After", action: #selector(tableAddColumn(_:)), keyEquivalent: "")
            menu.addItem(withTitle: "Delete Column", action: #selector(tableDeleteColumn(_:)), keyEquivalent: "")
        } else {
            menu.addItem(withTitle: "Insert Table", action: #selector(insertMarkdownTable(_:)), keyEquivalent: "")
        }
        return menu
    }
}

extension NSWindow {
    /// What a double-click on the title bar does, per System Settings ▸
    /// Desktop & Dock ("Double-click a window's title bar to").
    public func titleBarDoubleClick() {
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": performMiniaturize(nil)
        case "None": break
        default: performZoom(nil)
        }
    }
}
/// Files promised by a drag, collected as they arrive (in the drag's
/// order), then handed over together.
@MainActor
final class PromisedFiles {
    private var files: [URL?]
    private var left: Int
    private let done: ([URL]) -> Void

    init(count: Int, done: @escaping ([URL]) -> Void) {
        files = Array(repeating: nil, count: count)
        left = count
        self.done = done
    }

    func received(_ url: URL?, order: Int) {
        files[order] = url
        left -= 1
        if left == 0 { done(files.compactMap { $0 }) }
    }
}
#endif
