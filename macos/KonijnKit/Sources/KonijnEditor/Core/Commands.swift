// Editing commands: smart lists, quotes, code, tables, formatting, lines.
// A port of the Rust editor's commands (src/editor/commands.rs); the rules
// and their quirks are listed in docs/spec-editor.md §4.

public import Foundation
import KonijnMarkdown

private func closingPair(_ c: Character) -> Character? {
    switch c {
    case "(": ")"
    case "[": "]"
    case "{": "}"
    default: nil
    }
}

private func wrapPair(_ c: Character) -> Character? {
    switch c {
    case "*", "_", "~", "=", "`", "\"": c
    case "(": ")"
    case "[": "]"
    case "{": "}"
    default: nil
    }
}

extension TextModel {
    // MARK: - Tables

    /// The table row at `offset`: line, cell index, cells.
    public func tableCell(at offset: Int) -> (line: Int, cell: Int, cells: [Range<Int>])? {
        let li = lineOf(offset)
        guard case let .tableRow(_, cells, _) = line(li).kind else { return nil }
        guard let ci = cells.firstIndex(where: { $0.lowerBound <= offset && offset <= $0.upperBound }) else { return nil }
        return (li, ci, cells)
    }

    /// The table around line `li`: its lines and column count.
    func tableBlock(_ li: Int) -> (lines: Range<Int>, columns: Int)? {
        guard li >= 0, li < doc.lines.count, let b = doc.lines[li].block else { return nil }
        let block = doc.blocks[b]
        guard case let .table(aligns) = block.kind else { return nil }
        return (block.lines, aligns.count)
    }

    public var inTable: Bool { tableBlock(lineOf(selection.head)) != nil }

    static func emptyRow(_ columns: Int) -> String {
        "|" + String(repeating: "   |", count: columns)
    }

    /// Unescaped pipes of a row.
    func rowPipes(_ li: Int) -> [Int] {
        let r = lineRange(li)
        return r.filter { i in text.character(at: i) == 0x7C && (i == 0 || text.character(at: i - 1) != 0x5C) }
    }

    /// The caret at the start of cell `ci` of line `li` (as the text will be
    /// after `edits`).
    static func cellStart(_ model: TextModel, line li: Int, cell ci: Int) -> Int? {
        guard li < model.doc.lines.count, case let .tableRow(_, cells, _) = model.doc.lines[li].kind, !cells.isEmpty else { return nil }
        return cells[min(ci, cells.count - 1)].lowerBound
    }

    /// Move to the next row (same column, or the first when `column` is nil),
    /// appending a row at the end of the table.
    func tableNextRow(_ li: Int, column: Int?) -> EditPlan {
        guard let (lines, cols) = tableBlock(li) else { return .none }
        var next = li + 1
        while next < lines.upperBound {
            if case .tableRow = doc.lines[next].kind { break }
            next += 1
        }
        if next < lines.upperBound, case let .tableRow(_, cells, _) = doc.lines[next].kind, !cells.isEmpty {
            let ci = column.map { min($0, cells.count - 1) } ?? 0
            return .select(.caret(cells[ci].upperBound))
        }
        let at = lineRange(lines.upperBound - 1).upperBound
        let row = "\n" + TextModel.emptyRow(cols)
        let edits = [TextEdit(at..<at, row)]
        let after = TextModel(applying(edits, to: string))
        let caret = TextModel.cellStart(after, line: lines.upperBound, cell: column ?? 0) ?? (at + 3)
        return .edit(edits, selection: .caret(caret), kind: .other)
    }

    public func insertTable() -> EditPlan {
        let sel = selection.range
        let li = lineOf(sel.lowerBound)
        let empty = lineText(li).trimmingCharacters(in: .whitespaces).isEmpty
        let lead = empty ? "" : "\n\n"
        let table = "| Column 1 | Column 2 |\n| -------- | -------- |\n|          |          |\n"
        let at = empty ? lineRange(li).lowerBound : lineRange(li).upperBound
        let start = at + lead.u16 + 2
        let range = empty ? lineRange(li) : at..<at
        return .edit([TextEdit(range, lead + table)], selection: Selection(start, start + 8), kind: .other)
    }

