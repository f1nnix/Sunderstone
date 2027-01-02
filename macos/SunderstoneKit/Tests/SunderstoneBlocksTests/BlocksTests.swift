import Foundation
import Synchronization
import Testing

@testable import SunderstoneBlocks

private func shape(_ d: BlockDocument) -> [String] {
    d.blocks.map { b in
        let t = switch b.type {
        case .title: "T"
        case .paragraph: "p"
        case .heading(let n): "h\(n)"
        case .bullet: "-"
        case .ordered: b.marker
        case .task(let c): "[\(c)]"
        case .quote: ">"
        case .callout: "!"
        case .code: "code"
        case .image: "img"
        case .gallery(let all): "imgs \(all.joined(separator: "+"))"
        case .embed: "embed"
        case .rule: "hr"
        case .table: "table"
        case .math: "math"
        case .comment: "%%"
        case .frontmatter: "---"
        case .other: "?"
        }
        return String(repeating: ".", count: b.depth) + t + " " + b.parsed.text.string.replacingOccurrences(of: "\n", with: "⏎")
    }
}

private let sample = """
---
created: 2026-12-01
---
# Title

One **bold** and *it* with [[Note#H|link]] and `code`.
Same paragraph.


- a
- b
\t- c
\t  more c
\t- [x] d
1. one
2. two

> quote
> two

> [!note] Head
> body

```swift
let a = 1

```
![[a.png|300]]
| a | b |
|---|---|
| 1 | 2 |

---
[^1]: foot
$$
x
$$

"""

@Suite struct ReadingTests {
    @Test func blocksOfANote() {
        let d = BlockDocument(text: sample)
        #expect(shape(d) == [
            "--- ---⏎created: 2026-12-01⏎---", "h1 Title", "p One bold and it with link and code.⏎Same paragraph.",
            "- a", "- b", ".- c⏎more c", ".[x] d", "1. one", "2. two", "> quote⏎two", "! body", "code let a = 1⏎", "img ![[a.png|300]]",
            "table | a | b |⏎|---|---|⏎| 1 | 2 |", "hr ---", "? [^1]: foot", "math $$⏎x⏎$$",
        ])
    }

    @Test(arguments: [sample, "", "\n", "\n\n a \n", "a\r\nb\r\n\r\n- c\r\n", "\u{FEFF}# x\n", "a\r\nb\n", "- a\n\n\n- b\n   \n", "```\nopen", "#", "-", "> ", "\tx\n  y", "- a\nb\n\n  c", "**a", "# a ##\n\n__b__ _c_"])
    func untouchedNotesAreWrittenAsTheyWere(_ text: String) {
        #expect(BlockDocument(text: text).text == text)
    }

    /// Every note of the vault in SUNDERSTONE_VAULT_CHECK (only read).
    @Test func untouchedVaultIsWrittenAsItWas() throws {
        guard let root = ProcessInfo.processInfo.environment["SUNDERSTONE_VAULT_CHECK"] else { return }
        let urls = FileManager.default.enumerator(at: URL(filePath: root), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])!.compactMap { $0 as? URL }.filter { $0.pathExtension == "md" }
        let sums = Mutex((notes: 0, different: [String](), rewritten: 0, misread: [String]()))
        DispatchQueue.concurrentPerform(iterations: urls.count) { n in
            guard let text = try? String(contentsOf: urls[n], encoding: .utf8) else { return }
            let d = BlockDocument(text: text)
            let same = Array(d.text.utf8) == Array(text.utf8)
            // Each block written again from its parts must still read the same.
            var rewritten = 0, misread: [String] = []
            for b in d.blocks where b.type.isRich {
                rewritten += 1
                let rich = b.parsed.text
                if !InlineParser.parse(InlineWriter.write(rich)).text.means(rich) { misread.append("\(b.text.count) chars, \(b.type)") }
            }
            sums.withLock {
                $0.notes += 1
                if !same { $0.different.append(urls[n].lastPathComponent) }
                $0.rewritten += rewritten
                $0.misread += misread
            }
        }
        let (notes, different, rewritten, misread) = sums.withLock { $0 }
        print("VAULT \(notes) notes, \(different.count) different, \(rewritten) blocks rewritten, \(misread.count) misread \(misread.prefix(12))")
        #expect(different.isEmpty)
        #expect(misread.count * 1000 <= rewritten)
    }
}

