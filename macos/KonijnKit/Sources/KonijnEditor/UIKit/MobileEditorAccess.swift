#if os(iOS)
// What the app reads and does in the iOS editor, in UTF-16 offsets as
// everywhere: the selection, the caret on a line, the keyboard.

public import UIKit

extension MobileEditorController {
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

    /// Select (clamped to the text) and, if asked, scroll the caret into view.
    public func setSelection(_ sel: Selection, reveal: Bool) {
        loadViewIfNeeded()
        let length = session.storage.length
        let lo = min(max(sel.range.lowerBound, 0), length), hi = min(max(sel.range.upperBound, 0), length)
        textView.selectedRange = NSRange(location: lo, length: hi - lo)
        if reveal { textView.scrollRangeToVisible(textView.selectedRange) }
    }

    /// The caret at the start of `line` (zero-based), shown, the keyboard up.
    public func revealLine(_ line: Int) {
        let lines = session.doc.lines
        guard line >= 0, line < lines.count else { return }
        setSelection(.caret(lines[line].range.lowerBound), reveal: true)
        focus()
    }

    /// Embeds (`![[link]]` lines) the host knows are missing: shown as not
    /// found instead of as links. By the text between `![[` and `]]`.
    public var missingEmbeds: Set<String> {
        get { session.missingEmbeds }
        set {
            guard newValue != session.missingEmbeds else { return }
            session.missingEmbeds = newValue
            if isViewLoaded { session.restyleAll() }
        }
    }

    /// Links drawn as found or not again (the vault's index moved).
    public func restyleAll() {
        guard isViewLoaded else { return }
        session.restyleAll()
    }
}
#endif
