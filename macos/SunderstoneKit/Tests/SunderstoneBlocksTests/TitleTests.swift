import Foundation
import Testing

@testable import SunderstoneBlocks

/// Blocks as `T name`, `p text`, `- item`, with `|` at the caret.
private func shown(_ d: BlockDocument, _ place: Place? = nil) -> [String] {
    d.blocks.map { b in
        var text = b.parsed.text.string
        if case .text(b.id, let r) = place { text = (text as NSString).replacingCharacters(in: NSRange(location: r.lowerBound, length: 0), with: "|") }
        let kind = switch b.type {
        case .title: "T"
        case .paragraph: "p"
        case .heading: "h"
        case .bullet: "-"
        case .frontmatter: "---"
        default: "?"
        }
        let line = kind + " " + text.replacingOccurrences(of: "\n", with: "⏎")
        if case .blocks(let a, let h) = place, a == b.id || h == b.id { return "«" + line + "»" }
        return line
    }
}

/// What an edit makes of a note called `Имя`; the file's text comes back
/// with undo.
private func after(_ text: String, properties: Bool = false, _ body: (BlockDocument) -> Edit?) -> [String]? {
    let d = BlockDocument(text: text, title: "Имя", showsFrontmatter: properties)
    #expect(d.text == text)
    guard let e = body(d) else { return nil }
    let out = shown(d, e.place), now = d.text, name = d.title
    #expect(d.blocks.first?.type == .title && d.blocks.dropFirst().allSatisfy { $0.type != .title })
    if d.undo() != nil {
        #expect(d.text == text)
        #expect(d.title == "Имя")
        _ = d.redo()
        #expect(d.text == now)
        #expect(d.title == name)
    }
    return out
}

private let front = "---\ntags: a\n---"

@Suite struct TitleTests {
    @Test(arguments: ["", "\n", "a", "a\n\nb\n", "\n\na", "---\nx: 1\n---", "---\nx: 1\n---\n", "---\nx: 1\n---\n\n# h\ntext\n", "\u{FEFF}a\r\n\r\nb\r\n", "---\r\nx: 1\r\n---\r\ntext\r\n"])
    func fileStaysAsItWas(_ text: String) {
        for properties in [true, false] {
            let d = BlockDocument(text: text, title: "Имя", showsFrontmatter: properties)
            #expect(d.text == text)
            #expect(d.title == "Имя" && d.blocks.count > 1)
            #expect(d.frontmatter == BlockDocument(text: text).frontmatter)
            #expect(d.merge(text) == nil)
            // There and back.
            _ = d.showFrontmatter(!properties)
            #expect(d.frontmatter == BlockDocument(text: text).frontmatter)
            _ = d.showFrontmatter(properties)
            #expect(d.text.trimmingCharacters(in: .newlines) == text.trimmingCharacters(in: .newlines))
        }
    }

    @Test func returnInTheName() {
        #expect(after("a") { $0.breakBlock(0, 3..<3, before: nil) } == ["T Имя", "p |", "p a"])
        #expect(after("") { $0.breakBlock(0, 3..<3, before: nil) } == ["T Имя", "p |"])
        #expect(after("a") { $0.breakBlock(0, 1..<1, before: nil) } == ["T И", "p |мя", "p a"])
        #expect(after("") { $0.breakBlock(0, 1..<1, before: nil) } == ["T И", "p |мя"])
        #expect(after("a") { $0.breakBlock(0, 0..<0, before: nil) } == ["T Имя", "p |a"])
        #expect(after("") { $0.breakBlock(0, 1..<3, before: nil) } == ["T И", "p |"])
        #expect(after(front + "\na", properties: true) { $0.breakBlock(0, 1..<1, before: nil) } == ["T И", "--- ---⏎tags: a⏎---", "p |мя", "p a"])
        #expect(after(front + "\na") { $0.breakBlock(0, 1..<1, before: nil) } == ["T И", "p |мя", "p a"])
    }

    @Test func deleteAtTheName() {
        #expect(after("a") { $0.deleteAtStart(0, before: nil) } == nil)
        #expect(after("a\n\nb") { $0.deleteAtStart(1, before: nil) } == ["T Имя|a", "p b"])
        #expect(after("a") { $0.deleteAtStart(1, before: nil) } == ["T Имя|a", "p "])
        #expect(after("a **b**") { $0.deleteAtStart(1, before: nil) } == ["T Имя|", "p a b"])
        #expect(after("a\nb") { $0.deleteAtStart(1, before: nil) } == ["T Имя|", "p a⏎b"])
        #expect(after(String(repeating: "я", count: 200)) { $0.deleteAtStart(1, before: nil) }?.first == "T Имя|")
        #expect(after("") { $0.deleteAtStart(1, before: nil) } == ["T Имя|", "p "])
        #expect(after("# a") { $0.deleteAtStart(1, before: nil) } == ["T Имя", "p |a"])
        #expect(after("a\n\nb") { $0.deleteAtEnd(0, before: nil) } == ["T Имя|a", "p b"])
        #expect(after("- a") { $0.deleteAtEnd(0, before: nil) } == ["T Имя|", "- a"])
        // There and back.
        let d = BlockDocument(text: "a", title: "Одно два")
        _ = d.breakBlock(0, 4..<4, before: nil)
        _ = d.deleteAtStart(1, before: nil)
        #expect(shown(d) == ["T Одно два", "p a"])
    }