@Suite struct WritingTests {
    @Test(arguments: [
        "plain", "**b**", "__b__ and _i_", "a **b *c* d** e", "[[Note]]", "[[Note#H|text]]", "[t](http://x.y \"T\")", "`a`", "``a`b``", "**`x`**",
        "~~s~~ ==h==", "$x^2$ and %%c%%", "[^1] ^[note]", "\\*not\\*", "#tag/x https://a.b", "a\nb **c**\nd", "[[A]][[B]]", "**[[A|b]]** c",
    ])
    func readsTheSameAfterWriting(_ text: String) {
        let rich = InlineParser.parse(text).text
        #expect(InlineWriter.write(rich) == text)
    }

    @Test(arguments: [
        (RichText([Run("2*3*4")]), "2\\*3\\*4"),
        (RichText([Run("bold ", .bold), Run("x")]), "**bold** x"),
        (RichText([Run("a"), Run(" b ", .italic), Run("c")]), "a *b* c"),
        (RichText([Run("aa ", .bold), Run("bb", [.bold, .italic]), Run(" cc", .italic)]), "**aa *bb*** *cc*"),
        (RichText([Run("[[x]]")]), "\\[\\[x\\]\\]"),
        (RichText([Run("a", .bold), Run("L", .bold, span: .wiki(target: "N")), Run(" b")]), "**a[[N|L]]** b"),
        (RichText([Run("a ", .bold), Run("b", .bold, span: .link(destination: "u"))]), "**a [b](u)**"),
    ] as [(RichText, String)])
    func writesFormatting(_ rich: RichText, _ want: String) {
        let got = InlineWriter.write(rich)
        #expect(got == want)
        #expect(InlineParser.parse(got).text.means(rich))
    }

    /// `**` can't close between `]` and a letter: only the link loses bold.
    @Test func formattingMarkdownCannotWrite() {
        let rich = RichText([Run("a", .bold), Run("L", .bold, span: .wiki(target: "N")), Run("b")])
        #expect(InlineWriter.write(rich) == "**a**[[N|L]]b")
    }

    @Test func anyFormattingKeepsTheText() {
        var random = SplitMix(seed: 7)
        let pieces = ["a", "b c", " ", "*", "_", "x_y", "[", "]", "`", "~~", "==", "ж", "👍", "1.", "\\", "$", "(", "."]
        var lost = 0
        for _ in 0..<4000 {
            var rich = RichText()
            for _ in 0..<Int.random(in: 1...6, using: &random) {
                rich.append(Run(pieces.randomElement(using: &random)!, Marks(rawValue: Int.random(in: 0..<16, using: &random) & Int.random(in: 0..<16, using: &random))))
            }
            let back = InlineParser.parse(InlineWriter.write(rich)).text
            #expect(back.string == rich.string, "\(rich)")
            if !back.means(rich) { lost += 1 }
        }
        print("FORMATTING lost in \(lost) of 4000")
        #expect(lost < 1200)
    }

    @Test(arguments: ["# not a heading", "- not an item", "1. not a number", "> no", "| a | b |", "--- ", "[ ] x"])
    func textThatLooksLikeSyntaxStaysText(_ text: String) {
        let d = BlockDocument(text: "a\n")
        var b = d.blocks[0]
        b.setRich(RichText(text))
        d.replace(0..<1, with: [b])
        let again = BlockDocument(text: d.text)
        #expect(again.blocks.count == 1)
        #expect(again.blocks[0].type == .paragraph)
        #expect(again.blocks[0].parsed.text.string.trimmingCharacters(in: .whitespaces) == text.trimmingCharacters(in: .whitespaces))
    }
}

@Suite struct EditingTests {
    @Test func onlyTheEditedBlockChanges() {
        let d = BlockDocument(text: "# a ##\n\n__x__  \ny\n\n* one\n* two\n\n\n\nend")
        var b = d.blocks[2]
        b.setRich(RichText("ONE"))
        d.replace(2..<3, with: [b])
        #expect(d.text == "# a ##\n\n__x__  \ny\n\n* ONE\n* two\n\n\n\nend")
    }

