import Foundation
import Testing

@testable import SunderstoneBlocks

struct TableTests {
    private func table(_ s: String) throws -> TableText { try #require(TableText(s)) }

    @Test(arguments: ["| a | b |\n|---|---|\n| 1 | 2 |", "a|b\n-|-\n1|2", "  | a | b |  \n|:--|--:|\n| 1 |\n| 1 | 2 | 3 |", "| a |\n|---|", "|a|b|\n|---|:-:|\n| x \\| y | `z` |", "||\n|-|\n||"])
    func keepsTheLines(_ s: String) throws { #expect(try table(s).text == s) }

    @Test(arguments: ["a | b", "| a | b |\n| 1 | 2 |", "| a | b |\n|---|"]) func notTables(_ s: String) { #expect(TableText(s) == nil) }

    @Test func cells() throws {
        var t = try table("| a | b |\n|---|:-:|\n| x \\| y | one<br>two |\n| 5 |")
        #expect((t.rows, t.columns) == (3, 2))
        #expect(t.cell(CellIndex(1, 0)) == "x | y")
        #expect(t.cell(CellIndex(1, 1)) == "one\ntwo")
        #expect(t.cell(CellIndex(2, 1)) == "")
        #expect(t.alignment(1) == .center)
        t.setCell(CellIndex(1, 0), "p | q\nr")
        #expect(t.text == "| a | b |\n|---|:-:|\n| p \\| q<br>r | one<br>two |\n| 5 |")
        t.setCell(CellIndex(2, 1), "6")
        #expect(t.text.hasSuffix("| 5 | 6 |"))
        t.setCell(CellIndex(0, 0), "C:\\")
        #expect(t.cell(CellIndex(0, 0)) == "C:\\")
        #expect(TableText(t.text) != nil)
    }

    @Test func columnsStayInLine() throws {
        var t = try table("| a   | b   |\n| --- | --: |\n| 1   | 2   |")
        t.setCell(CellIndex(1, 0), "длинно")
        #expect(t.text == "| a      | b   |\n| ------ | --: |\n| длинно | 2   |")
        t.setCell(CellIndex(1, 0), "1")
        #expect(t.text == "| a   | b   |\n| --- | --: |\n| 1   | 2   |")
    }

    @Test func rowsAndColumns() throws {
        var t = try table("|a|b|\n|-|-:|\n|1|2|\n|3|4|")
        t.insertRow(1)
        #expect(t.rows == 4 && t.cell(CellIndex(1, 0)) == "" && t.cell(CellIndex(2, 0)) == "1")
        t.moveRow(3, to: 0)
        #expect(t.cell(CellIndex(0, 1)) == "4" && t.cell(CellIndex(1, 0)) == "a")
        let removed = t.removeRow(0)
        #expect(removed)
        t.insertColumn(1)
        #expect(t.columns == 3 && t.alignment(2) == .right && t.cell(CellIndex(0, 2)) == "b")
        t.moveColumn(2, to: 0)
        #expect(t.alignment(0) == .right && t.cell(CellIndex(0, 0)) == "b")
        t.align(0, .center)
        #expect(t.alignment(0) == .center)
        let one = t.removeColumn(0), two = t.removeColumn(1), last = t.removeColumn(0)
        #expect(one && two && !last)
        #expect(TableText(t.text) == t)
        #expect(BlockDocument(text: t.text).blocks.map(\.type) == [.table])
    }

    @Test func newTableReadsBack() {
        let d = BlockDocument(text: "a\n\nb")
        d.replace(1..<1, with: [NoteBlock(TableText(rows: 3, columns: 2))])
        let again = BlockDocument(text: d.text)
        #expect(again.blocks.map(\.type) == [.paragraph, .table, .paragraph])
        #expect(again.blocks[1].table?.rows == 3 && again.blocks[1].table?.columns == 2)
    }

    /// Every table of a vault: the same lines back; any cell can change
    /// without touching the others.
    @Test func tablesOfAVault() throws {
        guard let path = ProcessInfo.processInfo.environment["SUNDERSTONE_VAULT_CHECK"] else { return }
        var count = 0, widest = 0, bad: [String] = []
        for case let u as URL in FileManager.default.enumerator(at: URL(filePath: path), includingPropertiesForKeys: nil)! where u.pathExtension == "md" {
            guard let text = try? String(contentsOf: u, encoding: .utf8), text.contains("|") else { continue }
            for b in BlockDocument(text: text).blocks where b.type == .table {
                let t = try #require(b.table)
                count += 1
                widest = max(widest, t.columns)
                if t.text != b.text { bad.append("lines \(u.lastPathComponent)") }
                for at in [CellIndex(0, 0), CellIndex(t.rows - 1, t.columns - 1), CellIndex(t.rows / 2, t.columns / 2)] {
                    var n = t
                    n.setCell(at, "изменено | **b**")
                    let back = BlockDocument(text: n.text).blocks
                    guard back.count == 1, let r = back[0].table, r.cell(at) == "изменено | **b**" else { bad.append("cell \(u.lastPathComponent)"); continue }
                    for row in 0..<t.rows { for c in 0..<t.columns where CellIndex(row, c) != at && r.cell(CellIndex(row, c)) != t.cell(CellIndex(row, c)) { bad.append("other \(u.lastPathComponent)") } }
                }
            }
        }
        print("tables", count, "widest", widest)
        #expect(bad.isEmpty, "\(bad.prefix(10))")
    }
}
