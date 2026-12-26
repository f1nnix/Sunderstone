import Foundation
import Testing

@testable import SunderstoneBlocks

/// What is seen of a note: `›` before a folded block, `⌄` before one that
/// could be, spaces for depth.
private func seen(_ d: BlockDocument) -> [String] {
    d.blocks.indices.filter { !d.isHidden($0) }.map { i in
        let b = d.blocks[i]
        let words = if case .callout(let h) = b.type { h + (d.isFolded(i) ? "" : "|" + b.text) } else { b.text }
        return String(repeating: " ", count: b.depth) + (d.isFolded(i) ? "›" : d.canFold(i) ? "⌄" : "") + words
    }
}

private func at(_ d: BlockDocument, _ text: String) -> Int { d.blocks.firstIndex { $0.text == text }! }

private let note = """
    До всего.

    ## Раз

    текст раз

    - а
    \t- а1
    \t\t- а2
    \t- а3
    - б

    ### Раз-раз

    глубже

    > [!note] Врезка
    > внутри

    ## Два

    текст два

    """

@Suite struct FoldingTests {
    @Test func whatIsUnderWhat() {
        let d = BlockDocument(text: note, title: "Имя")
        func under(_ s: String) -> [String] { d.under(at(d, s)).map { d.blocks[$0].text } }
        #expect(under("Раз") == ["текст раз", "а", "а1", "а2", "а3", "б", "Раз-раз", "глубже", "внутри"])
        #expect(under("Раз-раз") == ["глубже", "внутри"])
        #expect(under("Два") == ["текст два"])
        #expect(under("а") == ["а1", "а2", "а3"])
        #expect(d.over(at(d, "а2")).map { d.blocks[$0].text } == ["а1", "а", "Раз"])
        #expect(d.over(at(d, "внутри")).map { d.blocks[$0].text } == ["Раз-раз", "Раз"])
        #expect(d.over(at(d, "До всего.")).isEmpty)
        #expect(!d.canFold(0) && !d.canFold(at(d, "б")) && !d.canFold(at(d, "глубже")) && d.canFold(at(d, "внутри")))
    }

    @Test func levels() {
        let d = BlockDocument(text: note, title: "Имя")
        #expect(d.fold(toLevel: 1))
        #expect(seen(d) == ["Имя", "До всего.", "›Раз", "›Два"])
        #expect(d.fold(toLevel: 2))
        #expect(seen(d) == ["Имя", "До всего.", "⌄Раз", "текст раз", "›а", "б", "›Раз-раз", "⌄Два", "текст два"])
        #expect(d.fold(toLevel: 3))
        #expect(seen(d) == ["Имя", "До всего.", "⌄Раз", "текст раз", "⌄а", " ›а1", " а3", "б", "⌄Раз-раз", "глубже", "›[!note] Врезка", "⌄Два", "текст два"])
        #expect(!d.fold(toLevel: 3))
        #expect(d.unfoldAll())
        #expect(d.blocks.indices.allSatisfy { !d.isHidden($0) })
        #expect(d.text == note)
    }

    /// The same way there and back, a level at a time.
    @Test func moreAndLess() {
        let d = BlockDocument(text: note, title: "Имя")
        var steps = [seen(d)]
        while d.foldMore() { steps.append(seen(d)) }
        #expect(steps.count == 4 && steps.last == ["Имя", "До всего.", "›Раз", "›Два"])
        for s in steps.dropLast().reversed() {
            #expect(d.foldLess())
            #expect(seen(d) == s)
        }
        #expect(!d.foldLess())
    }

