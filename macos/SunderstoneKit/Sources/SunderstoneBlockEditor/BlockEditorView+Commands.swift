// What the menu bar, the palette and the user's own keys can ask of the
// editor, in both modes.

#if canImport(UIKit)
import SunderstoneBlocks
public import UIKit

public enum EditorCommand: String, CaseIterable, Sendable {
    case bold, italic, strike, highlight, code, link
    case paragraph, heading1, heading2, heading3, bullet, ordered, task, quote, codeBlock, table, rule
    case toggleTask, indent, outdent, moveUp, moveDown, duplicate, remove
    case undo, redo

    public var title: String {
        switch self {
        case .bold: tr("Жирный")
        case .italic: tr("Курсив")
        case .strike: tr("Зачёркнутый")
        case .highlight: tr("Выделить цветом")
        case .code: tr("Код в строке")
        case .link: tr("Ссылка")
        case .paragraph: tr("Текст")
        case .heading1: tr("Заголовок 1")
        case .heading2: tr("Заголовок 2")
        case .heading3: tr("Заголовок 3")
        case .bullet: tr("Список")
        case .ordered: tr("Нумерованный список")
        case .task: tr("Задача")
        case .quote: tr("Цитата")
        case .codeBlock: tr("Блок кода")
        case .table: tr("Таблица")
        case .rule: tr("Линия")
        case .toggleTask: tr("Отметить задачу")
        case .indent: tr("Вложить")
        case .outdent: tr("Вынести")
        case .moveUp: tr("Переместить блок выше")
        case .moveDown: tr("Переместить блок ниже")
        case .duplicate: tr("Дублировать блок")
        case .remove: tr("Удалить блок")
        case .undo: tr("Отменить")
        case .redo: tr("Повторить")
        }
    }

    public var icon: String {
        switch self {
        case .bold: "bold"
        case .italic: "italic"
        case .strike: "strikethrough"
        case .highlight: "highlighter"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .link: "link"
        case .paragraph: "text.alignleft"
        case .heading1: "textformat.size.larger"
        case .heading2: "textformat.size"
        case .heading3: "textformat.size.smaller"
        case .bullet: "list.bullet"
        case .ordered: "list.number"
        case .task: "checkmark.circle"
        case .quote: "text.quote"
        case .codeBlock: "curlybraces"
        case .table: "tablecells"
        case .rule: "minus"
        case .toggleTask: "checkmark.circle.fill"
        case .indent: "increase.indent"
        case .outdent: "decrease.indent"
        case .moveUp: "arrow.up"
        case .moveDown: "arrow.down"
        case .duplicate: "plus.square.on.square"
        case .remove: "trash"
        case .undo: "arrow.uturn.backward"
        case .redo: "arrow.uturn.forward"
        }
    }

    /// The type of block it makes.
    var type: BlockType? {
        switch self {
        case .paragraph: .paragraph
        case .heading1: .heading(1)
        case .heading2: .heading(2)
        case .heading3: .heading(3)
        case .bullet: .bullet
        case .ordered: .ordered
        case .task: .task(" ")
        case .quote: .quote
        case .codeBlock: .code(info: "")
        default: nil
        }
    }

    var key: Command? {
        switch self {
        case .bold: .bold
        case .italic: .italic
        case .strike: .strike
        case .highlight: .highlight
        case .code: .code
        case .link: .link
        case .toggleTask: .toggleTask
        case .indent: .tab
        case .outdent: .backtab
        case .moveUp: .moveUp
        case .moveDown: .moveDown
        case .duplicate: .duplicate
        case .undo: .undo
        case .redo: .redo
        default: nil
        }
    }
}

extension BlockEditorView {
    /// Whether a command has something to act on.
    public func can(_ c: EditorCommand) -> Bool {
        if readOnly { return false }
        switch c {
        case .undo: return document.canUndo
        case .redo: return document.canRedo
        case .bold, .italic, .strike, .highlight, .code, .link: return edited.map { field($0).type.isRich } ?? false
        case .table, .rule: return place != nil
        // The name isn't a block to be changed whole.
        default: return place.flatMap { p in selection?.upperBound ?? document.index(of: p.id) }.map { $0 >= document.bodyStart } ?? false
        }
    }