    public func tableAddRow() -> EditPlan {
        let li = lineOf(selection.head)
        guard let (lines, cols) = tableBlock(li) else { return .none }
        var after = li
        if case .tableRow(true, _, _) = doc.lines[li].kind, li + 1 < lines.upperBound { after = li + 1 }
        let at = lineRange(after).upperBound
        let edits = [TextEdit(at..<at, "\n" + TextModel.emptyRow(cols))]
        let model = TextModel(applying(edits, to: string))
        let caret = TextModel.cellStart(model, line: after + 1, cell: 0) ?? (at + 3)
        return .edit(edits, selection: .caret(caret), kind: .other)
    }

    public func tableDeleteRow() -> EditPlan {
        let li = lineOf(selection.head)
        guard let (lines, _) = tableBlock(li) else { return .none }
        if li == lines.lowerBound { return .none }
        if case .tableDelimiter = doc.lines[li].kind { return .none }
        let r = lineRange(li)
        let start = max(r.lowerBound - 1, 0)
        return .edit([TextEdit(start..<r.upperBound, "")], selection: .caret(start), kind: .other)
    }

    var currentColumn: Int? { tableCell(at: selection.head)?.cell }

    public func tableAddColumn() -> EditPlan {
        let li = lineOf(selection.head)
        guard let (lines, _) = tableBlock(li) else { return .none }
        let col = currentColumn ?? 0
        var edits: [TextEdit] = []
        for l in lines {
            let pipes = rowPipes(l)
            guard col + 1 < pipes.count else { continue }
            let p = pipes[col + 1]
            let cell: String
            if case .tableDelimiter = doc.lines[l].kind { cell = " --- |" } else { cell = "     |" }
            edits.append(TextEdit((p + 1)..<(p + 1), cell))
        }
        let model = TextModel(applying(edits, to: string))
        let caret = TextModel.cellStart(model, line: li, cell: col + 1) ?? mapOffset(selection.head, through: edits)
        return .edit(edits, selection: .caret(caret), kind: .other)
    }

    public func tableDeleteColumn() -> EditPlan {
        let li = lineOf(selection.head)
        guard let (lines, cols) = tableBlock(li), cols > 1 else { return .none }
        let col = currentColumn ?? 0
        var edits: [TextEdit] = []
        for l in lines {
            let pipes = rowPipes(l)
            if col + 1 < pipes.count { edits.append(TextEdit(pipes[col]..<pipes[col + 1], "")) }
        }
        let model = TextModel(applying(edits, to: string))
        let caret = TextModel.cellStart(model, line: li, cell: max(col - 1, 0)) ?? lineRange(li).lowerBound
        return .edit(edits, selection: .caret(caret), kind: .other)
    }

    // MARK: - Typing

    /// Type `typed` (a key press or IME commit) over the selection, with
    /// auto-pairing for single characters.
    public func type(_ typed: String, options: EditOptions) -> EditPlan {
        if let plan = outlineType(typed, options: options) { return plan }
        let sel = selection.range
        if typed.count == 1, let c = typed.first, options.autoPair {
            let next = scalarAfter(sel.upperBound).map(Character.init)
            let prev = scalarBefore(sel.lowerBound).map(Character.init)
            let n = c.utf16.count
            if !sel.isEmpty, let close = wrapPair(c) {
                let inner = slice(sel)
                return .edit([TextEdit(sel, "\(c)\(inner)\(close)")],
                             selection: Selection(sel.lowerBound + n, sel.upperBound + n), kind: .other)
            }
            if c == "|", options.editing, tableCell(at: sel.lowerBound) != nil {
                return .edit([TextEdit(sel, "\\|")], selection: .caret(sel.lowerBound + 2), kind: .typing)
            }
            if sel.isEmpty, ")]}`".contains(c), next == c {
                return .select(.caret(sel.upperBound + 1))
            }
            let nextFree = next.map { $0.isWhitespace || ")]},.;:".contains($0) } ?? true
            if sel.isEmpty, let close = closingPair(c), nextFree {
                return .edit([TextEdit(sel, "\(c)\(close)")], selection: .caret(sel.lowerBound + 1), kind: .typing)
            }
            if c == "`", sel.isEmpty, nextFree, prev != "`" {
                return .edit([TextEdit(sel, "``")], selection: .caret(sel.lowerBound + 1), kind: .typing)
            }
        }
        let t = typed.replacing("\r\n", with: "\n")
        return .edit([TextEdit(sel, t)], selection: .caret(sel.lowerBound + t.u16), kind: .typing)
    }

