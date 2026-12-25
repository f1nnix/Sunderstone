// What the menu bar, the palette and the user's own keys can ask of the
// editor, in both modes.

#if canImport(UIKit)
import KonijnBlocks
public import UIKit

public enum EditorCommand: String, CaseIterable, Sendable {
    case bold, italic, strike, highlight, code, link
    case paragraph, heading1, heading2, heading3, bullet, ordered, task, quote, codeBlock, table, rule
    case toggleTask, indent, outdent, moveUp, moveDown, duplicate, remove
    case undo, redo

    public var title: String {
        switch self {
        case .bold: "Жирный"
        case .italic: "Курсив"
        case .strike: "Зачёркнутый"
        case .highlight: "Выделить цветом"
        case .code: "Код в строке"
        case .link: "Ссылка"
        case .paragraph: "Текст"
        case .heading1: "Заголовок 1"
        case .heading2: "Заголовок 2"
        case .heading3: "Заголовок 3"
        case .bullet: "Список"
        case .ordered: "Нумерованный список"
        case .task: "Задача"
        case .quote: "Цитата"
        case .codeBlock: "Блок кода"
        case .table: "Таблица"
        case .rule: "Линия"
        case .toggleTask: "Отметить задачу"
        case .indent: "Вложить"
        case .outdent: "Вынести"
        case .moveUp: "Переместить блок выше"
        case .moveDown: "Переместить блок ниже"
        case .duplicate: "Дублировать блок"
        case .remove: "Удалить блок"
        case .undo: "Отменить"
        case .redo: "Повторить"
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
        var range = i..<(i + 1)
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
            case .image: found
            case .embed: true
            default: false
            }
        }
        guard !list.isEmpty else { return }
        let heights = list.map { ($0, measurer.height(document.blocks[$0], column: column)) }
        for i in list { if let v = views.removeValue(forKey: document.blocks[i].id) { recycle(v) } }
        setHeights(heights)
        setNeedsLayout()
    }

    /// The caret or the picked block gets the keyboard.
    public func focus() {
        if let p = place { return go(to: p, reveal: false) }
        // Without a caret yet, it goes to what is on the screen: the note
        // stays where it is.
        let low = contentOffset.y + bounds.height
        guard let i = document.blocks.indices.dropFirst(max(topBlock, document.bodyStart)).first(where: { tops[$0] >= contentOffset.y - 1 && document.blocks[$0].type.isEditable && document.blocks[$0].type != .table }), tops[i] < low else { return startWriting() }
        go(to: .text(document.blocks[i].id, 0..<0), reveal: false)
    }

    /// Neither mode: just reading.
    public func rest() { leave() }

    public var isActive: Bool { textView.isFirstResponder || isFirstResponder }
}
#endif
