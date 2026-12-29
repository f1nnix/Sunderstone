// Keys, in both modes.

#if canImport(UIKit)
import SunderstoneBlocks
public import UIKit
import UniformTypeIdentifiers

enum Command: String {
    case escape, enter, lineBreak, tab, backtab
    case up, down, left, right, extendUp, extendDown
    case moveUp, moveDown, delete, deleteForward, duplicate, selectAll, toggleTask
    case bold, italic, strike, highlight, code, link
    case undo, redo
}

extension BlockEditorView: UIKeyInput {
    private static func key(_ input: String, _ flags: UIKeyModifierFlags = [], _ command: Command, repeats: Bool = false) -> UIKeyCommand {
        let k = UIKeyCommand(title: "", action: #selector(runKey(_:)), input: input, modifierFlags: flags, propertyList: command.rawValue)
        k.wantsPriorityOverSystemBehavior = true
        k.repeatBehavior = repeats ? .repeatable : .nonRepeatable
        k.attributes = .hidden
        return k
    }

    /// The user's keys (`keys`) for the commands among `list`.
    private static func own(_ list: [EditorCommand]) -> [UIKeyCommand] {
        list.compactMap { c in
            guard let k = keys[c], !k.input.isEmpty, let command = c.key else { return nil }
            return key(k.input, k.flags, command, repeats: [.undo, .redo, .moveUp, .moveDown].contains(c))
        }
    }

    static func makeKeys() {
        let common = own([.undo, .redo, .moveUp, .moveDown, .duplicate, .toggleTask])
        navigation = common + navigationKeys
        editing = common + editingKeys + own([.bold, .italic, .strike, .highlight, .code, .link])
    }
    private static var navigation: [UIKeyCommand] = []
    private static var editing: [UIKeyCommand] = []

    private static let plain = [key("\t", [], .tab), key("\t", .shift, .backtab), key("a", .command, .selectAll), key(UIKeyCommand.inputEscape, [], .escape)]
    private static let navigationKeys = plain + [
        key(UIKeyCommand.inputUpArrow, [], .up, repeats: true), key(UIKeyCommand.inputDownArrow, [], .down, repeats: true),
        key(UIKeyCommand.inputUpArrow, .shift, .extendUp, repeats: true), key(UIKeyCommand.inputDownArrow, .shift, .extendDown, repeats: true),
        key(UIKeyCommand.inputLeftArrow, [], .left), key(UIKeyCommand.inputRightArrow, [], .right),
        key("\r", [], .enter), key(UIKeyCommand.inputDelete, [], .delete),
    ]
    private static let editingKeys = plain + [key("\r", .shift, .lineBreak)]
    private static let edges = (
        up: key(UIKeyCommand.inputUpArrow, [], .up, repeats: true), down: key(UIKeyCommand.inputDownArrow, [], .down, repeats: true),
        left: key(UIKeyCommand.inputLeftArrow, [], .left, repeats: true), right: key(UIKeyCommand.inputRightArrow, [], .right, repeats: true),
        extendUp: key(UIKeyCommand.inputUpArrow, .shift, .extendUp), extendDown: key(UIKeyCommand.inputDownArrow, .shift, .extendDown),
        enter: key("\r", [], .enter)
    )

    public override var keyCommands: [UIKeyCommand]? {
        if Self.navigation.isEmpty { Self.makeKeys() }
        return editedID == nil ? Self.navigation : nil
    }

    /// Keys while a block is edited. At the edge of a block the arrows leave
    /// it; inside they are the text view's.
    func keys(editing text: EditTextView) -> [UIKeyCommand] {
        if text.markedTextRange != nil { return [] }
        var keys = Self.editing
        let s = text.selectedRange, n = text.stack.storage.length
        if panel.isOpen { return keys + [Self.edges.up, Self.edges.down, Self.edges.enter] }
        if text.isOnFirstLine { keys += s.length == 0 ? [Self.edges.up, Self.edges.extendUp] : [Self.edges.extendUp] }
        if text.isOnLastLine { keys += s.length == 0 ? [Self.edges.down, Self.edges.extendDown] : [Self.edges.extendDown] }
        if s.length == 0, s.location == 0 { keys.append(Self.edges.left) }
        if s.length == 0, s.location == n { keys.append(Self.edges.right) }
        return keys
    }

    @objc func runKey(_ sender: UIKeyCommand) {
        guard let name = sender.propertyList as? String, let c = Command(rawValue: name) else { return }
        perform(c)
    }

    /// For the menu bar.
    @objc public func undoEdit(_ sender: Any?) { perform(.undo) }
    @objc public func redoEdit(_ sender: Any?) { perform(.redo) }

    func perform(_ c: Command) {
        if panel.isOpen {
            switch c {
            case .up: return panel.move(-1)
            case .down: return panel.move(1)
            case .enter, .tab: return panel.pick()
            case .escape: return panel.close()
            default: panel.close()
            }
        }
        if ![.up, .down].contains(c) { goalX = nil }
        // The name of a locked note is written, and Return ends it.
        if isLocked, editedID == nil, c == .enter { return onUnlock() }
        if readOnly, let id = editedID, c == .enter || c == .lineBreak { return go(to: .blocks(anchor: id, head: id), reveal: false) }
        if readOnly, ![.up, .down, .left, .right, .extendUp, .extendDown, .escape, .selectAll].contains(c) { return }
        switch c {
        case .undo: step(document.undo())
        case .redo: step(document.redo())
        default: editedID == nil ? navigate(c) : editKey(c)
        }
    }

    private func step(_ s: (change: BlockChange, place: Place?)?) {
        guard let s else { return }
        show(s.change, animated: true)
        if let p = s.place {
            // A task was ticked or a file's page changed far from the caret:
            // the eye goes to what came back, not to the caret.
            let head = switch p {
            case .text(let id, _), .cell(let id, _, _), .blocks(_, let id): id
            }
            let away = !s.change.new.isEmpty && !s.change.new.contains { $0.id == head }
            go(to: p, reveal: !away)
            if away { glance(at: s.change.at) }
        } else if let id = editedID, document.index(of: id) == nil { stopEditing() }
        changed()
    }

    /// Shows block `i` if no part of it is on the screen.
    private func glance(at i: Int) {
        unfold(toShow: i)
        let f = frame(i), top = contentOffset.y + adjustedContentInset.top, bottom = contentOffset.y + bounds.height - adjustedContentInset.bottom
        if f.maxY - top < min(40, f.height) || bottom - f.minY < min(40, f.height) { reveal(f) }
    }

    // MARK: Navigating

    private func select(_ i: Int, extend: Bool = false) {
        guard document.blocks.indices.contains(i) else { return }
        let id = document.blocks[i].id
        if extend, case .blocks(let anchor, _) = place { go(to: .blocks(anchor: anchor, head: id)) } else { go(to: .blocks(anchor: id, head: id)) }
    }

    private func navigate(_ c: Command) {
        guard case .blocks(let anchor, let head) = place, let h = document.index(of: head), document.index(of: anchor) != nil, let s = selection else {
            if [.up, .down].contains(c) { select(topBlock) }
            return
        }
        let range = s.lowerBound..<(s.upperBound + 1)
        switch c {
        case .up: select(document.shown(before: s.lowerBound) ?? 0)
        case .down: select(document.shown(after: s.upperBound) ?? document.shown(s.upperBound))
        case .extendUp: if let i = document.shown(before: h) { select(i, extend: true) }
        case .extendDown: if let i = document.shown(after: h) { select(i, extend: true) }
        // As in any outline: folds, then goes to what the block is under.
        case .left: if document.canFold(h), !document.isFolded(h) { fold(h, true) } else if let i = document.over(h).first { select(i) }
        case .right: if document.isFolded(h) { fold(h, false) } else if document.canFold(h), let i = document.shown(after: h) { select(i) }
        case .enter:
            let b = document.blocks[h]
            if b.type == .table { return goToCell(h, CellIndex(0, 0), end: true) }
            if b.type == .frontmatter { return onProperties() }
            if case .embed(let ref) = b.type { return onOpen(Self.embedded(ref.target), false) }
            if !canWrite(h), document.isFolded(h) { fold(h, false) }
            guard b.type.isEditable else { return addParagraph(after: h, "") }
            let n = b.parsed.text.length
            go(to: .text(b.id, n..<n))
        case .tab, .backtab:
            guard let change = document.nest(range, by: c == .tab ? 1 : -1, place: place) else { return }
            show(change, animated: true)
            changed()
        case .moveUp, .moveDown: moveBlocks(range, up: c == .moveUp)
        case .delete, .deleteForward: show(document.remove(range, before: place))
        case .duplicate: show(document.duplicate(range, before: place))
        case .selectAll: go(to: .blocks(anchor: document.blocks[0].id, head: document.blocks[document.blocks.count - 1].id), reveal: false)
        case .escape: if head != anchor { go(to: .blocks(anchor: head, head: head)) }
        case .toggleTask: toggleTasks(range)
        default: break
        }
    }

    private func addParagraph(after i: Int, _ text: String) {
        let new = NoteBlock(.paragraph, text)
        let place = Place.text(new.id, text.utf16.count..<text.utf16.count)
        show(Edit(change: document.replace((i + 1)..<(i + 1), with: [new], before: self.place, after: place), place: place))
    }

    func moveBlocks(_ range: Range<Int>, up: Bool) {
        guard let change = document.move(range, up: up, place: place) else { return }
        show(change, animated: true)
        if editedID != nil { revealCaret() } else if case .blocks(_, let head) = place, let i = document.index(of: head) { reveal(frame(i)) }
        changed()
    }

    func toggleTasks(_ range: Range<Int>) {
        let open = range.contains { i in if case .task(" ") = document.blocks[i].type { !document.isHidden(i) } else { false } }
        let new = range.map { i in
            var b = document.blocks[i]
            if case .task = b.type, !document.isHidden(i) { b.setType(.task(open ? "x" : " ")) }
            return b
        }
        guard new != Array(document.blocks[range]) else { return }
        show(document.replace(range, with: new, before: place, after: place), animated: true)
        if let p = place, editedID != nil { go(to: p, reveal: false) }
        changed()
    }

    // MARK: Typing while navigating

    public var hasText: Bool { true }

    public func insertText(_ text: String) {
        if text == "\n" { return perform(.enter) }
        if text == "\t" { return perform(.tab) }
        guard !readOnly, case .blocks(_, let head) = place, let i = document.index(of: head) else { return }
        let b = document.blocks[i]
        guard canWrite(i) else { return addParagraph(after: i, text) }
        let n = b.parsed.text.length
        go(to: .text(b.id, n..<n))
        textView.insertText(text)
    }

    public func deleteBackward() { perform(.delete) }

    /// No software keyboard while blocks are selected.
    public override var inputView: UIView? { Self.noKeyboard }
    private static let noKeyboard = UIView(frame: .zero)

    public override var inputAccessoryView: UIView? { place == nil ? nil : keyBar }

    // MARK: Clipboard, for whole blocks

    public override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(copy(_:)), #selector(cut(_:)): editedID == nil && selection != nil
        case #selector(paste(_:)): editedID == nil && selection != nil && !readOnly && canPaste
        case #selector(selectAll(_:)): editedID == nil
        case #selector(undoEdit(_:)): document.canUndo
        case #selector(redoEdit(_:)): document.canRedo
        default: super.canPerformAction(action, withSender: sender)
        }
    }

    var canPaste: Bool { clipboard.hasStrings || clipboard.hasImages || clipboard.hasURLs }

    /// Markdown of blocks that are other text for other programs: pasted
    /// into a note, code is a block again, in its language.
    private static let blocksType = "com.sunderstone.blocks"

    func copyBlocks(_ range: Range<Int>) {
        let text = document.plain(range), markdown = document.markdown(range)
        if text == markdown { clipboard.string = text } else { clipboard.setItems([[UTType.utf8PlainText.identifier: text, Self.blocksType: Data(markdown.utf8)]]) }
    }

    var copiedMarkdown: String? {
        if clipboard.contains(pasteboardTypes: [Self.blocksType]), let data = clipboard.data(forPasteboardType: Self.blocksType) { return String(decoding: data, as: UTF8.self) }
        return clipboard.string
    }

    public override func copy(_ sender: Any?) {
        guard let s = selection else { return }
        copyBlocks(document.withSubtrees(s.lowerBound..<(s.upperBound + 1)))
    }

    public override func cut(_ sender: Any?) {
        guard let s = selection else { return }
        copy(sender)
        guard !readOnly else { return }
        show(document.remove(document.withSubtrees(s.lowerBound..<(s.upperBound + 1)), before: place))
    }

    public override func paste(_ sender: Any?) {
        if pasteAttachments() { return }
        guard let s = selection, let text = copiedMarkdown else { return }
        show(document.paste(text, after: document.withSubtrees(s.lowerBound..<(s.upperBound + 1)), before: place))
    }

    public override func selectAll(_ sender: Any?) { perform(.selectAll) }
}
#endif
