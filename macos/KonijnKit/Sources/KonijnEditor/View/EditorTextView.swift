#if os(macOS)
// The editor's NSTextView: native text input, selection, scrolling and find,
// with Konijn's editing rules on top (docs/spec-editor.md §3–4).

public import AppKit
import KonijnMarkdown

@MainActor
public protocol EditorTextViewDelegate: AnyObject {
    /// The text model now (text, parse, selection).
    func model(for view: EditorTextView) -> TextModel
    var editOptions: EditOptions { get }
    var isReading: Bool { get }
    func openLink(_ target: LinkTarget.Kind)
    func toggleFold(header: Int)
    /// Up from the first row: focus the title.
    func moveIntoTitle()
    /// ⌘-click and drops need the vault; pasted images too.
    func pasteImage(_ data: Data, ext: String) -> String?
    func importDroppedFile(_ url: URL) -> String?
    /// The wiki-link completion popup, if open, gets the keys first.
    func completionHandles(_ selector: Selector) -> Bool
    /// The title-bar strip at the top: window drag and double-click.
    var dragStripHeight: CGFloat { get }
    /// Edits that work in Reading view too, without scrolling (checkboxes).
    func applyEdits(_ edits: [TextEdit], selection: Selection?)
    /// A checkbox in a Dataview result.
    func toggleDataviewTask(path: String, line: Int, raw: String)
    func appearanceChanged()
}

@MainActor
public final class EditorTextView: NSTextView {
    public weak var editor: (any EditorTextViewDelegate)?
    public var style = EditorStyle()
    /// Readable line length on.
    public var readable = true

    var layoutManagerTK: EditorLayoutManager { layoutManager as! EditorLayoutManager }

    // MARK: - Geometry

    /// The text column's x and width for the current bounds.
    public var column: (x: CGFloat, width: CGFloat) {
        let available = bounds.width
        let maxWidth = readable ? style.readableWidth : .greatestFiniteMagnitude
        let width = max(min(available - 40, maxWidth), 160)
        let x = max(((available - width) / 2).rounded(), 16)
        return (x, width)
    }

    public override var textContainerOrigin: NSPoint {
        NSPoint(x: column.x, y: style.topInset)
    }

    /// Below the last line: 40% of the viewport to scroll into.
    var bottomOverscroll: CGFloat {
        ((enclosingScrollView?.contentSize.height ?? 600) * 0.4).rounded()
    }

