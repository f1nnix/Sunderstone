#if os(macOS)
// Menu and shortcut actions of the editor, sent down the responder chain.
// Undo, clipboard, find, speech, case changes and the character palette are
// NSTextView's own.

public import AppKit

extension EditorTextView {
    @objc public func toggleBold(_ sender: Any?) { edit { m, _ in m.bold() } }
    @objc public func toggleItalic(_ sender: Any?) { edit { m, _ in m.italic() } }
    @objc public func toggleStrikethrough(_ sender: Any?) { edit { m, _ in m.strikethrough() } }
    @objc public func toggleHighlight(_ sender: Any?) { edit { m, _ in m.highlight() } }
    @objc public func toggleInlineCode(_ sender: Any?) { edit { m, _ in m.inlineCode() } }
    @objc public func insertMarkdownLink(_ sender: Any?) { edit { m, _ in m.insertLink() } }
    @objc public func toggleChecklist(_ sender: Any?) { edit { m, o in m.toggleTask(options: o) } }
    @objc public func toggleBulletList(_ sender: Any?) { edit { m, _ in m.toggleList() } }
    @objc public func insertMarkdownTable(_ sender: Any?) { edit { m, _ in m.insertTable() } }
    @objc public func convertToOutline(_ sender: Any?) { edit { m, _ in m.convertToOutline() } }
    @objc public func tableAddRow(_ sender: Any?) { edit { m, _ in m.tableAddRow() } }
    @objc public func tableDeleteRow(_ sender: Any?) { edit { m, _ in m.tableDeleteRow() } }
    @objc public func tableAddColumn(_ sender: Any?) { edit { m, _ in m.tableAddColumn() } }
    @objc public func tableDeleteColumn(_ sender: Any?) { edit { m, _ in m.tableDeleteColumn() } }
    @objc public func setBodyText(_ sender: Any?) { edit { m, _ in m.setHeading(0) } }
    @objc public func setHeading1(_ sender: Any?) { edit { m, _ in m.setHeading(1) } }
    @objc public func setHeading2(_ sender: Any?) { edit { m, _ in m.setHeading(2) } }
    @objc public func setHeading3(_ sender: Any?) { edit { m, _ in m.setHeading(3) } }
    @objc public func setHeading4(_ sender: Any?) { edit { m, _ in m.setHeading(4) } }
    @objc public func setHeading5(_ sender: Any?) { edit { m, _ in m.setHeading(5) } }
    @objc public func setHeading6(_ sender: Any?) { edit { m, _ in m.setHeading(6) } }
    @objc public func moveLineUp(_ sender: Any?) { edit { m, _ in m.moveLineUp() } }
    @objc public func moveLineDown(_ sender: Any?) { edit { m, _ in m.moveLineDown() } }
    @objc public func duplicateLine(_ sender: Any?) { edit { m, _ in m.duplicateLine() } }
    @objc public func deleteLine(_ sender: Any?) { edit { m, _ in m.deleteLine() } }
    @objc public func moveBlockUp(_ sender: Any?) { moveBlock(-1) }
    @objc public func moveBlockDown(_ sender: Any?) { moveBlock(1) }
    @objc public func selectPreviousBlock(_ sender: Any?) { run { m, _ in m.stepBlock(-1) } }
    @objc public func selectNextBlock(_ sender: Any?) { run { m, _ in m.stepBlock(1) } }
    @objc public func foldBlock(_ sender: Any?) { editor?.runViewCommand(.fold) }
    @objc public func unfoldBlock(_ sender: Any?) { editor?.runViewCommand(.unfold) }
    @objc public func foldAllBlocks(_ sender: Any?) { editor?.runViewCommand(.foldAll) }
    @objc public func unfoldAllBlocks(_ sender: Any?) { editor?.runViewCommand(.unfoldAll) }
    @objc public func focusInBlock(_ sender: Any?) { editor?.runViewCommand(.focusIn) }
    @objc public func focusOutBlock(_ sender: Any?) { editor?.runViewCommand(.focusOut) }

    func moveBlock(_ d: Int) {
        guard editingAllowed else { NSSound.beep(); return }
        guard var m = model else { return }
        m.selection = currentSelection
        let (plan, moves) = m.moveBlock(d)
        if case .none = plan { NSSound.beep(); return }
        editor?.blocksMoving(moves)
        perform(plan)
    }

    /// Make Upper Case etc. act on the word at the caret when nothing is selected.
    public override func uppercaseWord(_ sender: Any?) { edit { m, _ in m.changeCase(.upper) } }
    public override func lowercaseWord(_ sender: Any?) { edit { m, _ in m.changeCase(.lower) } }
    public override func capitalizeWord(_ sender: Any?) { edit { m, _ in m.changeCase(.capitalize) } }

    /// Start Speaking reads the selection, or the whole note.
    public override func startSpeaking(_ sender: Any?) {
        super.startSpeaking(sender)
    }

    func edit(_ make: (TextModel, EditOptions) -> EditPlan) {
        guard editingAllowed else { NSSound.beep(); return }
        run(make)
    }

    static let editingActions: Set<Selector> = [
        #selector(toggleBold(_:)), #selector(toggleItalic(_:)), #selector(toggleStrikethrough(_:)),
        #selector(toggleHighlight(_:)), #selector(toggleInlineCode(_:)), #selector(insertMarkdownLink(_:)),
        #selector(toggleChecklist(_:)), #selector(toggleBulletList(_:)), #selector(insertMarkdownTable(_:)), #selector(convertToOutline(_:)), #selector(setBodyText(_:)),
        #selector(setHeading1(_:)), #selector(setHeading2(_:)), #selector(setHeading3(_:)),
        #selector(setHeading4(_:)), #selector(setHeading5(_:)), #selector(setHeading6(_:)),
        #selector(moveLineUp(_:)), #selector(moveLineDown(_:)), #selector(duplicateLine(_:)), #selector(deleteLine(_:)),
        #selector(moveBlockUp(_:)), #selector(moveBlockDown(_:)),
    ]

    static let tableActions: Set<Selector> = [
        #selector(tableAddRow(_:)), #selector(tableDeleteRow(_:)), #selector(tableAddColumn(_:)), #selector(tableDeleteColumn(_:)),
    ]

    public override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if let action = item.action {
            if Self.editingActions.contains(action) { return editingAllowed }
            if Self.tableActions.contains(action) { return editingAllowed && (model?.inTable ?? false) }
        }
        return super.validateUserInterfaceItem(item)
    }
}
#endif
