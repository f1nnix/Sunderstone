// Editing the text of a block.

#if canImport(UIKit)
import SunderstoneBlocks
public import UIKit

extension BlockEditorView: UITextViewDelegate {
    var edited: Int? { editedID.flatMap(document.index(of:)) }

    /// What the text view holds: the text of a block or of one cell.
    struct Field {
        /// The look of the text.
        var type: BlockType
        var parsed: ParsedText
        var align = NSTextAlignment.natural
    }

    func field(_ i: Int) -> Field {
        let b = document.blocks[i]
        guard let at = editedCell, b.type == .table else { return Field(type: b.type, parsed: b.parsed) }
        let t = tableLayout(i).table
        return Field(type: TableLayout.type(at), parsed: NoteBlock.parsedCell(t.cell(at)), align: TableLayout.align(t, at.column))
    }

    /// The block with other text where the caret is.
    private func putting(_ rich: RichText, _ b: NoteBlock) -> NoteBlock {
        var b = b
        if let at = editedCell { b.setCell(at, rich) } else if b.type.isRich { b.setRich(rich) } else { b.setText(rich.string) }
        return b
    }

    private func placed(_ id: NoteBlock.ID, _ range: Range<Int>) -> Place { editedCell.map { .cell(id, $0, range) } ?? .text(id, range) }
    private var caret: Range<Int> { textView.selectedRange.range }

    // MARK: Changes from the text view

    /// There Tab is a part of the text.
    var isInCode: Bool { edited.map { if case .code = document.blocks[$0].type { true } else { false } } ?? false }

    /// Return and Tab change blocks, not the text.
    func typed(_ text: String, at caret: NSRange) {
        guard let i = edited else { return }
        if readOnly { perform(text == "\t" ? .tab : .enter) } else if text == "\t" { perform(.tab) } else if panel.isOpen { panel.pick() } else if editedCell != nil { perform(.enter) } else { show(document.breakBlock(i, caret.range, before: place)) }
        // Nothing came of it: the text as the note has it.
        if let i = edited, let place, textView.stack.storage.string != field(i).parsed.text.string { go(to: place, reveal: false) }
    }

    public func textViewDidChange(_ view: UITextView) {
        guard !isSettingText, let i = edited else { return }
        goalX = nil
        // Text that an input method is still composing isn't in the note yet.
        if view.markedTextRange == nil { takeText(i) }
        fitHeight(i)
        placeCaret(.typing)
        revealCaret()
        updatePanel()
    }

    private func takeText(_ i: Int) {
        var b = document.blocks[i]
        let field = field(i), type = field.type
        let before = place, storage = textView.stack.storage
        var rich = type.isRich ? BlockText.rich(storage) : RichText(storage.string)
        if type == .title, rich.string.contains("\n") { rich = RichText(rich.string.replacingOccurrences(of: "\n", with: " ")) }
        var at = caret.upperBound
        let grew = rich.length == field.parsed.text.length + 1

        // `**x**` typed: the marks as text first, so that undo brings them back.
        if grew, type.isRich, let made = InlineShortcut.apply(rich, caret: at) {
            b = putting(rich, b)
            document.replace(i..<(i + 1), with: [b], before: before, after: placed(b.id, at..<at), typing: b.id)
            document.endTyping()
            rich = made.text
            b = putting(rich, b)
            let after = placed(b.id, made.caret..<made.caret)
            document.replace(i..<(i + 1), with: [b], before: placed(b.id, at..<at), after: after)
            at = made.caret
            place = after
            edit(i, at..<at, cell: editedCell)
            typing([], nil, i)
            return changed()
        }

        b = putting(rich, b)
        let now = placed(b.id, caret)
        if b != document.blocks[i] {
            let hint = type == .title && document.title.isEmpty != b.text.isEmpty
            document.replace(i..<(i + 1), with: [b], before: before, after: now, typing: b.id)
            if hint { views[b.id]?.show(b, style, images, size: frame(i).size) }
            changed()
        }
        place = now
        // `## `, `- `, `[] ` at the start turn the block into another kind.
        if grew, editedCell == nil, at <= 7, let last = rich.slice(max(0, at - 1)..<at).string.last, " `-".contains(last) {
            document.endTyping()
            if let e = document.shortcut(i, typed: rich.slice(0..<at).string, before: now) { return show(e) }
        }
        if type == .title, storage.string != rich.string { return edit(i, at..<at) }
        restyle(rich, i)
    }