    @Test func nestingTakesWhatIsUnder() {
        let d = BlockDocument(text: "- a\n- b\n    - c\n- d\n")
        #expect(d.nest(1..<2, by: 1, place: nil) != nil)
        #expect(d.text == "- a\n    - b\n        - c\n- d\n")
        #expect(d.nest(1..<2, by: 1, place: nil) == nil)
        #expect(d.nest(1..<2, by: -1, place: nil) != nil)
        #expect(d.text == "- a\n- b\n    - c\n- d\n")
        #expect(d.nest(0..<1, by: 1, place: nil) == nil)
        _ = d.undo()
        #expect(d.text == "- a\n    - b\n        - c\n- d\n")
        _ = d.undo()
        _ = d.redo()
        #expect(d.text == "- a\n    - b\n        - c\n- d\n")
    }

    @Test func movingKeepsListsNumbered() {
        let d = BlockDocument(text: "1. a\n2. b\n\t- x\n3. c\n\nend")
        #expect(d.move(1..<2, up: true, place: nil) != nil)
        #expect(d.text == "1. b\n\t- x\n2. a\n3. c\n\nend")
        #expect(d.move(0..<1, up: true, place: nil) == nil)
        d.replace(0..<2, with: [])
        #expect(d.text == "1. a\n2. c\n\nend")
    }

    @Test func removedAndNewParagraphsStayApart() {
        let d = BlockDocument(text: "a\n# h\nb\n")
        d.replace(1..<2, with: [])
        #expect(d.text == "a\n\nb\n")
        d.replace(1..<1, with: [NoteBlock(.paragraph, "new"), NoteBlock(.bullet, "i"), NoteBlock(.bullet, "j")])
        #expect(d.text == "a\n\nnew\n\n- i\n- j\n\nb\n")
    }

    @Test func draggingIntoAnotherList() {
        let d = BlockDocument(text: "- a\n\t- b\n- c\n\np")
        #expect(d.move(2..<3, to: 1, depth: 1, place: nil) != nil)
        #expect(d.text == "- a\n\t- c\n\t- b\n\np")
        #expect(d.move(3..<4, to: 0, depth: 0, place: nil) != nil)
        #expect(shape(d) == ["p p", "- a", ".- c", ".- b"])
    }

    /// Whatever is done, what the editor shows is what the file reads as.
    @Test func randomEditsReadBackTheSame() {
        var random = SplitMix(seed: 42)
        for round in 0..<60 {
            let d = BlockDocument(text: sample)
            let start = d.text
            var steps = 0
            for _ in 0..<25 {
                let i = Int.random(in: 1..<d.blocks.count, using: &random)
                let j = min(d.blocks.count, i + Int.random(in: 1...2, using: &random))
                switch Int.random(in: 0..<8, using: &random) {
                case 0: if d.nest(i..<j, by: 1, place: nil) != nil { steps += 1 }
                case 1: if d.nest(i..<j, by: -1, place: nil) != nil { steps += 1 }
                case 2: if d.move(i..<j, up: Bool.random(using: &random), place: nil) != nil { steps += 1 }
                case 3 where d.blocks.count > 4: d.replace(i..<j, with: []); steps += 1
                case 4: d.replace(i..<i, with: [NoteBlock(.paragraph, "new \(i)")]); steps += 1
                case 5:
                    var b = d.blocks[i]
                    guard b.type.isRich, b.depth == 0 else { continue }
                    b.setType([.paragraph, .heading(2), .bullet, .ordered, .task(" "), .quote].randomElement(using: &random)!)
                    d.replace(i..<(i + 1), with: [b]); steps += 1
                default:
                    var b = d.blocks[i]
                    guard b.type.isRich else { continue }
                    var rich = b.parsed.text
                    rich.append(Run(["x", " y", "*", "# "].randomElement(using: &random)!))
                    b.setRich(rich)
                    d.replace(i..<(i + 1), with: [b]); steps += 1
                }
            }
            // Trailing spaces and depths under a removed parent aren't in Markdown.
            let clean = { (s: [String]) in s.map { $0.drop { $0 == "." }.trimmingCharacters(in: .whitespaces) } }
            #expect(clean(shape(BlockDocument(text: d.text))) == clean(shape(d)), "round \(round)\n\(d.text)")
            for _ in 0..<steps { _ = d.undo() }
            #expect(d.text == start)
        }
    }
}