    @Test func wholeBlocksLeaveTheNameAlone() {
        #expect(after("a\n\nb") { $0.remove(0..<3, before: nil) } == ["T Имя", "p |"])
        #expect(after("a\n\nb") { $0.remove(0..<2, before: nil) } == ["T Имя", "«p b»"])
        #expect(after("a") { $0.remove(0..<1, before: nil) } == nil)
        #expect(after("a") { $0.duplicate(0..<1, before: nil) } == nil)
        #expect(after("a") { $0.duplicate(0..<2, before: nil) } == ["T Имя", "p a", "«p a»"])
        #expect(after("a") { $0.convert(0..<1, to: .bullet, before: nil) } == nil)
        #expect(after("a\n\nb") { $0.convert(0..<3, to: .bullet, before: nil) } == ["T Имя", "«- a»", "«- b»"])
        for properties in [true, false] {
            let d = BlockDocument(text: front + "\na\n\n- b\n- c", title: "Имя", showsFrontmatter: properties), n = d.textStart
            #expect(d.move(n..<(n + 1), up: true, place: nil) == nil)
            #expect(d.move(0..<1, up: false, place: nil) == nil)
            #expect(d.nest(0..<1, by: 1, place: nil) == nil)
            #expect(d.move(0..<1, to: 3, depth: 0, place: nil) == nil)
            _ = d.move((n + 1)..<(n + 2), to: 0, depth: 0, place: nil)
            #expect(d.text == front + "\n\n- b\n\na\n- c")
            #expect(d.title == "Имя")
        }
        // Whatever it is.
        let d = BlockDocument(text: "a\n\nb", title: "Имя")
        d.replace(0..<3, with: [])
        #expect(shown(d) == ["T Имя", "p "])
    }

    @Test func paste() {
        #expect(after("a") { $0.paste("x", 0, 3..<3, before: nil) } == ["T Имяx|", "p a"])
        #expect(after("a") { $0.paste("# Другое\n", 0, 0..<3, before: nil) } == ["T Другое|", "p a"])
        #expect(after("a") { $0.paste("2026. Планы", 0, 0..<3, before: nil) } == ["T 2026. Планы|", "p a"])
        #expect(after("a") { $0.paste("x\n\n- y\n- z", 0, 0..<3, before: nil) } == ["T x", "- y", "- z|", "p a"])
        #expect(after("a") { $0.paste("x\ny", 0, 0..<3, before: nil) } == ["T x", "p y|", "p a"])
        #expect(after(front + "\na", properties: true) { $0.paste("x", after: 0..<1, before: nil) } == ["T Имя", "--- ---⏎tags: a⏎---", "«p x»", "p a"])
        let d = BlockDocument(text: "a\n\nb", title: "Имя")
        #expect(d.markdown(0..<1) == "Имя")
        #expect(d.markdown(0..<3) == "# Имя\n\na\n\nb")
        #expect(d.markdown(1..<2) == "a")
    }

    @Test func nameFromOutside() {
        let d = BlockDocument(text: "a", title: "Имя")
        func type(_ i: Int, _ text: String) {
            var b = d.blocks[i]
            b.setText(text)
            d.replace(i..<(i + 1), with: [b], typing: b.id)
            d.endTyping()
        }
        type(1, "ab")
        let v = d.textVersion
        type(0, "Имя/2")
        #expect(d.textVersion == v)
        #expect(d.setTitle("Имя-2") != nil)
        #expect(d.setTitle("Имя-2") == nil)
        type(1, "abc")
        #expect(d.text == "abc")
        _ = d.undo()
        #expect(shown(d) == ["T Имя-2", "p ab"])
        _ = d.undo()
        #expect(shown(d) == ["T Имя", "p ab"])
        _ = d.redo()
        #expect(shown(d) == ["T Имя-2", "p ab"])
        _ = d.undo()
        #expect(d.setTitle("Третье") != nil)
        _ = d.redo()
        _ = d.undo()
        #expect(shown(d) == ["T Третье", "p ab"])
        _ = d.undo()
        #expect(shown(d) == ["T Третье", "p a"])
        #expect(!d.canUndo)
    }