    /// `# Name` at the start is like the name: folding all leaves its parts.
    @Test func headingOverAll() {
        let d = BlockDocument(text: "# Всё\n\nнач\n\n## Раз\n\nа\n\n## Два\n\nб\n", title: "Имя")
        d.fold(toLevel: 1)
        #expect(seen(d) == ["Имя", "⌄Всё", "нач", "›Раз", "›Два"])
        d.fold([1])
        #expect(seen(d) == ["Имя", "›Всё"])
        #expect(d.foldLess())
        #expect(seen(d) == ["Имя", "⌄Всё", "нач", "›Раз", "›Два"])
        let two = BlockDocument(text: "# Раз\n\nа\n\n# Два\n\nб\n", title: "Имя")
        two.fold(toLevel: 1)
        #expect(seen(two) == ["Имя", "›Раз", "›Два"])
    }

    @Test func alike() {
        let d = BlockDocument(text: note, title: "Имя")
        d.fold(d.alike(at(d, "Раз")))
        #expect(seen(d) == ["Имя", "До всего.", "›Раз", "›Два"])
        d.unfoldAll()
        #expect(d.alike(at(d, "а1")).map { d.blocks[$0].text } == ["а1"])
    }

    @Test func goingThere() {
        let d = BlockDocument(text: note, title: "Имя")
        d.fold(toLevel: 1)
        #expect(d.unfold(toShow: at(d, "а2")))
        #expect(seen(d) == ["Имя", "До всего.", "⌄Раз", "текст раз", "⌄а", " ⌄а1", "  а2", " а3", "б", "›Раз-раз", "›Два"])
        #expect(d.unfold(toShow: at(d, "внутри"), inside: false))
        #expect(d.isFolded(at(d, "внутри")))
        #expect(d.unfold(toShow: at(d, "внутри")))
        #expect(!d.unfold(toShow: at(d, "внутри")))
        #expect(d.shown(after: at(d, "Два")) == at(d, "текст два") || d.isFolded(at(d, "Два")))
    }

    // MARK: Changes to a folded block

