// Tables: moving through cells, rows and columns.

#if canImport(UIKit)
import SunderstoneBlocks
import UIKit

enum TableAction: CaseIterable {
    case rowBelow, rowAbove, columnRight, columnLeft, rowUp, rowDown, columnBack, columnForward, left, center, right, removeRow, removeColumn

    var title: String {
        switch self {
        case .rowBelow: tr("Строка ниже")
        case .rowAbove: tr("Строка выше")
        case .columnRight: tr("Столбец справа")
        case .columnLeft: tr("Столбец слева")
        case .rowUp: tr("Сдвинуть строку вверх")
        case .rowDown: tr("Сдвинуть строку вниз")
        case .columnBack: tr("Сдвинуть столбец влево")
        case .columnForward: tr("Сдвинуть столбец вправо")
        case .left: tr("По левому краю")
        case .center: tr("По центру")
        case .right: tr("По правому краю")
        case .removeRow: tr("Удалить строку")
        case .removeColumn: tr("Удалить столбец")
        }
    }

    var icon: String {
        switch self {
        case .rowBelow: "arrow.down.to.line"
        case .rowAbove: "arrow.up.to.line"
        case .columnRight: "arrow.right.to.line"
        case .columnLeft: "arrow.left.to.line"
        case .rowUp: "arrow.up"
        case .rowDown: "arrow.down"
        case .columnBack: "arrow.left"
        case .columnForward: "arrow.right"
        case .left: "text.alignleft"
        case .center: "text.aligncenter"
        case .right: "text.alignright"
        case .removeRow, .removeColumn: "minus.square"
        }
    }

    var words: String {
        switch self {
        case .rowBelow, .rowAbove: "row добавить"
        case .columnRight, .columnLeft: "column добавить"
        case .rowUp, .rowDown: "row move"
        case .columnBack, .columnForward: "column move"
        case .left, .center, .right: "align"
        case .removeRow, .removeColumn: "delete remove"
        }
    }
}

extension BlockEditorView {
    /// Into a cell: at the end of its text, at the start, or nearest to `x`.
    func goToCell(_ i: Int, _ at: CellIndex, end: Bool) {
        let b = document.blocks[i], t = tableLayout(i), at = t.fits(at)
        let n = end ? NoteBlock.parsedCell(t.table.cell(at)).text.length : 0
        go(to: .cell(b.id, at, n..<n))
    }

    func goToCell(_ i: Int, _ at: CellIndex, x: CGFloat, fromBelow: Bool) {
        let at = tableLayout(i).fits(at), f = textFrame(i, at)
        let n = character(at: CGPoint(x: x, y: fromBelow ? f.maxY - style.lineHeight / 2 : f.minY + style.lineHeight / 2), in: i, cell: at)
        go(to: .cell(document.blocks[i].id, at, n..<n))
    }

    /// Keys that do something else in a cell. false: as in any block.
    func cellKey(_ c: Command, _ i: Int, _ at: CellIndex) -> Bool {
        let t = tableLayout(i).table, last = CellIndex(t.rows - 1, t.columns - 1)
        switch c {
        case .tab:
            if at == last { run(.rowBelow, i, toColumn: 0) } else { selectCell(i, at.column < last.column ? CellIndex(at.row, at.column + 1) : CellIndex(at.row + 1, 0)) }
        case .backtab:
            guard at != CellIndex(0, 0) else { return true }
            selectCell(i, at.column > 0 ? CellIndex(at.row, at.column - 1) : CellIndex(at.row - 1, last.column))
        case .enter:
            if at.row == last.row { run(.rowBelow, i) } else { goToCell(i, CellIndex(at.row + 1, at.column), end: true) }
        case .lineBreak: textView.insertText("\n", plain: true)
        case .up, .down:
            let row = at.row + (c == .up ? -1 : 1)
            guard (0...last.row).contains(row), let p = textView.selectedTextRange?.start else { return false }
            let x = goalX ?? textView.convert(textView.caretRect(for: p), to: self).midX
            goToCell(i, CellIndex(row, at.column), x: x, fromBelow: c == .up)
            goalX = x
        case .left:
            guard at != CellIndex(0, 0) else { return false }
            goToCell(i, at.column > 0 ? CellIndex(at.row, at.column - 1) : CellIndex(at.row - 1, last.column), end: true)
        case .right:
            guard at != last else { return false }
            goToCell(i, at.column < last.column ? CellIndex(at.row, at.column + 1) : CellIndex(at.row + 1, 0), end: false)
        // Joining cells or taking the table for a list makes no sense.
        case .deleteForward, .toggleTask: break
        default: return false
        }
        return true
    }