    @Test func hiddenProperties() throws {
        let d = BlockDocument(text: front + "\na\n", title: "Имя", showsFrontmatter: false)
        #expect(shown(d) == ["T Имя", "p a"])
        #expect(d.frontmatter == front)
        let c = try #require(d.setFrontmatter("---\ntags: b\n---\n", place: nil))
        #expect(c.old.isEmpty && c.new.isEmpty)
        #expect(d.text == "---\ntags: b\n---\na\n")
        _ = d.setFrontmatter("", place: nil)
        #expect(d.text == "a\n")
        _ = d.undo()
        #expect(d.text == "---\ntags: b\n---\na\n")
        _ = d.undo()
        #expect(d.text == front + "\na\n")
        _ = d.redo()
        #expect(d.text == "---\ntags: b\n---\na\n")
        // Someone else's properties aren't undone; other changes are.
        d.replace(2..<2, with: [NoteBlock(.paragraph, "b")])
        #expect(d.merge("---\ntags: c\n---\na\n\nb\n") != nil)
        #expect(d.frontmatter == "---\ntags: c\n---")
        _ = d.undo()
        #expect(d.text == "---\ntags: c\n---\na\n")
        #expect(!d.canUndo)
        // The first properties, and words after nothing but properties.
        let e = BlockDocument(text: "a", title: "Имя", showsFrontmatter: false)
        _ = e.setFrontmatter(front, place: nil)
        #expect(e.text == front + "\na")
        _ = e.undo()
        #expect(e.text == "a")
        for text in [front, front + "\n"] {
            for properties in [true, false] {
                let f = BlockDocument(text: text, title: "Имя", showsFrontmatter: false)
                #expect(shown(f) == ["T Имя", "p "])
                if properties { _ = f.showFrontmatter(true) }
                var b = f.blocks[f.textStart]
                b.setText("x")
                f.replace(f.textStart..<(f.textStart + 1), with: [b], typing: b.id)
                #expect(f.text == front + "\nx" + (text.hasSuffix("\n") && !properties ? "\n" : ""))
                #expect(f.block(atLine: 3)?.index == f.textStart)
            }
        }
    }

    @Test func linesOfTheFile() {
        for properties in [true, false] {
            let d = BlockDocument(text: front + "\na\n\nb\nc\n", title: "Имя", showsFrontmatter: properties)
            #expect(d.block(atLine: 0)?.index == 1)
            #expect(d.blocks[d.block(atLine: 3)!.index].text == "a")
            #expect(d.block(atLine: 6)! == (d.blocks.count - 1, 1))
        }
    }

    /// Anything done to the blocks of a note with a name: the name stays
    /// first, and the file has the same blocks without it.
    @Test func randomEdits() {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            let properties = Bool.random()
            let d = BlockDocument(text: front + "\na\n\n- b\n\t- c\n- d\n\n# h\n\nx **y**\n", title: "Имя", showsFrontmatter: properties)
            for _ in 0..<12 {
                let n = d.blocks.count, a = Int.random(in: 0..<n, using: &random), r = a..<Int.random(in: (a + 1)...n, using: &random)
                switch Int.random(in: 0..<12, using: &random) {
                case 0: _ = d.remove(r, before: nil)
                case 1: _ = d.duplicate(r, before: nil)
                case 2: _ = d.convert(r, to: [.bullet, .paragraph, .quote].randomElement()!, before: nil)
                case 3: _ = d.move(r, up: Bool.random(), place: nil)
                case 4: _ = d.move(r, to: Int.random(in: 0...n, using: &random), depth: 0, place: nil)
                case 5: _ = d.nest(r, by: Bool.random() ? 1 : -1, place: nil)
                case 6: if d.blocks[a].type.isEditable { _ = d.breakBlock(a, 0..<min(1, d.blocks[a].parsed.text.length), before: nil) }
                case 7: _ = d.deleteAtStart(a, before: nil)
                case 8: _ = d.deleteAtEnd(a, before: nil)
                case 9: _ = d.undo()
                case 10: if d.blocks[a].type.isEditable { _ = d.paste("p\n\n- q", a, 0..<0, before: nil) }
                default: _ = d.setFrontmatter(["", front, "---\nz: 1\n---"].randomElement()!, place: nil)
                }
                #expect(d.blocks[0].type == .title && d.blocks.count > 1 && d.blocks.dropFirst().allSatisfy { $0.type != .title })
                let again = BlockDocument(text: d.text)
                #expect(again.frontmatter == d.frontmatter)
            }
            while d.undo() != nil {}
            #expect(d.text == front + "\na\n\n- b\n\t- c\n- d\n\n# h\n\nx **y**\n")
            #expect(d.title == "Имя")
        }
    }
}