    /// Colours tags and addresses as they are typed. Only attributes that
    /// differ are set; the text and the caret stay.
    private func restyle(_ rich: RichText, _ i: Int) {
        let field = field(i)
        if !field.type.isRich { guard case .code = field.type else { return } }
        let storage = textView.stack.storage
        let parsed = field.parsed
        let want = BlockText.make(rich, parsed.text.length == rich.length ? parsed.decorations : [], field.type, style, field.align)
        if want.string != storage.string {
            isSettingText = true
            textView.replaceText { storage.setAttributedString(want) }
            isSettingText = false
            return
        }
        guard !storage.isEqual(to: want) else { return }
        storage.beginEditing()
        want.enumerateAttributes(in: NSRange(location: 0, length: want.length)) { a, r, _ in
            var whole = NSRange()
            let has = storage.attributes(at: r.location, longestEffectiveRange: &whole, in: r)
            if whole != r || !(has as NSDictionary).isEqual(to: a) { storage.setAttributes(a, range: r) }
        }
        storage.endEditing()
    }

    public func textViewDidChangeSelection(_ view: UITextView) {
        guard !isSettingText, let id = editedID else { return }
        guard view.markedTextRange == nil else { return placeCaret(.typing) }
        // Typing reports its place itself.
        if let i = edited, field(i).parsed.text.length == textView.stack.storage.length {
            place = placed(id, caret)
            placeCaret(.glide)
        }
        fixTypingAttributes()
        revealCaret()
        updatePanel()
        updateBar()
    }

    /// What is typed next to a link or code isn't part of it.
    func fixTypingAttributes() {
        guard let i = edited else { return }
        let storage = textView.stack.storage
        let at = textView.selectedRange.location
        guard textView.selectedRange.length == 0 else { return }
        func attributes(_ n: Int) -> [NSAttributedString.Key: Any] { n >= 0 && n < storage.length ? storage.attributes(at: n, effectiveRange: nil) : [:] }
        let left = attributes(at - 1), right = attributes(at)
        var marks = Marks(rawValue: left[.blockMarks] as? Int ?? (at == 0 ? right[.blockMarks] as? Int ?? 0 : 0))
        if marks.contains(.code), !Marks(rawValue: right[.blockMarks] as? Int ?? 0).contains(.code) || at == 0 { marks.remove(.code) }
        var span: Span?
        if let l = left[.blockSpan] as? SpanBox, let r = right[.blockSpan] as? SpanBox, l == r { span = l.span }
        typing(marks, span, i)
    }

    private func typing(_ marks: Marks, _ span: Span?, _ i: Int) {
        let f = field(i)
        textView.typingAttributes = BlockText.attributes(marks, span, f.type, style, f.align)
    }

    /// A line more or less: the blocks below move at once.
    private func fitHeight(_ i: Int) {
        if let at = editedCell {
            // Every key can make a column wider.
            let t = tableLayout(i), f = textFrame(i, at)
            if textView.stack.container.width != f.width { textView.stack.container.width = f.width }
            if textView.frame != f { UIView.performWithoutAnimation { textView.frame = f } }
            views[document.blocks[i].id]?.show(document.blocks[i], style, images, size: CGSize(width: frame(i).width, height: t.height + 2 * style.padY))
            maskEdited(i)
            return setEditedHeight(i, t.height + 2 * style.padY)
        }
        let b = document.blocks[i], inset = style.inset(b.type)
        let height = textView.stack.height + inset.top + inset.bottom + 2 * style.padY
        setEditedHeight(i, height)
    }

    // MARK: Keys