    @Test func wholeSectionsMove() {
        let text = "## А\n\nа\n\n## Б\n\nб\n\n### Б1\n\nв\n\n## В\n\nг\n"
        let d = BlockDocument(text: text, title: "Имя")
        d.fold([at(d, "Б")])
        let b = at(d, "Б")
        #expect(d.move(b..<(b + 1), up: true, place: nil) != nil)
        #expect(d.text == "## Б\n\nб\n\n### Б1\n\nв\n\n## А\n\nа\n\n## В\n\nг\n")
        #expect(d.move(1..<2, up: true, place: nil) == nil)
        #expect(d.move(1..<2, up: false, place: nil) != nil && d.move(at(d, "Б")..<(at(d, "Б") + 1), up: false, place: nil) != nil)
        #expect(d.text == "## А\n\nа\n\n## В\n\nг\n\n## Б\n\nб\n\n### Б1\n\nв\n")
        #expect(d.isFolded(at(d, "Б")))
        #expect(d.move(at(d, "Б")..<(at(d, "Б") + 1), up: false, place: nil) == nil)
        while d.undo() != nil {}
        #expect(d.text == text)
        // Copied, doubled and removed whole.
        #expect(d.markdown(d.withSubtrees(b..<(b + 1))) == "## Б\n\nб\n\n### Б1\n\nв")
        let copy = d.duplicate(b..<(b + 1), before: nil)
        #expect(copy?.change.new.count == 4 && seen(d) == ["Имя", "⌄А", "а", "›Б", "›Б", "⌄В", "г"])
        if case .blocks(let a, let h)? = copy?.place { #expect(a == h) } else { Issue.record("no place") }
        _ = d.undo()
        let gone = d.remove(b..<(b + 1), before: nil)
        #expect(d.text == "## А\n\nа\n\n## В\n\nг\n")
        #expect(gone?.place == .blocks(anchor: d.blocks[at(d, "а")].id, head: d.blocks[at(d, "а")].id))
        _ = d.undo()
        #expect(seen(d) == ["Имя", "⌄А", "а", "›Б", "⌄В", "г"])
    }

    @Test func returnAfterFoldedItem() {
        let d = BlockDocument(text: "1. а\n\t- а1\n2. б\n", title: "Имя")
        d.fold([1])
        guard case .text(let id, _) = d.breakBlock(1, 1..<1, before: nil).place else { return }
        #expect(d.text == "1. а\n\t- а1\n2. \n3. б\n")
        #expect(!d.isHidden(d.index(of: id)!))
        #expect(seen(d) == ["Имя", "›а", "", "б"])
    }

    /// Only what is seen becomes something else.
    @Test func convertingFolded() {
        let d = BlockDocument(text: "## А\n\nа\n\n- б\n", title: "Имя")
        d.fold([1])
        _ = d.convert(d.whole(1..<2), to: .heading(3), before: nil)
        #expect(d.text == "### А\n\nа\n\n- б\n")
    }

    @Test func nothingSeenIsLost() {
        let d = BlockDocument(text: "а\n\n## Б\n\nб\n", title: "Имя")
        d.fold([at(d, "Б")])
        let id = d.blocks[1].id, was = Dictionary(uniqueKeysWithValues: d.blocks.indices.map { (d.blocks[$0].id, !d.isHidden($0)) })
        _ = d.move(1..<2, up: false, place: nil)
        let i = d.index(of: id)!
        #expect(d.isHidden(i))
        d.keepSeen(from: 1) { was[d.blocks[$0].id] ?? false }
        #expect(!d.isHidden(i))
    }

    // MARK: Between visits

    @Test func remembered() {
        let d = BlockDocument(text: note, title: "Имя")
        d.startFolding(own: nil, all: false)
        #expect(seen(d).count == d.blocks.count && d.ownFolds(all: false) == nil)
        d.fold([at(d, "а"), at(d, "Два")])
        let own = d.ownFolds(all: false), way = seen(d)
        #expect(own?.count == 2)
        // The same file, and one with more in it.
        let again = BlockDocument(text: note, title: "Имя")
        again.startFolding(own: own, all: true)
        #expect(seen(again) == way)
        let more = BlockDocument(text: "Новое.\n\nЕщё.\n\n" + note, title: "Имя")
        more.startFolding(own: own, all: false)
        #expect(Array(seen(more).dropFirst(3)) == Array(way.dropFirst()))
        let none = BlockDocument(text: "другое", title: "Имя")
        none.startFolding(own: own, all: false)
        #expect(none.folds.isEmpty)
    }

    @Test func foldedAtFirst() {
        let text = "## А\n\n> [!note]- Раз\n> а\n\n> [!note]+ Два\n> б\n"
        let d = BlockDocument(text: text, title: "Имя")
        d.startFolding(own: nil, all: false)
        #expect(seen(d) == ["Имя", "⌄А", "›[!note]- Раз", "⌄[!note]+ Два|б"])
        #expect(d.ownFolds(all: false) == nil)
        // Opened by the user: that is remembered, too.
        d.fold([2], false)
        #expect(d.ownFolds(all: false) == [])
        let all = BlockDocument(text: text)
        all.startFolding(own: nil, all: true)
        #expect(seen(all).count == 3 && all.ownFolds(all: true) == nil && all.ownFolds(all: false) != nil)
        // Turned off: only for what the user didn't fold.
        #expect(all.changeStart(all: false))
        #expect(seen(all) == ["⌄А", "›[!note]- Раз", "⌄[!note]+ Два|б"])
        #expect(!d.changeStart(all: true))
        // The user's own once, then never as others again.
        d.startFolding(own: nil, all: true)
        #expect(!d.isHidden(3))
    }

    @Test func quickOnLongNotes() {
        var text = ""
        for i in 0..<400 { text += "## \(i)\n\nтекст\n\n### внутри\n\n" + (0..<20).map { "- пункт \($0)\n\t- глубже\n" }.joined() + "\n" }
        let d = BlockDocument(text: text, title: "Имя")
        let start = ContinuousClock.now
        d.fold(toLevel: 1)
        #expect(d.isHidden(d.blocks.count - 1))
        #expect(ContinuousClock.now - start < .milliseconds(100))
    }
}
