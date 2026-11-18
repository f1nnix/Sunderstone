#if os(iOS)
// What the app (and plugins through it) read and do in the iOS editor, in
// UTF-16 offsets as everywhere: the selection, edits as one undo step, the
// caret on a line, the keyboard.

public import UIKit
import KonijnDataview

extension MobileEditorController {
    /// The note can't be edited (NoteSync found it read-only).
    public var readOnly: Bool { sync?.readOnly ?? false }

    /// The keyboard is up in the note.
    public var focused: Bool { isViewLoaded && textView.isFirstResponder }

    /// The selection, its start as the anchor (UITextView has no direction).
    public var selection: Selection {
        guard isViewLoaded else { return Selection(0, 0) }
        let r = textView.selectedRange
        return Selection(r.location, NSMaxRange(r))
    }

    /// The keyboard up in the note: now, or once the note is on screen (it
    /// may have been opened a moment ago and still be on its way in).
    public func focus() {
        loadViewIfNeeded()
        if textView.window != nil {
            textView.becomeFirstResponder()
        } else {
            focusWhenShown = true
        }
    }

    /// Apply edits (current coordinates, sorted, not overlapping) as one
    /// undo step, the selection mapped through them. False without a note
    /// or if it is read-only.
    @discardableResult
    public func apply(_ edits: [TextEdit], reveal: Bool = true) -> Bool {
        guard url != nil, !readOnly else { return false }
        let sel = mapSelection(selection, through: edits)
        return perform(.edit(edits, selection: sel, kind: .other))
    }

    /// A checkbox in a Dataview result: the task in its own note, through
    /// the file (this note's edits saved first, the change merged back).
    public func toggleDataviewTask(path: String, line: Int, raw: String) {
        saveNow()
        _ = try? DataviewService.shared.toggleTask(path: path, line: line, raw: raw)
        syncWithDisk()
        onToggledElsewhere?()
    }

    /// Replace the whole text as one undo step that keeps the caret nearby.
    @discardableResult
    public func replaceText(_ text: String) -> Bool {
        guard url != nil, !readOnly else { return false }
        applyExternal(text)
        return true
    }

    /// Select (clamped to the text) and, if asked, scroll the caret into view.
    public func setSelection(_ sel: Selection, reveal: Bool) {
        loadViewIfNeeded()
        let length = session.storage.length
        let lo = min(max(sel.range.lowerBound, 0), length), hi = min(max(sel.range.upperBound, 0), length)
        textView.selectedRange = NSRange(location: lo, length: hi - lo)
        if reveal { textView.scrollRangeToVisible(textView.selectedRange) }
    }

    /// Scroll an offset into view without moving the caret.
    public func scroll(toOffset offset: Int, center: Bool) {
        loadViewIfNeeded()
        let r = NSRange(location: min(max(offset, 0), session.storage.length), length: 0)
        guard center else { return textView.scrollRangeToVisible(r) }
        let glyphs = session.layout.glyphRange(forCharacterRange: r, actualCharacterRange: nil)
        let rect = session.layout.boundingRect(forGlyphRange: glyphs, in: session.container)
        let y = rect.midY + textView.textContainerInset.top - textView.bounds.height / 2
        let top = -textView.adjustedContentInset.top
        let bottom = max(textView.contentSize.height - textView.bounds.height + textView.adjustedContentInset.bottom, top)
        textView.setContentOffset(CGPoint(x: 0, y: min(max(y, top), bottom)), animated: false)
    }

    /// The caret at the start of `line` (zero-based), shown, the keyboard up.
    public func revealLine(_ line: Int) {
        let lines = session.doc.lines
        guard line >= 0, line < lines.count else { return }
        setSelection(.caret(lines[line].range.lowerBound), reveal: true)
        focus()
    }
}
#endif