    func editKey(_ c: Command) {
        guard let i = edited else { return }
        let b = document.blocks[i], n = textView.stack.storage.length
        if let at = editedCell, cellKey(c, i, at) { return }
        switch c {
        case .escape: go(to: .blocks(anchor: b.id, head: b.id), reveal: false)
        case .enter: show(document.breakBlock(i, caret, before: place))
        case .lineBreak: if b.type.isOneLine { show(document.breakBlock(i, caret, before: place)) } else { textView.insertText("\n", plain: true) }
        case .tab, .backtab:
            if case .code = b.type, c == .tab { return textView.insertText("\t") }
            guard let change = document.nest(i..<(i + 1), by: c == .tab ? 1 : -1, place: place) else { return }
            show(change, animated: true)
            if let p = place { go(to: p, reveal: false) }
            changed()
        case .up, .down: leave(i, up: c == .up)
        case .left:
            guard let j = document.shown(before: i) else { return }
            let to = document.blocks[j], end = to.parsed.text.length
            if to.type == .table { return goToCell(j, CellIndex(Int.max, Int.max), end: true) }
            go(to: canWrite(j) ? .text(to.id, end..<end) : .blocks(anchor: to.id, head: to.id))
        case .right:
            guard let j = document.shown(after: i) else { return }
            let to = document.blocks[j]
            if to.type == .table { return goToCell(j, CellIndex(0, 0), end: false) }
            go(to: canWrite(j) ? .text(to.id, 0..<0) : .blocks(anchor: to.id, head: to.id))
        case .extendUp, .extendDown:
            guard let j = c == .extendUp ? document.shown(before: i) : document.shown(after: i) else { return }
            go(to: .blocks(anchor: b.id, head: document.blocks[j].id))
        case .selectAll:
            if caret == 0..<n { navigateToAll() } else { textView.selectedRange = NSRange(location: 0, length: n) }
        case .moveUp, .moveDown: moveBlocks(i..<(i + 1), up: c == .moveUp)
        // What is folded away is seen before it's changed.
        case .deleteForward: if document.isFolded(i) { fold(i, false) } else { show(document.deleteAtEnd(i, before: place), animated: true) }
        case .duplicate: show(document.duplicate(document.subtree(i), before: place))
        case .toggleTask: toggleTasks(i..<(i + 1))
        case .bold: toggle(.bold)
        case .italic: toggle(.italic)
        case .strike: toggle(.strike)
        case .highlight: toggle(.highlight)
        case .code: toggle(.code)
        case .link: makeLink()
        default: break
        }
    }

    private func navigateToAll() {
        go(to: .blocks(anchor: document.blocks[0].id, head: document.blocks[document.blocks.count - 1].id), reveal: false)
    }

    /// Over the edge of a block, keeping the caret's column.
    func leave(_ i: Int, up: Bool) {
        guard let position = textView.selectedTextRange?.start else { return }
        let x = goalX ?? textView.convert(textView.caretRect(for: position), to: self).midX
        guard let j = up ? document.shown(before: i) : document.shown(after: i) else {
            textView.selectedRange = NSRange(location: up ? 0 : textView.stack.storage.length, length: 0)
            return
        }
        let to = document.blocks[j]
        if to.type == .table {
            let t = tableLayout(j), column = t.index(at: CGPoint(x: x - frame(j).minX - style.padX + shift(j), y: 0)).column
            goToCell(j, CellIndex(up ? t.table.rows - 1 : 0, column), x: x, fromBelow: up)
            goalX = x
            return
        }
        guard canWrite(j) else { return go(to: .blocks(anchor: to.id, head: to.id)) }
        let f = textFrame(j), line = style.text(to.type).lineHeight
        let at = character(at: CGPoint(x: x, y: up ? f.maxY - line / 2 : f.minY + line / 2), in: j)
        go(to: .text(to.id, at..<at))
        goalX = x
    }

    /// The caret position nearest to a point of the editor.
    func character(at p: CGPoint, in i: Int, cell: CellIndex? = nil) -> Int {
        let b = document.blocks[i], f = textFrame(i, cell)
        let stack: TextStack
        if let cell {
            if editedID == b.id, editedCell == cell { stack = textView.stack } else if let s = views[b.id]?.cell(cell) { stack = s } else { return 0 }
        } else if let v = views[b.id], editedID != b.id { stack = v.stack } else if editedID == b.id { stack = textView.stack } else {
            stack = TextStack()
            stack.set(BlockText.make(b, style), b.type, style, width: f.width)
        }
        guard stack.storage.length > 0 else { return 0 }
        _ = stack.height
        var fraction: CGFloat = 0
        let at = CGPoint(x: min(max(p.x - f.minX, 0), f.width), y: min(max(p.y - f.minY, 0), stack.height - 1))
        let n = stack.manager.characterIndex(for: at, in: stack.container, fractionOfDistanceBetweenInsertionPoints: &fraction)
        let s = stack.storage.string as NSString
        let whole = s.rangeOfComposedCharacterSequence(at: min(n, s.length - 1))
        guard fraction > 0.5, s.character(at: whole.location) != 0x0A else { return n >= s.length ? s.length : whole.location }
        return whole.upperBound
    }

