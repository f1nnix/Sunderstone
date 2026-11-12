import AppKit

/// NSTextView subclass that routes keys, mouse and pasteboard actions to the EditorController.
final class MarkdownTextView: NSTextView, NSTextFieldDelegate {
    weak var controller: EditorController?
    private var tracking: NSTrackingArea?

    // MARK: Inline title

    private(set) var titleField: NSTextField?
    var onTitleCommit: ((String) -> Void)?
    var inlineTitle: String? {
        didSet { configureTitle() }
    }

    private var titleFont: NSFont { controller?.theme.headingFont(1) ?? NSFont.boldSystemFont(ofSize: 28) }
    private var titleHeight: CGFloat { titleField == nil ? 0 : ceil(titleFont.lineHeight) + 18 }

    func configureTitle() {
        if let t = inlineTitle, AppSettings.shared.showInlineTitle {
            if titleField == nil {
                let f = NSTextField(string: t)
                f.isBordered = false
                f.drawsBackground = false
                f.focusRingType = .none
                f.isEditable = true
                f.isSelectable = true
                f.lineBreakMode = .byTruncatingTail
                f.usesSingleLineMode = true
                f.cell?.wraps = false
                f.cell?.isScrollable = true
                f.delegate = self
                f.placeholderString = "Untitled"
                addSubview(f)
                titleField = f
            }
            titleField!.font = titleFont
            titleField!.textColor = .labelColor
            if titleField!.currentEditor() == nil { titleField!.stringValue = t }
        } else {
            titleField?.removeFromSuperview()
            titleField = nil
        }
        updateInsets()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let f = titleField else { return }
        let name = f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, name != inlineTitle { onTitleCommit?(name) } else { f.stringValue = inlineTitle ?? "" }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(insertNewline(_:)) || commandSelector == #selector(moveDown(_:)) || commandSelector == #selector(insertTab(_:)) {
            window?.makeFirstResponder(self)
            var start = 0
            if let fm = controller?.model.blocks.first, fm.kind == .frontmatter { start = fm.range.max }
            setSelectedRange(NSRange(location: min(start, string.utf16.count), length: 0))
            return true
        }
        if commandSelector == #selector(cancelOperation(_:)) {
            titleField?.stringValue = inlineTitle ?? ""
            window?.makeFirstResponder(self)
            return true
        }
        return false
    }

    // MARK: Layout

    func updateInsets() {
        let s = AppSettings.shared
        let width = enclosingScrollView?.contentSize.width ?? bounds.width
        let minInset: CGFloat = 48
        var inset = minInset
        if s.readableLineLength {
            inset = Swift.max(minInset, (width - CGFloat(s.maxLineWidth)) / 2)
        }
        let newInset = NSSize(width: floor(inset), height: 30 + titleHeight)
        if textContainerInset != newInset { textContainerInset = newInset }
        if let f = titleField {
            f.frame = NSRect(x: newInset.width - 2, y: 26, width: Swift.max(100, bounds.width - 2 * newInset.width + 4), height: ceil(titleFont.lineHeight) + 4)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateInsets()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateInsets()
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .cursorUpdate], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseDown(with event: NSEvent) {
        if controller?.handleMouseDown(event) == true { return }
        super.mouseDown(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        controller?.handleMouseMoved(event)
    }

    override func cursorUpdate(with event: NSEvent) {
        super.cursorUpdate(with: event)
        controller?.handleMouseMoved(event)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        controller?.cancelPreview()
    }

    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        if !event.modifierFlags.contains(.command) { controller?.cancelPreview() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let base = super.menu(for: event)
        return controller?.contextMenu(base: base, event: event) ?? base
    }

    // MARK: Focus

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok, let c = controller { c.navigator?.editorDidBecomeActive(c) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        controller?.suggestions.close()
        return super.resignFirstResponder()
    }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        if let c = controller, c.suggestions.isVisible, c.suggestions.handleKey(event) { return }
        super.keyDown(with: event)
    }

    override func insertNewline(_ sender: Any?) {
        let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
        if controller?.handleNewline(shift: shift) == true { return }
        super.insertNewline(sender)
    }

    override func insertNewlineIgnoringFieldEditor(_ sender: Any?) {
        if controller?.handleNewline(shift: true) == true { return }
        super.insertNewlineIgnoringFieldEditor(sender)
    }

    override func insertTab(_ sender: Any?) {
        if controller?.handleTab(backward: false) == true { return }
        super.insertTab(sender)
    }

    override func insertBacktab(_ sender: Any?) {
        if controller?.handleTab(backward: true) == true { return }
        super.insertBacktab(sender)
    }

    override func deleteBackward(_ sender: Any?) {
        if controller?.handleDeleteBackward() == true { return }
        super.deleteBackward(sender)
    }

    override func deleteForward(_ sender: Any?) {
        if controller?.handleDeleteForward() == true { return }
        super.deleteForward(sender)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        if let s = string as? String, controller?.handleInsert(s, replacementRange: replacementRange) == true { return }
        super.insertText(string, replacementRange: replacementRange)
    }

    override func didChangeText() {
        super.didChangeText()
        controller?.document.applyPendingStyles()
    }

    override func cancelOperation(_ sender: Any?) {
        if let c = controller, c.suggestions.isVisible { c.suggestions.close(); return }
        super.cancelOperation(sender)
    }

    // MARK: Pasteboard

    override func paste(_ sender: Any?) {
        if controller?.handlePaste() == true { return }
        pasteAsPlainText(sender)
    }

    override func copy(_ sender: Any?) {
        if selectedRange().length == 0, let c = controller {
            c.copyCurrentLine(cut: false)
            return
        }
        super.copy(sender)
    }

    override func cut(_ sender: Any?) {
        if selectedRange().length == 0, let c = controller {
            c.copyCurrentLine(cut: true)
            return
        }
        super.cut(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if controller?.handleDrop(sender) == true { return true }
        return super.performDragOperation(sender)
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        var t = super.acceptableDragTypes
        t.append(.fileURL)
        return t
    }
}