    public func run(_ c: EditorCommand) {
        guard !readOnly else { return }
        if let key = c.key { return perform(key) }
        guard let p = place, let i = document.index(of: p.id) else { return }
        var range = document.whole(i..<(i + 1))
        if editedID == nil, let s = selection { range = s.lowerBound..<(s.upperBound + 1) }
        panel.close()
        if let type = c.type { return show(document.convert(range, to: type, before: place)) }
        switch c {
        case .remove: show(document.remove(range, before: place))
        case .table: insertTable(at: range.upperBound - 1)
        case .rule: insertRule(at: range.upperBound - 1)
        default: break
        }
    }

    func insertTable(at i: Int) {
        let table = NoteBlock(TableText(rows: 3, columns: 3)), empty = document.blocks[i].type.isRich && document.blocks[i].text.isEmpty
        let p = Place.cell(table.id, CellIndex(0, 0), 0..<0)
        let at = max(i + 1, document.textStart)
        show(Edit(change: document.replace((empty ? i : at)..<at, with: [table], before: place, after: p), place: p))
    }

    func insertRule(at i: Int) {
        let next = NoteBlock(.paragraph), empty = document.blocks[i].type.isRich && document.blocks[i].text.isEmpty
        let p = Place.text(next.id, 0..<0)
        let at = max(i + 1, document.textStart)
        show(Edit(change: document.replace((empty ? i : at)..<at, with: [NoteBlock(.rule), next], before: place, after: p), place: p))
    }

    /// The commands' keys, the user's own or these.
    public static let standardKeys: [EditorCommand: (input: String, flags: UIKeyModifierFlags)] = [
        .undo: ("z", .command), .redo: ("z", [.command, .shift]),
        .moveUp: (UIKeyCommand.inputUpArrow, [.command, .alternate]), .moveDown: (UIKeyCommand.inputDownArrow, [.command, .alternate]),
        .duplicate: ("d", .command), .toggleTask: ("\r", .command),
        .bold: ("b", .command), .italic: ("i", .command), .strike: ("x", [.command, .shift]), .highlight: ("h", [.command, .shift]), .code: ("e", .command), .link: ("k", .command),
    ]
    public static var keys = standardKeys { didSet { makeKeys() } }

    /// Files of the folder came, went or changed: pictures that weren't
    /// there and embedded notes are looked up again.
    public func lookAgain() {
        let found = images.forgetMissing()
        let list = document.blocks.indices.filter { i in
            switch document.blocks[i].type {
            case .image, .gallery: found
            case .embed(let ref): images.shownKind(ref) == nil || images.isStale(ref)
            default: false
            }
        }
        guard !list.isEmpty else { return }
        let heights = list.map { ($0, measurer.height(document.blocks[$0], column: column)) }
        for i in list { if let v = views.removeValue(forKey: document.blocks[i].id) { v.forget(); recycle(v) } }
        setHeights(heights)
        setNeedsLayout()
    }

    /// The caret or the picked block gets the keyboard.
    public func focus() {
        if let p = place { return go(to: p, reveal: false) }
        guard document.textStart < rows.count else { return startWriting() }
        // Nothing is picked yet: the first block that begins on the screen,
        // so that the note stays where it is.
        let top = max(topBlock, document.textStart), low = contentOffset.y + bounds.height
        let i = (top..<rows.count).first { tops[$0] >= contentOffset.y - 1 && !rows[$0].hidden }.flatMap { tops[$0] < low ? $0 : nil } ?? document.shown(top)
        let b = document.blocks[i]
        go(to: hasNothingToPick(i) ? .text(b.id, 0..<0) : .blocks(anchor: b.id, head: b.id), reveal: false)
    }

    /// Neither mode: just reading.
    public func rest() { leave() }

    public var isActive: Bool { textView.isFirstResponder || isFirstResponder }
}
#endif