    /// The space above the first line and below the last, as an inset the
    /// text view sizes itself with (never forcing layout from a frame
    /// change, which TextKit may be in the middle of): half of the total
    /// each side, with `textContainerOrigin` putting the top where it goes.
    public func updateInsets() {
        let h = ((style.topInset + bottomOverscroll) / 2).rounded()
        if textContainerInset.height != h { textContainerInset = NSSize(width: 0, height: h) }
        let visible = enclosingScrollView?.contentSize.height ?? 0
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

    /// Do what a command planned.
    @discardableResult
    public func perform(_ plan: EditPlan, scroll: Bool = true) -> Bool {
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
        guard editingAllowed else { return }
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
        guard editingAllowed else { return }
        run { m, o in m.tab(options: o) }
    }

    public override func insertBacktab(_ sender: Any?) {
        guard editingAllowed else { return }
        run { m, o in m.shiftTab(options: o) }
    }

    public override func deleteBackward(_ sender: Any?) {
        guard editingAllowed else { return }
        if hasMarkedText() { return super.deleteBackward(sender) }
        run { m, o in m.backspace(options: o) }
    }

    public override func deleteForward(_ sender: Any?) {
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
        let rowStart = rowEdgeStart(selectedRange().location)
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
        let s = currentSelection
        if !s.isEmpty { select(.caret(s.head)) }
    }

    /// Escape and ⌥⎋ open NSTextView's word completion; not here.
    public override func complete(_ sender: Any?) {
        cancelOperation(sender)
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
        if editor?.isReading == true { return scrollBy(lines: -2) }
        let r = selectedRange()
        if r.length == 0, isOnFirstRow(r.location) {
            setSelectedRange(NSRange(location: 0, length: 0))
            editor?.moveIntoTitle()
            return
        }
        super.moveUp(sender)
    }

    public override func moveDown(_ sender: Any?) {
        if editor?.completionHandles(#selector(moveDown(_:))) == true { return }
        if editor?.isReading == true { return scrollBy(lines: 2) }
        super.moveDown(sender)
    }

    public override func moveToBeginningOfDocument(_ sender: Any?) {
        if editor?.isReading == true { return scroll(NSPoint(x: 0, y: 0)) }
        super.moveToBeginningOfDocument(sender)
    }

    public override func moveToEndOfDocument(_ sender: Any?) {
        if editor?.isReading == true { return scroll(NSPoint(x: 0, y: bounds.height)) }
        super.moveToEndOfDocument(sender)
    }

    /// ⌘← / ⌃A: the visual row's start; pressed again at a list item's
    /// content start, before its marker (which reveals it).
    public override func moveToBeginningOfLine(_ sender: Any?) {
        guard model != nil else { return super.moveToBeginningOfLine(sender) }
        setSelectedRange(NSRange(location: rowEdgeStart(selectedRange().location), length: 0))
    }

    /// Where a row starts for ⌘←, ⇧⌘← and ⌘⌫ (the Rust editor's `row_edge`):
    /// the row's first shown character, at least the line start. On a list
    /// item's first row, when the caret is already there, before the whole
    /// prefix — and since the indent stays hidden once the marker shows, nested
    /// items alternate between the marker and the indent.
    func rowEdgeStart(_ offset: Int) -> Int {
        guard let m = model else { return offset }
        let li = m.lineOf(offset)
        let line = m.lineRange(li)
        let start = max(visualRowStart(offset), line.lowerBound)
        if editor?.isReading != true, start == offset, isFirstRowOfLine(offset, lineStart: line.lowerBound),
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
        let pInView = convert(event.locationInWindow, from: nil)
        // The strip under the title bar drags the window.
        if let strip = editor?.dragStripHeight, strip > 0, let scroll = enclosingScrollView,
           convert(event.locationInWindow, from: nil).y - scroll.contentView.bounds.minY < strip {
            if event.clickCount == 2 {
                window?.titleBarDoubleClick()
            } else {
                window?.performDrag(with: event)
            }
            return
        }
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
            case let .toggleProperty(r):
                guard let m = model else { return }
                let v = m.slice(r).lowercased() == "true" ? "false" : "true"
                editor?.applyEdits([TextEdit(r, v)], selection: nil)
                return
            case let .caret(at):
                window?.makeFirstResponder(self)
                setSelectedRange(NSRange(location: at, length: 0))
                return
            case let .dataview(.link(kind)):
                editor?.openLink(kind)
                return
            case let .dataview(.toggleTask(path, line, raw)):
                editor?.toggleDataviewTask(path: path, line: line, raw: raw)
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

    public override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if let r = layoutManagerTK.hoveredRow {
            layoutManagerTK.hoveredRow = nil
            setNeedsDisplay(r.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y).insetBy(dx: -2, dy: -2))
        }
    }

    public override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let inText = NSPoint(x: p.x - textContainerOrigin.x, y: p.y - textContainerOrigin.y)
        // Dataview rows highlight under the pointer.
        let row = layoutManagerTK.dataviewRow(at: inText)
        if row != layoutManagerTK.hoveredRow {
            for r in [layoutManagerTK.hoveredRow, row].compactMap({ $0 }) {
                setNeedsDisplay(r.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y).insetBy(dx: -2, dy: -2))
            }
            layoutManagerTK.hoveredRow = row
        }
        if linkTarget(at: p, any: event.modifierFlags.contains(.command)) != nil || layoutManagerTK.hit(at: inText).map(Self.isPointing) == true {
            NSCursor.pointingHand.set()
            return
        }
        super.mouseMoved(with: event)
    }

    static func isPointing(_ hit: EditorLayoutManager.Hit) -> Bool {
        switch hit {
        case .open, .checkbox, .chevron, .toggleProperty, .dataview: true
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
        guard editingAllowed, var m = model else { return super.cut(sender) }
        m.selection = currentSelection
        let (text, plan) = m.cut()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        perform(plan)
    }

    public override func paste(_ sender: Any?) {
        guard editingAllowed, var m = model else { return }
        m.selection = currentSelection
        let pb = NSPasteboard.general
        // An image on the clipboard becomes an attachment.
        if let type = pb.availableType(from: [.png, .tiff]), pb.string(forType: .string) == nil,
           let data = pb.data(forType: type) {
            let (bytes, ext) = type == .png ? (data, "png") : (NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) ?? data, "png")
            if let name = editor?.pasteImage(bytes, ext: ext) {
                perform(m.paste("![[\(name)]]", plain: true))
                return
            }
        }
        // Files copied in Finder: links or embeds.
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty,
           pb.string(forType: .string) == nil || urls.count > 0 && pb.types?.contains(.fileURL) == true {
            let text = urls.compactMap(linkText(forFile:)).joined(separator: "\n")
            if !text.isEmpty {
                perform(m.paste(text, plain: true))
                return
            }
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

    func linkText(forFile url: URL) -> String? {
        guard let name = editor?.importDroppedFile(url) else { return nil }
        if url.pathExtension.lowercased() == "md" {
            return "[[\((name as NSString).deletingPathExtension)]]"
        }
        return "![[\(name)]]"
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
        let at = index == NSNotFound ? selectedRange().location : index
        // Files (Finder).
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return insertLinks(urls.compactMap(linkText(forFile:)), at: at)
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
            let pending = PromisedFiles(count: promises.count) { [weak self] files in
                guard let self else { return }
                self.insertLinks(files.compactMap(self.linkText(forFile:)), at: at)
                try? FileManager.default.removeItem(at: dir)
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
            if let name = editor?.pasteImage(png, ext: "png") { return insertLinks(["![[\(name)]]"], at: at) }
        }
        return super.performDragOperation(sender)
    }

    /// Put `links` (one per line) at `at`; false if there are none.
    @discardableResult
    func insertLinks(_ links: [String], at: Int) -> Bool {
        guard !links.isEmpty, var m = model else { return false }
        m.selection = .caret(min(at, (string as NSString).length))
        perform(m.paste(links.joined(separator: "\n"), plain: true))
        return true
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