    func delete(_ r: Range<Int>) -> EditPlan {
        .edit([TextEdit(r, "")], selection: .caret(r.lowerBound), kind: .deleting)
    }

    // MARK: - Backspace and Delete

    public func backspace(options: EditOptions) -> EditPlan {
        let sel = selection.range
        if !sel.isEmpty { return delete(sel) }
        let head = sel.lowerBound
        if head == 0 { return .none }
        let li = lineOf(head)
        let l = line(li)
        if let plan = outlineBackspace(options: options) { return plan }
        if case .listItem = l.kind, let list = l.list, head == list.prefix.upperBound {
            if let task = list.task {
                return delete(task.range.lowerBound..<list.prefix.upperBound)
            } else if !list.indent.isEmpty {
                return outdent(lines: li..<(li + 1), options: options)
            } else {
                return delete(list.marker.lowerBound..<list.prefix.upperBound)
            }
        }
        if let q = l.quote, head == q.range.upperBound, l.list == nil {
            let depth = q.depth - 1
            let replacement = depth <= 0 ? "" : String(repeating: ">", count: depth) + " "
            return .edit([TextEdit(q.range, replacement)], selection: .caret(q.range.lowerBound + replacement.u16), kind: .deleting)
        }
        if options.editing, let (_, ci, cells) = tableCell(at: head), cells[ci].lowerBound == head {
            return .select(.caret(head - 1))  // snapped by the view
        }
        if let p = scalarBefore(head).map(Character.init), let n = scalarAfter(head).map(Character.init),
           closingPair(p) == n || (p == "`" && n == "`") {
            return delete((head - 1)..<(head + 1))
        }
        return delete(previousBoundary(head)..<head)
    }

    public func deleteForward(options: EditOptions) -> EditPlan {
        let sel = selection.range
        if !sel.isEmpty { return delete(sel) }
        let head = sel.lowerBound
        if head >= length { return .none }
        if options.editing, let (_, ci, cells) = tableCell(at: head), cells[ci].upperBound == head {
            return .select(.caret(head + 1))  // snapped by the view
        }
        return delete(head..<nextBoundary(head))
    }

    public func deleteWordLeft() -> EditPlan {
        let sel = selection.range
        return delete(sel.isEmpty ? wordLeft(sel.lowerBound)..<sel.lowerBound : sel)
    }

    public func deleteWordRight() -> EditPlan {
        let sel = selection.range
        return delete(sel.isEmpty ? sel.lowerBound..<wordRight(sel.lowerBound) : sel)
    }

    /// ⌘⌫: to the visual row start (`rowStart`, from the layout); from
    /// there, to the line start.
    public func deleteToLineStart(rowStart: Int) -> EditPlan {
        let sel = selection.range
        if !sel.isEmpty { return delete(sel) }
        let start = rowStart == sel.lowerBound ? lineRange(lineOf(sel.lowerBound)).lowerBound : rowStart
        return delete(start..<sel.lowerBound)
    }

    /// ⌘⌦ / ⌃K: to the line end; at the end, join with the next line.
    public func deleteToLineEnd() -> EditPlan {
        let sel = selection.range
        if !sel.isEmpty { return delete(sel) }
        var end = lineRange(lineOf(sel.lowerBound)).upperBound
        if end == sel.lowerBound { end = min(end + 1, length) }
        return delete(sel.lowerBound..<end)
    }

    // MARK: - Newline

    public func softNewline() -> EditPlan {
        let sel = selection.range
        return .edit([TextEdit(sel, "\n")], selection: .caret(sel.lowerBound + 1), kind: .other)
    }

    func replace(_ sel: Range<Int>, _ s: String) -> EditPlan {
        .edit([TextEdit(sel, s)], selection: .caret(sel.lowerBound + s.u16), kind: .other)
    }