    /// Tab goes into a cell with all of its text selected, as in a table of
    /// any other program.
    private func selectCell(_ i: Int, _ at: CellIndex) {
        let n = NoteBlock.parsedCell(tableLayout(i).table.cell(at)).text.length
        go(to: .cell(document.blocks[i].id, at, 0..<n))
        // Going through the cells isn't choosing text to format.
        bar.hide()
    }

    /// Changes rows or columns around a cell (the edited one, or the last).
    func run(_ a: TableAction, _ i: Int, at: CellIndex? = nil, toColumn: Int? = nil) {
        guard document.blocks.indices.contains(i), var t = document.blocks[i].table else { return }
        let here = at ?? editedCell ?? CellIndex(t.rows - 1, t.columns - 1)
        var to = here
        switch a {
        case .rowBelow: to.row += 1; t.insertRow(to.row)
        case .rowAbove: to.row = max(1, to.row); t.insertRow(to.row)
        case .columnRight: to.column += 1; t.insertColumn(to.column)
        case .columnLeft: t.insertColumn(to.column)
        case .rowUp, .rowDown:
            to.row += a == .rowUp ? -1 : 1
            guard (0..<t.rows).contains(to.row) else { return }
            t.moveRow(here.row, to: to.row)
        case .columnBack, .columnForward:
            to.column += a == .columnBack ? -1 : 1
            guard (0..<t.columns).contains(to.column) else { return }
            t.moveColumn(here.column, to: to.column)
        case .left: t.align(here.column, .left)
        case .center: t.align(here.column, .center)
        case .right: t.align(here.column, .right)
        case .removeRow: guard t.removeRow(here.row) else { return }
        case .removeColumn: guard t.removeColumn(here.column) else { return }
        }
        if let toColumn { to.column = toColumn }
        to = CellIndex(min(max(0, to.row), t.rows - 1), min(max(0, to.column), t.columns - 1))
        document.endTyping()
        var b = document.blocks[i]
        b.setText(t.text)
        let n = NoteBlock.parsedCell(t.cell(to)).text.length
        let after = Place.cell(b.id, to, n..<n)
        show(Edit(change: document.replace(i..<(i + 1), with: [b], before: place, after: after), place: after))
    }

    /// Text copied from a table or a spreadsheet goes into cells, other text
    /// into this one.
    func pasteCells(_ text: String, _ i: Int, _ at: CellIndex) {
        guard var t = document.blocks[i].table else { return }
        let text = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines)
        let selected = textView.selectedRange.range
        var rows: [[String]] = []
        if let copied = TableText(text) {
            rows = (0..<copied.rows).map { r in (0..<copied.columns).map { copied.cell(CellIndex(r, $0)) } }
        } else if text.contains("\t") {
            rows = text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        }
        var b = document.blocks[i]
        let after: Place
        if rows.isEmpty {
            let piece = NoteBlock.parsedCell(text).text, n = selected.lowerBound + piece.length
            b.setCell(at, BlockText.rich(textView.stack.storage).replacing(selected, with: piece))
            after = .cell(b.id, at, n..<n)
        } else {
            while t.rows < at.row + rows.count { t.insertRow(t.rows) }
            while t.columns < at.column + (rows.map(\.count).max() ?? 0) { t.insertColumn(t.columns) }
            for (r, row) in rows.enumerated() { for (c, s) in row.enumerated() { t.setCell(CellIndex(at.row + r, at.column + c), s) } }
            b.setText(t.text)
            let n = NoteBlock.parsedCell(t.cell(at)).text.length
            after = .cell(b.id, at, n..<n)
        }
        document.endTyping()
        show(Edit(change: document.replace(i..<(i + 1), with: [b], before: place, after: after), place: after))
    }
}
#endif
