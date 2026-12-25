// A pipe table of a note. Its lines are kept as they are written; a change
// touches the cells it is about. A table whose columns stand in line in the
// file (as Obsidian writes them) is kept in line.

import Foundation

/// A cell; row 0 is the header.
public struct CellIndex: Hashable, Sendable {
    public var row: Int
    public var column: Int
    public init(_ row: Int, _ column: Int) { (self.row, self.column) = (row, column) }
}

public struct TableText: Hashable, Sendable {
    public enum Alignment: Hashable, Sendable { case none, left, center, right }

    private struct Line: Hashable, Sendable {
        var lead = ""
        /// Between the bars, spaces included.
        var cells: [String]
        var opened = true
        var closed = true
        var tail = ""

        init(_ cells: [String], like other: Line? = nil) {
            self.cells = cells
            if let other { (lead, opened, closed) = (other.lead, other.opened, other.closed) }
        }

        init(_ line: Substring) {
            var rest = line
            lead = String(rest.prefix { $0 == " " || $0 == "\t" })
            rest = rest.dropFirst(lead.count)
            opened = rest.first == "|"
            if opened { rest = rest.dropFirst() }
            cells = [""]
            var escaped = false
            for c in rest {
                if c == "|", !escaped { cells.append("") } else { cells[cells.count - 1].append(c) }
                escaped = c == "\\" && !escaped
            }
            closed = cells.count > 1 && cells[cells.count - 1].allSatisfy { $0 == " " || $0 == "\t" }
            if closed { tail = cells.removeLast() }
        }

        var text: String { lead + (opened ? "|" : "") + cells.joined(separator: "|") + (closed ? "|" : "") + tail }
    }

    private var head: Line
    private var rule: Line
    private var body: [Line]
    private var inLine: Bool