    public func newline(options: EditOptions) -> EditPlan {
        let sel = selection.range
        let head = sel.lowerBound
        let li = lineOf(head)
        let l = line(li)
        let quote = l.quote.map { slice($0.range) } ?? ""

        if options.editing, let (_, ci, _) = tableCell(at: head) {
            return tableNextRow(li, column: ci)
        }
        if let plan = newlineAtItemEnd(options: options) { return plan }
        if let plan = outlineNewline(options: options) { return plan }
        if case .listItem = l.kind, let list = l.list, head >= list.prefix.upperBound {
            let content = slice(list.prefix.upperBound..<l.range.upperBound).trimmingCharacters(in: .whitespaces)
            // An outline note has no lines outside blocks: an empty item at
            // the top makes another.
            if content.isEmpty && sel.upperBound >= l.range.upperBound && !(options.outline && list.indent.isEmpty) {
                if !list.indent.isEmpty { return outdent(lines: li..<(li + 1), options: options) }
                let start = list.marker.lowerBound
                return .edit([TextEdit(start..<l.range.upperBound, "")], selection: .caret(start), kind: .other)
            }
            let indent = slice(list.indent)
            var marker = slice(list.marker)
            if let n = list.ordered { marker = "\(n + 1)\(marker.last ?? ".")" }
            let task = list.task != nil ? "[ ] " : ""
            let insert = "\n\(quote)\(indent)\(marker) \(task)"
            var edits = [TextEdit(sel, insert)]
            if let n = list.ordered { edits += renumberEdits(after: li, level: list.level, from: n + 2) }
            return .edit(edits, selection: .caret(sel.lowerBound + insert.u16), kind: .other)
        }
        var isCode = false
        var openFence = false
        switch l.kind {
        case .code: isCode = true
        case .codeFence(open: true, _): isCode = true; openFence = true
        default: break
        }
        if isCode, l.quote == nil {
            let ws = String(lineText(li).prefix { $0 == " " || $0 == "\t" })
            var unclosed = false
            if let b = l.block, case .code(_, closed: false) = doc.blocks[b].kind { unclosed = true }
            if openFence, unclosed, head == l.range.upperBound {
                let fence = String(lineText(li).drop { $0 == " " || $0 == "\t" }.prefix { $0 == "`" || $0 == "~" })
                let insert = "\n\(ws)\n\(ws)\(fence)"
                return .edit([TextEdit(sel, insert)], selection: .caret(head + 1 + ws.u16), kind: .other)
            }
            return replace(sel, "\n" + ws)
        }
        if let q = l.quote {
            var header = false
            if case .calloutHeader = l.kind { header = true }
            let empty = slice(l.content).trimmingCharacters(in: .whitespaces).isEmpty && !header
            if empty && sel.upperBound >= l.range.upperBound && head >= q.range.upperBound {
                return .edit([TextEdit(q.range.lowerBound..<l.range.upperBound, "")], selection: .caret(q.range.lowerBound), kind: .other)
            }
            return replace(sel, "\n" + String(repeating: ">", count: q.depth) + " ")
        }
        if l.indentLevel > 0 {
            let ws = String(lineText(li).prefix { $0.isWhitespace })
            return replace(sel, "\n" + ws)
        }
        return replace(sel, "\n")
    }

    /// Edits that renumber the ordered siblings after line `li`.
    func renumberEdits(after li: Int, level: Int, from start: UInt64) -> [TextEdit] {
        var next = start
        var edits: [TextEdit] = []
        for l in doc.lines.dropFirst(li + 1) {
            if case .listItem = l.kind, let m = l.list {
                if m.level == level {
                    guard let n = m.ordered else { break }
                    if n != next {
                        let delim = slice(m.marker).last ?? "."
                        edits.append(TextEdit(m.marker, "\(next)\(delim)"))
                    }
                    next += 1
                    continue
                }
                if m.level < level { break }
                continue
            }
            if case .blank = l.kind { continue }
            if l.indentLevel > 0 { continue }
            break
        }
        return edits
    }

    // MARK: - Indentation

    /// List items in `lines` plus the children of the last one.
    func withChildren(_ lines: Range<Int>) -> Range<Int> {
        guard let level = doc.lines[lines.upperBound - 1].list?.level else { return lines }
        var end = lines.upperBound
        while end < doc.lines.count {
            let l = doc.lines[end]
            if let m = l.list {
                guard m.level > level else { break }
                end += 1
            } else {
                if case .blank = l.kind { break }
                guard l.indentLevel > level else { break }
                end += 1
            }
        }
        return lines.lowerBound..<end
    }

    func indentPoint(_ li: Int) -> Int {
        let l = doc.lines[li]
        return l.quote?.range.upperBound ?? l.range.lowerBound
    }

    func indent(lines: Range<Int>, options: EditOptions) -> EditPlan {
        let edits = lines.map { li in TextEdit(indentPoint(li)..<indentPoint(li), options.indentUnit) }
        return .edit(edits, selection: mapSelection(selection, through: edits), kind: .other)
    }