/// The document after an edit, with `|` at the caret (blocks as `shape`).
private func after(_ text: String, _ body: (BlockDocument) -> Edit?) -> [String]? {
    let d = BlockDocument(text: text)
    let start = d.text
    guard let e = body(d) else { return nil }
    var out: [String] = []
    for (b, s) in zip(d.blocks, shape(d)) {
        switch e.place {
        case .text(b.id, let r):
            let t = b.parsed.text.string as NSString
            out.append(s.replacingOccurrences(of: t.replacingOccurrences(of: "\n", with: "⏎"), with: "", options: [.backwards, .anchored]) + (t.substring(to: r.lowerBound) + "|" + t.substring(from: r.lowerBound)).replacingOccurrences(of: "\n", with: "⏎"))
        case .blocks(let a, let h) where a == b.id || h == b.id: out.append("«" + s + "»")
        default: out.append(s)
        }
    }
    let now = d.text
    _ = d.undo()
    #expect(d.text == start)
    _ = d.redo()
    #expect(d.text == now)
    return out
}

@Suite struct KeyTests {
    @Test func returnKey() {
        #expect(after("one **two**") { $0.breakBlock(0, 5..<5, before: nil) } == ["p one t", "p |wo"])
        #expect(after("- a\n- b") { $0.breakBlock(0, 1..<1, before: nil) } == ["- a", "- |", "- b"])
        #expect(after("- a\n\t- b") { $0.breakBlock(0, 1..<1, before: nil) } == ["- a", ".- |", ".- b"])
        #expect(after("- [x] ab") { $0.breakBlock(0, 1..<1, before: nil) } == ["[x] a", "[ ] |b"])
        #expect(after("1. a\n2. b") { $0.breakBlock(0, 1..<1, before: nil) } == ["1. a", "2. |", "3. b"])
        #expect(after("## a") { $0.breakBlock(0, 1..<1, before: nil) } == ["h2 a", "p |"])
        #expect(after("## a") { $0.breakBlock(0, 0..<0, before: nil) } == ["p ", "h2 |a"])
        #expect(after("- a\n\t- ") { $0.breakBlock(1, 0..<0, before: nil) } == ["- a", "- |"])
        #expect(after("- a\n- ") { $0.breakBlock(1, 0..<0, before: nil) } == ["- a", "p |"])
        #expect(after("> a") { $0.breakBlock(0, 1..<1, before: nil) } == ["> a⏎|"])
        #expect(after("> a\n> ") { $0.breakBlock(0, 2..<2, before: nil) } == ["> a", "p |"])
    }

    @Test func deleteKeys() {
        #expect(after("a\n\nb") { $0.deleteAtStart(1, before: nil) } == ["p a|b"])
        #expect(after("- a\n\t- b") { $0.deleteAtStart(1, before: nil) } == ["- a", "- |b"])
        #expect(after("- a") { $0.deleteAtStart(0, before: nil) } == ["p |a"])
        #expect(after("# a") { $0.deleteAtStart(0, before: nil) } == ["p |a"])
        #expect(after("a") { $0.deleteAtStart(0, before: nil) } == nil)
        #expect(after("---\nb") { $0.deleteAtStart(1, before: nil) } == nil)
        #expect(after("- a\n- b") { $0.deleteAtEnd(0, before: nil) } == ["- a|b"])
        #expect(after("a\n\nb\n\nc") { $0.remove(1..<2, before: nil) } == ["«p a»", "p c"])
        #expect(after("a") { $0.remove(0..<1, before: nil) } == ["p |"])
    }

    @Test func typedMarkdown() throws {
        for (typed, want) in [("## ", "h2 |x"), ("- ", "- |x"), ("1. ", "1. |x"), ("7. ", "7. |x"), ("[] ", "[ ] |x"), ("[x] ", "[x] |x"), ("> ", "> |x"), ("```", "code |x")] {
            let d = BlockDocument(text: "p")
            var b = d.blocks[0]
            b.setRich(RichText(typed + "x"))
            d.replace(0..<1, with: [b])
            let e = try #require(d.shortcut(0, typed: typed, before: nil))
            #expect(e.place == .text(b.id, 0..<0))
            #expect(shape(d).first == want.replacingOccurrences(of: "|", with: ""))
        }
    }

