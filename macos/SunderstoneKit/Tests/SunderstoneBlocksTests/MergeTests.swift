import Foundation
import Testing

@testable import SunderstoneBlocks

private func note(_ text: String) -> BlockDocument { BlockDocument(text: text) }

@Test func mergeKeepsBlocksThatStay() {
    let d = note("# A\n\none\n\ntwo\n\n- x\n- y\n")
    let ids = d.blocks.map(\.id)
    let change = d.merge("# A\n\none\n\ntwo changed\n\nnew\n\n- x\n- y\n- z\n")
    #expect(d.text == "# A\n\none\n\ntwo changed\n\nnew\n\n- x\n- y\n- z\n")
    #expect(change?.at == 2)
    // The changed block is the same one, `x` and `y` too.
    #expect(d.blocks[2].id == ids[2])
    #expect(d.blocks[4].id == ids[3])
    #expect(d.blocks[5].id == ids[4])
    #expect(Set(d.blocks.map(\.id)).count == d.blocks.count)
    #expect(d.merge(d.text) == nil)
}

@Test func mergeKeepsTheEndOfTheFile() {
    let d = note("one\r\ntwo\r\n")
    #expect(d.merge("one\ntwo") == nil || d.text == "one\ntwo")
    #expect(d.text == "one\ntwo")
    _ = d.merge("")
    #expect(d.blocks.count == 1)
}

@Test func undoGoesOnAfterAnOutsideChange() {
    let d = note("one\n\ntwo\n\nthree\n")
    var b = d.blocks[2]
    b.setText("three!")
    d.replace(2..<3, with: [b])
    _ = d.merge("zero\n\none\n\ntwo\n\nthree!\n")
    let back = d.undo()
    #expect(back?.change.at == 3)
    #expect(d.text == "zero\n\none\n\ntwo\n\nthree\n")
    // A change of the same block from outside ends the steps before it.
    var c = d.blocks[1]
    c.setText("one!")
    d.replace(1..<2, with: [c])
    _ = d.merge("zero\n\nonly\n\ntwo\n\nthree\n")
    #expect(!d.canUndo)
}

@Test func randomMergesGiveTheirText() {
    var g = SystemRandomNumberGenerator()
    let pieces = ["one", "- a", "- b\n\t- c", "# H", "> q", "| a | b |\n|---|---|\n| 1 | 2 |", "```\nx\n```", "text **b**", "---", "![[a.png]]", "![[Note]]"]
    for _ in 0..<400 {
        func make() -> String { (0..<Int.random(in: 0...7, using: &g)).map { _ in pieces.randomElement(using: &g)! }.joined(separator: "\n\n") + ["", "\n"].randomElement(using: &g)! }
        let a = make(), b = make(), d = note(a)
        _ = d.merge(b)
        #expect(d.text == b)
        #expect(Set(d.blocks.map(\.id)).count == d.blocks.count)
    }
}

@Test func linesLeadToBlocks() {
    let d = note("---\na: 1\n---\n# T\n\none\ntwo\n\n- x\n")
    #expect(d.block(atLine: 0)?.index == 0)
    #expect(d.block(atLine: 3)?.index == 1)
    #expect(d.block(atLine: 6)?.index == 2)
    #expect(d.block(atLine: 6)?.line == 1)
    #expect(d.block(atLine: 8)?.index == 3)
    #expect(d.block(atLine: 80)?.index == 3)
}

@Test func propertiesAreReadAndWritten() {
    let text = "---\ntitle: \"Дом: план\"\ndone: true\ncost: 1.50\nwhen: 2026-12-25 10:30\ntags:\n  - a\n  - b\nempty:\n---"
    let list = NoteProperty.read(text)
    #expect(list == [
        NoteProperty("title", .text("Дом: план")), NoteProperty("done", .check(true)), NoteProperty("cost", .number("1.50")),
        NoteProperty("when", .date("2026-12-25 10:30")), NoteProperty("tags", .list(["a", "b"])), NoteProperty("empty", .empty),
    ])
    var t = NoteProperty.set(text, "tags", .list(["c", "true"]))
    #expect(t.contains("\ntags:\n  - c\n  - \"true\"\nempty:"))
    t = NoteProperty.set(t, "done", .check(false))
    t = NoteProperty.set(t, "title", .text("x: y"))
    #expect(t.contains("done: false\ncost: 1.50\n") && t.contains("title: \"x: y\"\n"))
    #expect(NoteProperty.read(NoteProperty.rename(t, "cost", to: "цена")).map(\.key) == ["title", "done", "цена", "when", "tags", "empty"])
    // New front matter, and none left.
    let d = note("text\n")
    _ = d.setFrontmatter(NoteProperty.set("", "k", .text("v")), place: nil)
    #expect(d.text == "---\nk: v\n---\ntext\n")
    _ = d.setFrontmatter(NoteProperty.set(d.frontmatter, "k", nil), place: nil)
    #expect(d.text.trimmingCharacters(in: .newlines) == "text")
}

@Test func propertiesOfSeveralLines() {
    let text = "---\na: 1\nabout: |-\n  one: 1\n    - two\n\n  three\nfold: >\n  x\n  y\nb: 2\n---\n"
    let list = NoteProperty.read(text)
    #expect(list == [NoteProperty("a", .number("1")), NoteProperty("about", .text("one: 1\n  - two\n\nthree")), NoteProperty("fold", .text("x y")), NoteProperty("b", .number("2"))])
    let t = NoteProperty.set(text, "about", .text("p\n\nq"))
    #expect(NoteProperty.read(t).map(\.value) == [.number("1"), .text("p\n\nq"), .text("x y"), .number("2")], "\(t)")
    #expect(NoteProperty.set(t, "about", nil) == "---\na: 1\nfold: >\n  x\n  y\nb: 2\n---\n")
}