    func outdent(lines: Range<Int>, options: EditOptions) -> EditPlan {
        let width = options.indentUnit == "\t" ? 4 : options.indentUnit.count
        var edits: [TextEdit] = []
        for li in lines {
            let at = indentPoint(li)
            let rest = slice(at..<doc.lines[li].range.upperBound)
            let n = rest.hasPrefix("\t") ? 1 : rest.prefix(width).prefix { $0 == " " }.count
            if n > 0 { edits.append(TextEdit(at..<(at + n), "")) }
        }
        if edits.isEmpty { return .none }
        return .edit(edits, selection: mapSelection(selection, through: edits), kind: .other)
    }

    public func tab(options: EditOptions) -> EditPlan {
        let sel = selection.range
        if options.editing, let (li, ci, cells) = tableCell(at: sel.lowerBound) {
            if ci + 1 < cells.count { return .select(.caret(cells[ci + 1].upperBound)) }
            return tableNextRow(li, column: nil)
        }
        let lines = selectedLines
        let first = doc.lines[lines.lowerBound]
        if first.list != nil || lines.count > 1 {
            return indent(lines: first.list != nil ? withChildren(lines) : lines, options: options)
        }
        let t = options.indentUnit
        return .edit([TextEdit(sel, t)], selection: .caret(sel.lowerBound + t.u16), kind: .typing)
    }

    public func shiftTab(options: EditOptions) -> EditPlan {
        let sel = selection.range
        if options.editing, let (li, ci, cells) = tableCell(at: sel.lowerBound) {
            if ci > 0 { return .select(.caret(cells[ci - 1].upperBound)) }
            if li > 0 { return .select(.caret(lineRange(li).lowerBound - 1)) }  // snapped by the view
            return .none
        }
        let lines = selectedLines
        return outdent(lines: doc.lines[lines.lowerBound].list != nil ? withChildren(lines) : lines, options: options)
    }

    // MARK: - Formatting

    func toggleInline(_ marker: String, _ isKind: (InlineKind) -> Bool) -> EditPlan {
        let sel = selection.range
        let l = line(lineOf(sel.lowerBound))
        if let inline = l.inlines.first(where: { isKind($0.kind) && $0.content.lowerBound <= sel.lowerBound && sel.upperBound <= $0.content.upperBound }) {
            let edits = inline.marks.map { TextEdit($0, "") }
            return .edit(edits, selection: mapSelection(selection, through: edits), kind: .other)
        }
        let n = marker.u16
        if sel.lowerBound >= n, slice((sel.lowerBound - n)..<sel.lowerBound) == marker,
           sel.upperBound + n <= length, slice(sel.upperBound..<(sel.upperBound + n)) == marker {
            let edits = [TextEdit((sel.lowerBound - n)..<sel.lowerBound, ""), TextEdit(sel.upperBound..<(sel.upperBound + n), "")]
            return .edit(edits, selection: Selection(sel.lowerBound - n, sel.upperBound - n), kind: .other)
        }
        let edits = [TextEdit(sel.lowerBound..<sel.lowerBound, marker), TextEdit(sel.upperBound..<sel.upperBound, marker)]
        let s = selection.reversed ? Selection(sel.upperBound + n, sel.lowerBound + n) : Selection(sel.lowerBound + n, sel.upperBound + n)
        return .edit(edits, selection: s, kind: .other)
    }

    public func bold() -> EditPlan { toggleInline("**") { if case .strong = $0 { true } else { false } } }
    public func italic() -> EditPlan { toggleInline("*") { if case .emphasis = $0 { true } else { false } } }
    public func strikethrough() -> EditPlan { toggleInline("~~") { if case .strike = $0 { true } else { false } } }
    public func highlight() -> EditPlan { toggleInline("==") { if case .highlight = $0 { true } else { false } } }
    public func inlineCode() -> EditPlan { toggleInline("`") { if case .code = $0 { true } else { false } } }

    public func insertLink() -> EditPlan {
        let sel = selection.range
        let selected = slice(sel)
        if isURL(selected) {
            return .edit([TextEdit(sel, "[](\(selected))")], selection: .caret(sel.lowerBound + 1), kind: .other)
        }
        let caret = selected.isEmpty ? sel.lowerBound + 1 : sel.lowerBound + selected.u16 + 3
        return .edit([TextEdit(sel, "[\(selected)]()")], selection: .caret(caret), kind: .other)
    }