    @Test func typedInlineMarkdown() {
        func typed(_ s: String) -> String? {
            InlineShortcut.apply(RichText(s), caret: s.utf16.count).map { InlineWriter.write($0.text) }
        }
        #expect(typed("a **b**") == "a **b**")
        #expect(typed("a **b*") == nil)
        #expect(typed("a *b*") == "a *b*")
        #expect(typed("2 * 3 *") == nil)
        #expect(typed("a_b_") == nil)
        #expect(typed("_b_") == "_b_")
        #expect(typed("`x`") == "`x`")
        #expect(typed("see [[Note]]") == "see [[Note]]")
        #expect(typed("![[a.png]]") == "![[a.png]]")
        #expect(typed("[t](http://x.y)") == "[t](http://x.y)")
        #expect(typed("$x^2$") == "$x^2$")
        #expect(typed("(a)") == nil)
        #expect(typed("[a]") == nil)
        #expect(InlineShortcut.apply(RichText("a **b**"), caret: 7)?.caret == 3)
    }

    @Test func pasting() {
        #expect(after("a b") { $0.paste("**x**", 0, 2..<2, before: nil) } == ["p a x|b"])
        #expect(after("ab") { $0.paste("- x\n- y", 0, 1..<1, before: nil) } == ["p a", "- x", "- y|", "p b"])
        #expect(after("- a\n\t- b") { $0.paste("- x\n\t- y", 1, 1..<1, before: nil) } == ["- a", ".- b", ".- x", "..- y|"])
        #expect(after("a") { $0.paste("x\n\ny", after: 0..<1, before: nil) } == ["p a", "«p x»", "«p y»"])
    }

    @Test func copiedCodeHasNoFence() {
        let d = BlockDocument(text: "a\n\n```sh\nls\n\n\tpwd\n```\n\n~~~\nb\n~~~\n\n- c\n  ```\n  d\n    e\n  ```\n\n```\n```\n")
        #expect(d.plain(1..<2) == "ls\n\n\tpwd")
        #expect(d.markdown(1..<2) == "```sh\nls\n\n\tpwd\n```")
        #expect(d.plain(2..<3) == "b")
        #expect(d.plain(4..<5) == "d\n  e")
        // With other blocks it's a piece of the note.
        #expect(d.plain(0..<2) == "a\n\n```sh\nls\n\n\tpwd\n```")
        #expect(d.plain(0..<1) == "a")
        // Nothing would be left of an empty one.
        #expect(d.plain(5..<6) == "```\n```")
    }
}

struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Test func picturesPutInTogetherAreOneBlock() {
    let text = "![](a.png, Фото/b.jpg, <c, d.heic>)\n\n- item\n  ![](a.png, b.png)\n\n![](a.png, notes.pdf)\n"
    let d = BlockDocument(text: text)
    #expect(d.blocks.first?.type == .gallery(["a.png", "Фото/b.jpg", "c, d.heic"]))
    #expect(d.blocks.last?.type == .other, "with another file it stays as it is written")
    #expect(d.text == text)
}

@Test func aMosaicFillsTheColumn() {
    let ratios: [CGFloat] = [1.5, 1, 0.75, 1.5, 1.5, 1], all = Mosaic.frames(ratios, width: 600)
    #expect(all.count == ratios.count)
    for (f, r) in zip(all, ratios) { #expect(abs(f.width - f.height * r) <= 2, "whole, in its proportions") }
    let rows = Dictionary(grouping: all, by: \.minY), last = rows.keys.max()
    #expect(rows.count > 1)
    for (y, row) in rows where y != last { #expect(row.map(\.maxX).max() == 600) }
    #expect(all.allSatisfy { $0.height <= 200 }, "no row is higher than what it aims at")
    for (a, b) in zip(all, all.dropFirst()) { #expect(a.minY < b.minY ? b.minY == a.maxY + 4 : abs(b.minX - a.maxX - 4) <= 1) }
    // Two wide ones side by side, on a phone too.
    #expect(Set(Mosaic.frames([1.5, 1.5], width: 358).map(\.minY)) == [0])
    // Sizes nobody can have.
    #expect(Mosaic.frames([0, .infinity, .nan], width: 300).allSatisfy { $0.width > 0 && $0.height > 0 })
    #expect(Mosaic.frames([1], width: 0).isEmpty && Mosaic.frames([], width: 300).isEmpty)
}