    /// nil: not a table.
    public init?(_ text: String) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count >= 2 else { return nil }
        head = Line(lines[0])
        rule = Line(lines[1])
        guard !rule.cells.isEmpty, rule.cells.allSatisfy({ Self.alignment($0) != nil }), rule.cells.count == head.cells.count else { return nil }
        body = lines[2...].map { Line($0) }
        inLine = false
        inLine = (0..<head.cells.count).allSatisfy { c in
            let widths = Set(([head, rule] + body).map { c < $0.cells.count ? Self.width($0.cells[c]) : -1 })
            return widths.count == 1
        }
    }

    /// An empty one.
    public init(rows: Int, columns: Int) {
        head = Line(Array(repeating: "     ", count: columns))
        rule = Line(Array(repeating: " --- ", count: columns))
        body = Array(repeating: Line(Array(repeating: "     ", count: columns)), count: max(1, rows - 1))
        inLine = true
    }

    public var text: String { ([head, rule] + body).map(\.text).joined(separator: "\n") }
    public var columns: Int { head.cells.count }
    /// With the header.
    public var rows: Int { body.count + 1 }

    private static func alignment(_ cell: String) -> Alignment? {
        let s = cell.trimmingCharacters(in: .whitespaces)
        let l = s.hasPrefix(":"), r = s.count > 1 && s.hasSuffix(":")
        let dashes = s.dropFirst(l ? 1 : 0).dropLast(r ? 1 : 0)
        guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else { return nil }
        return l && r ? .center : l ? .left : r ? .right : Alignment.none
    }

    public func alignment(_ column: Int) -> Alignment { rule.cells.indices.contains(column) ? Self.alignment(rule.cells[column]) ?? .none : .none }

    private subscript(row: Int) -> Line {
        get { row == 0 ? head : body[row - 1] }
        set { if row == 0 { head = newValue } else { body[row - 1] = newValue } }
    }

    // MARK: Cells

    /// The Markdown in a cell: `\|` as a bar, `<br>` as a new line.
    public func cell(_ at: CellIndex) -> String {
        guard at.row >= 0, at.row < rows, self[at.row].cells.indices.contains(at.column) else { return "" }
        var s = self[at.row].cells[at.column].trimmingCharacters(in: .whitespaces)
        if s.contains("\\|") { s = s.replacingOccurrences(of: "\\|", with: "|") }
        if s.contains("<") { s = s.replacingOccurrences(of: "<br ?/?>", with: "\n", options: [.regularExpression, .caseInsensitive]) }
        return s
    }

    public mutating func setCell(_ at: CellIndex, _ markdown: String) {
        guard at.row >= 0, at.row < rows, at.column < columns, cell(at) != markdown else { return }
        var line = self[at.row]
        while line.cells.count <= at.column { line.cells.append("  ") }
        line.cells[at.column] = Self.padded(Self.escaped(markdown))
        // A last cell without a bar after it could be lost when empty.
        if !line.closed, line.cells.count == columns, line.cells.last?.allSatisfy({ $0 == " " }) == true { line.closed = true }
        self[at.row] = line
        keepInLine()
    }

    private static func escaped(_ s: String) -> String {
        var out = "", escaped = false
        for c in s {
            switch c {
            case "|": out += escaped ? "|" : "\\|"
            case "\n": out += "<br>"
            default: out.append(c)
            }
            escaped = c == "\\" && !escaped
        }
        // A backslash at the end would eat the bar.
        return escaped ? out + " " : out
    }

    private static func padded(_ s: String) -> String { s.isEmpty ? "  " : " \(s) " }

    /// Columns of text: Chinese letters and most emoji take two.
    private static func width(_ s: String) -> Int {
        s.reduce(0) { n, c in
            let v = c.unicodeScalars.first!.value
            return n + (v >= 0x1100 && (v <= 0x115F || (0x2E80...0xA4CF).contains(v) || (0xAC00...0xD7A3).contains(v) || (0xF900...0xFAFF).contains(v) || (0xFF00...0xFF60).contains(v) || (0x1F300...0x1FAFF).contains(v)) ? 2 : 1)
        }
    }

    private mutating func keepInLine() {
        guard inLine else { return }
        for c in 0..<columns {
            var widest = 3
            for r in 0..<rows where c < self[r].cells.count { widest = max(widest, Self.width(self[r].cells[c].trimmingCharacters(in: .whitespaces))) }
            for r in 0..<rows {
                while self[r].cells.count <= c { self[r].cells.append("") }
                let s = self[r].cells[c].trimmingCharacters(in: .whitespaces)
                self[r].cells[c] = " " + s + String(repeating: " ", count: widest - Self.width(s) + 1)
            }
            rule.cells[c] = " " + Self.dashes(alignment(c), widest) + " "
        }
    }

    private static func dashes(_ a: Alignment, _ n: Int) -> String {
        switch a {
        case .none: String(repeating: "-", count: n)
        case .left: ":" + String(repeating: "-", count: n - 1)
        case .right: String(repeating: "-", count: n - 1) + ":"
        case .center: ":" + String(repeating: "-", count: max(1, n - 2)) + ":"
        }
    }

    // MARK: Rows and columns

    /// An empty row that becomes the `at`-th; the header stays the first.
    public mutating func insertRow(_ at: Int) {
        let row = Line(Array(repeating: "  ", count: columns), like: head)
        body.insert(row, at: min(max(at - 1, 0), body.count))
        body[min(max(at - 1, 0), body.count - 1)].closed = true
        keepInLine()
    }

    /// false when it is the only one.
    public mutating func removeRow(_ at: Int) -> Bool {
        guard rows > 1 else { return false }
        if at == 0 {
            head = body.removeFirst()
            while head.cells.count < rule.cells.count { head.cells.append("  ") }
            head.cells = Array(head.cells.prefix(rule.cells.count))
        } else {
            body.remove(at: at - 1)
        }
        keepInLine()
        return true
    }

    public mutating func moveRow(_ at: Int, to: Int) {
        guard at != to, at >= 0, to >= 0, at < rows, to < rows else { return }
        let a = self[at].cells
        if at < to { for r in at..<to { self[r].cells = self[r + 1].cells } } else { for r in stride(from: at, to: to, by: -1) { self[r].cells = self[r - 1].cells } }
        self[to].cells = a
        while head.cells.count < rule.cells.count { head.cells.append("  ") }
        keepInLine()
    }

    public mutating func insertColumn(_ at: Int) {
        for r in 0..<rows {
            var line = self[r]
            guard line.cells.count >= at else { continue }
            line.cells.insert("  ", at: at)
            line.closed = true
            self[r] = line
        }
        rule.cells.insert(" --- ", at: at)
        rule.closed = true
        keepInLine()
    }

    public mutating func removeColumn(_ at: Int) -> Bool {
        guard columns > 1 else { return false }
        for r in 0..<rows where self[r].cells.count > at { self[r].cells.remove(at: at) }
        rule.cells.remove(at: at)
        oneColumn()
        keepInLine()
        return true
    }

    /// One column without bars around it isn't a table.
    private mutating func oneColumn() {
        guard columns == 1 else { return }
        for r in 0..<rows { (self[r].opened, self[r].closed) = (true, true) }
        (rule.opened, rule.closed) = (true, true)
    }

    public mutating func moveColumn(_ at: Int, to: Int) {
        guard at != to, at >= 0, to >= 0, at < columns, to < columns else { return }
        for r in 0..<rows {
            var cells = self[r].cells
            while cells.count < columns { cells.append("  ") }
            cells.insert(cells.remove(at: at), at: to)
            self[r].cells = cells
            self[r].closed = true
        }
        rule.cells.insert(rule.cells.remove(at: at), at: to)
        keepInLine()
    }

    public mutating func align(_ column: Int, _ to: Alignment) {
        guard rule.cells.indices.contains(column), alignment(column) != to else { return }
        let n = rule.cells[column].trimmingCharacters(in: .whitespaces).count
        let (a, b) = (rule.cells[column].hasPrefix(" "), rule.cells[column].hasSuffix(" "))
        rule.cells[column] = (a ? " " : "") + Self.dashes(to, max(3, n)) + (b ? " " : "")
        keepInLine()
    }
}

extension NoteBlock {
    public var table: TableText? { type == .table ? TableText(text) : nil }

    /// A cell's text as the editor shows it.
    public static func parsedCell(_ markdown: String) -> ParsedText { InlineParser.parse(markdown) }

    public mutating func setCell(_ at: CellIndex, _ rich: RichText) {
        guard var t = table, !Self.parsedCell(t.cell(at)).text.means(rich) else { return }
        t.setCell(at, InlineWriter.write(rich))
        setText(t.text)
    }

    public init(_ table: TableText) { self.init(.table, table.text) }
}

extension Place {
    public var id: NoteBlock.ID {
        switch self {
        case .text(let id, _), .cell(let id, _, _): id
        case .blocks(_, let head): head
        }
    }
}