    /// Heading 1…6, or body text for level 0.
    public func setHeading(_ level: Int) -> EditPlan {
        var edits: [TextEdit] = []
        let hashes = level == 0 ? "" : String(repeating: "#", count: level) + " "
        for li in selectedLines {
            let l = doc.lines[li]
            switch l.kind {
            case let .heading(current, marker, _):
                edits.append(TextEdit(marker, current == level ? "" : hashes))
            case .paragraph where level > 0, .blank where level > 0:
                edits.append(TextEdit(l.content.lowerBound..<l.content.lowerBound, hashes))
            default:
                break
            }
        }
        if edits.isEmpty { return .none }
        return .edit(edits, selection: mapSelection(selection, through: edits), kind: .other)
    }

    /// Bulleted List: the selected lines become list items, or stop being
    /// ones when they all are.
    public func toggleList() -> EditPlan {
        let lines = selectedLines
        let single = lines.count == 1
        var allItems = true
        for li in lines {
            switch doc.lines[li].kind {
            case .listItem: continue
            case .blank where !single: continue
            default: allItems = false
            }
        }
        var edits: [TextEdit] = []
        for li in lines {
            let l = doc.lines[li]
            switch l.kind {
            case .listItem where allItems:
                if let list = l.list { edits.append(TextEdit(list.marker.lowerBound..<list.prefix.upperBound, "")) }
            case .paragraph where !allItems:
                edits.append(TextEdit(l.content.lowerBound..<l.content.lowerBound, "- "))
            case .blank where !allItems && single:
                edits.append(TextEdit(l.content.lowerBound..<l.content.lowerBound, "- "))
            default:
                break
            }
        }
        if edits.isEmpty { return .none }
        return .edit(edits, selection: mapSelection(selection, through: edits), kind: .other)
    }

    // MARK: - Tasks

    /// The edit that checks off or reopens the task on line `li`. Tasks with
    /// dates or a recurrence behave as in the Obsidian Tasks plugin: they get
    /// a done date, and a recurring one gets its next occurrence above.
    public func toggleTaskEdit(_ li: Int, today: Date) -> TextEdit? {
        let r = lineRange(li)
        guard var task = Tasks.TaskLine.parse(slice(r)) else { return nil }
        if task.task.isOpen {
            let done = task.complete(on: LocalDate(today))
            return TextEdit(r, ([done.next].compactMap { $0 } + [done.line].compactMap { $0 }).joined(separator: "\n"))
        }
        task.reopen()
        return TextEdit(r, task.text)
    }

    /// ⌘L / ⌘↩: toggle the task on every selected line, or make the line one.
    public func toggleTask(options: EditOptions) -> EditPlan {
        var edits: [TextEdit] = []
        for li in selectedLines {
            let l = doc.lines[li]
            switch l.kind {
            case .listItem:
                guard let list = l.list else { continue }
                if let task = list.task {
                    if let e = toggleTaskEdit(li, today: options.today) {
                        edits.append(e)
                    } else {
                        let next = task.isChecked ? " " : "x"
                        edits.append(TextEdit((task.range.lowerBound + 1)..<(task.range.lowerBound + 2), next))
                    }
                } else {
                    let at = list.marker.upperBound
                    let gapEmpty = at == list.prefix.upperBound
                    let insert = gapEmpty ? " [ ]" : "[ ] "
                    let pos = gapEmpty ? at : list.prefix.upperBound
                    edits.append(TextEdit(pos..<pos, insert))
                }
            case .blank, .paragraph:
                edits.append(TextEdit(l.content.lowerBound..<l.content.lowerBound, "- [ ] "))
            default:
                break
            }
        }
        if edits.isEmpty { return .none }
        return .edit(edits, selection: mapSelection(selection, through: edits), kind: .other)
    }

    /// A click on the checkbox at `boxStart` (the `[`).
    public func clickCheckbox(at boxStart: Int, options: EditOptions) -> EditPlan {
        let li = lineOf(boxStart)
        let edit: TextEdit
        if let e = toggleTaskEdit(li, today: options.today) {
            edit = e
        } else {
            guard boxStart + 1 < length else { return .none }
            let checked = text.character(at: boxStart + 1) != 0x20
            edit = TextEdit((boxStart + 1)..<(boxStart + 2), checked ? " " : "x")
        }
        return .edit([edit], selection: mapSelection(selection, through: [edit]), kind: .other)
    }