    func deleteAtStart() -> Bool {
        guard let i = edited else { return false }
        if editedCell != nil || readOnly { return true }
        if let e = document.deleteAtStart(i, before: place) {
            show(e)
        } else if let j = document.shown(before: i), !document.blocks[j].type.isEditable || document.blocks[i].type == .paragraph {
            let above = document.blocks[j]
            go(to: .blocks(anchor: above.id, head: above.id))
        }
        return true
    }

    // MARK: Formatting

    func toggle(_ mark: Marks) {
        guard let i = edited, field(i).type.isRich else { return }
        if caret.isEmpty {
            var marks = Marks(rawValue: textView.typingAttributes[.blockMarks] as? Int ?? 0)
            if marks.contains(mark) { marks.subtract(mark) } else { marks.insert(mark) }
            return typing(marks, nil, i)
        }
        change(i, putting(BlockText.rich(textView.stack.storage).toggling(mark, in: caret), document.blocks[i]))
    }

    func makeLink() {
        guard let i = edited, !caret.isEmpty, field(i).type.isRich else { return }
        let rich = BlockText.rich(textView.stack.storage)
        let has = rich.slice(caret).runs.contains { $0.span != nil }
        let text = rich.slice(caret).string
        let pasted = clipboard.hasURLs ? clipboard.url?.absoluteString : nil
        change(i, putting(rich.linking(caret, to: has ? nil : (pasted.map { .link(destination: $0) } ?? .wiki(target: text))), document.blocks[i]))
    }

    private func change(_ i: Int, _ b: NoteBlock) {
        guard b != document.blocks[i] else { return }
        document.endTyping()
        show(document.replace(i..<(i + 1), with: [b], before: place, after: place), animated: true)
        if let p = place { go(to: p, reveal: false) }
        updateBar()
        changed()
    }

    // MARK: Clipboard

    func copyText(cut: Bool) {
        guard let i = edited, !caret.isEmpty else { return }
        let piece = field(i).type.isRich ? InlineWriter.write(BlockText.rich(textView.stack.storage).slice(caret)) : (textView.stack.storage.string as NSString).substring(with: textView.selectedRange)
        clipboard.string = piece
        if cut { textView.insertText("") }
    }

    func pasteText() {
        if !readOnly, pasteAttachments() { return }
        guard let i = edited, let text = clipboard.string else { return }
        if readOnly { return textView.insertText(text.replacingOccurrences(of: "\n", with: " ")) }
        // An address over selected text makes a link of it.
        if !caret.isEmpty, field(i).type.isRich, !text.contains(where: \.isWhitespace), text.hasPrefix("http://") || text.hasPrefix("https://") {
            return change(i, putting(BlockText.rich(textView.stack.storage).linking(caret, to: .link(destination: text)), document.blocks[i]))
        }
        if let at = editedCell { return pasteCells(text, i, at) }
        // In code and formulas copied code is only text.
        let type = field(i).type
        show(document.paste(type.isRich || type == .title ? copiedMarkdown ?? text : text, i, caret, before: place))
    }

    // MARK: The `/` menu and names after `[[`

    /// The panel follows what is typed after `/` or `[[`.
    private func updatePanel() {
        guard let i = edited, field(i).type.isRich, caret.isEmpty else { return panel.close() }
        let s = textView.stack.storage.string as NSString, at = caret.lowerBound
        let line = s.substring(with: NSRange(location: max(0, at - 60), length: min(60, at)))
        if let r = line.range(of: "[[", options: .backwards), !line[r.upperBound...].contains(where: { "]\n".contains($0) }) {
            let query = String(line[r.upperBound...])
            let names = noteNames(query).prefix(8)
            let start = at - query.utf16.count - 2
            return openPanel(names.map { name in
                MenuPanel.Item(title: name, icon: "doc.text") { [weak self] in self?.insertLink(name, over: start..<at) }
            }, at: start, key: "[[")
        }
        if let slash = line.lastIndex(of: "/"), slash == line.startIndex && at <= 60 || (slash > line.startIndex && line[line.index(before: slash)].isWhitespace) {
            let query = line[line.index(after: slash)...].lowercased()
            let start = at - query.utf16.count - 1
            // Closed with Esc: stays closed until the next `/`.
            guard !query.contains(" "), panel.dismissed != start else { return panel.close() }
            let items = actions(over: start..<at).filter { query.isEmpty || $0.title.lowercased().contains(query) || $0.words.contains { $0.hasPrefix(query) } }
            return openPanel(items, at: start, key: "/")
        }
        panel.dismissed = nil
        panel.close()
    }