    // MARK: - Lines

    public func moveLineUp() -> EditPlan {
        let (lines, block) = linesBlock
        if lines.lowerBound == 0 { return .none }
        let prev = lineRange(lines.lowerBound - 1)
        let shift = prev.count + 1
        return .edit([TextEdit(prev.lowerBound..<block.upperBound, slice(block) + "\n" + slice(prev))],
                     selection: Selection(selection.anchor - shift, selection.head - shift), kind: .other)
    }

    public func moveLineDown() -> EditPlan {
        let (lines, block) = linesBlock
        if lines.upperBound >= lineCount { return .none }
        let next = lineRange(lines.upperBound)
        let shift = next.count + 1
        return .edit([TextEdit(block.lowerBound..<next.upperBound, slice(next) + "\n" + slice(block))],
                     selection: Selection(selection.anchor + shift, selection.head + shift), kind: .other)
    }

    public func duplicateLine() -> EditPlan {
        let (_, block) = linesBlock
        let t = slice(block)
        let shift = t.u16 + 1
        return .edit([TextEdit(block.upperBound..<block.upperBound, "\n" + t)],
                     selection: Selection(selection.anchor + shift, selection.head + shift), kind: .other)
    }

    public func deleteLine() -> EditPlan {
        let (_, block) = linesBlock
        let range = block.upperBound < length ? block.lowerBound..<(block.upperBound + 1) : max(block.lowerBound - 1, 0)..<block.upperBound
        let caret = min(range.lowerBound, length - range.count)
        return .edit([TextEdit(range, "")], selection: .caret(caret), kind: .other)
    }

    // MARK: - Clipboard

    /// What Copy puts on the clipboard: the selection, or the current line
    /// with its newline.
    public var copyText: String {
        let sel = selection.range
        if sel.isEmpty { return slice(lineRange(lineOf(sel.lowerBound))) + "\n" }
        return slice(sel)
    }

    /// Cut: the text to copy, and the edit.
    public func cut() -> (text: String, plan: EditPlan) {
        (copyText, selection.isEmpty ? deleteLine() : delete(selection.range))
    }

    /// Paste text (CRLF → LF). A URL pasted over a single-line selection that
    /// isn't one makes a link; `plain` (Paste and Match Style) never does.
    public func paste(_ pasted: String, plain: Bool = false) -> EditPlan {
        let sel = selection.range
        let t = pasted.replacing("\r\n", with: "\n")
        let selected = slice(sel)
        if !plain, !selected.isEmpty, isURL(t), !isURL(selected), !selected.contains("\n") {
            let insert = "[\(selected)](\(t.trimmingCharacters(in: .whitespacesAndNewlines)))"
            return replace(sel, insert)
        }
        return replace(sel, t)
    }

    // MARK: - Case

    public enum CaseChange: Sendable { case upper, lower, capitalize }

    /// Make Upper/Lower Case, Capitalize: the selection, or the word at the
    /// caret.
    public func changeCase(_ change: CaseChange) -> EditPlan {
        var r = selection.range
        if r.isEmpty {
            let w = words(in: lineRange(lineOf(r.lowerBound))).first { $0.lowerBound <= r.lowerBound && r.lowerBound <= $0.upperBound }
            guard let w else { return .none }
            r = w
        }
        let s = slice(r)
        let out: String
        switch change {
        case .upper: out = s.uppercased()
        case .lower: out = s.lowercased()
        case .capitalize:
            var result = ""
            var start = true
            for ch in s {
                if start && (ch.isLetter || ch.isNumber) {
                    result += ch.uppercased()
                    start = false
                } else {
                    result += ch.lowercased()
                    if ch.isWhitespace || ch == "-" { start = true }
                }
            }
            out = result
        }
        if out == s { return .none }
        let edits = [TextEdit(r, out)]
        let sel = selection.isEmpty
            ? Selection.caret(min(selection.head, r.lowerBound + out.u16))
            : (selection.reversed ? Selection(r.lowerBound + out.u16, r.lowerBound) : Selection(r.lowerBound, r.lowerBound + out.u16))
        return .edit(edits, selection: sel, kind: .other)
    }
}