    private func openPanel(_ items: [MenuPanel.Item], at start: Int, key: String) {
        guard !items.isEmpty, let p = textView.position(from: textView.beginningOfDocument, offset: start) else { return panel.close() }
        let caret = textView.convert(textView.caretRect(for: p), to: self)
        panel.open(items, under: caret, in: self, start: start)
    }

    private func insertLink(_ name: String, over range: Range<Int>) {
        guard let i = edited else { return }
        let b = putting(BlockText.rich(textView.stack.storage).replacing(range, with: RichText([Run(name, span: .wiki(target: name))])), document.blocks[i])
        document.endTyping()
        let at = range.lowerBound + name.utf16.count, after = placed(b.id, at..<at)
        show(Edit(change: document.replace(i..<(i + 1), with: [b], before: place, after: after), place: after))
    }

    private func actions(over range: Range<Int>) -> [MenuPanel.Item] {
        func item(_ title: String, _ icon: String, _ words: String, _ body: @escaping (BlockEditorView, Int) -> Void) -> MenuPanel.Item {
            MenuPanel.Item(title: title, icon: icon, words: words.split(separator: " ").map(String.init)) { [weak self] in
                guard let self, let i = edited else { return }
                // The `/…` goes first, then the action.
                let b = putting(BlockText.rich(textView.stack.storage).replacing(range, with: RichText()), document.blocks[i])
                document.endTyping()
                let p = placed(b.id, range.lowerBound..<range.lowerBound)
                show(Edit(change: document.replace(i..<(i + 1), with: [b], before: place, after: p), place: p))
                body(self, i)
            }
        }
        if editedCell != nil {
            return TableAction.allCases.map { a in item(a.title, a.icon, a.words) { e, i in e.run(a, i) } }
        }
        func to(_ type: BlockType) -> (BlockEditorView, Int) -> Void { { e, i in e.show(e.document.convert(i..<(i + 1), to: type, before: e.place)) } }
        return [
            item(tr("Текст"), "text.alignleft", "text абзац", to(.paragraph)),
            item(tr("Заголовок 1"), "textformat.size.larger", "h1 heading", to(.heading(1))),
            item(tr("Заголовок 2"), "textformat.size", "h2 heading", to(.heading(2))),
            item(tr("Заголовок 3"), "textformat.size.smaller", "h3 heading", to(.heading(3))),
            item(tr("Список"), "list.bullet", "list bullet", to(.bullet)),
            item(tr("Нумерованный список"), "list.number", "number ordered", to(.ordered)),
            item(tr("Задача"), "checkmark.circle", "task todo", to(.task(" "))),
            item(tr("Цитата"), "text.quote", "quote", to(.quote)),
            item(tr("Код"), "chevron.left.forwardslash.chevron.right", "code", to(.code(info: ""))),
            item(tr("Таблица"), "tablecells", "table") { e, i in e.insertTable(at: i) },
            item(tr("Линия"), "minus", "line hr divider") { e, i in e.insertRule(at: i) },
            item(tr("Переместить выше"), "arrow.up", "move up") { e, i in e.moveBlocks(i..<(i + 1), up: true) },
            item(tr("Переместить ниже"), "arrow.down", "move down") { e, i in e.moveBlocks(i..<(i + 1), up: false) },
            item(tr("Дублировать"), "plus.square.on.square", "duplicate copy") { e, i in e.show(e.document.duplicate(e.document.subtree(i), before: e.place)) },
            item(tr("Удалить"), "trash", "delete remove") { e, i in e.show(e.document.remove(i..<(i + 1), before: e.place)) },
        ]
    }

    // MARK: Format bar

    func updateBar() {
        guard UIDevice.current.userInterfaceIdiom == .mac, textView.isFirstResponder, let i = edited, field(i).type.isRich, !caret.isEmpty, let r = textView.selectedTextRange else { return bar.hide() }
        let first = textView.convert(textView.firstRect(for: r), to: self)
        bar.show(over: first, in: self, marks: BlockText.rich(textView.stack.storage).marks(in: caret))
    }
}

extension UITextView {
    /// A new line inside the block, past the delegate's Return.
    func insertText(_ text: String, plain: Bool) {
        guard let r = selectedTextRange else { return }
        replace(r, withText: text)
    }
}
#endif
