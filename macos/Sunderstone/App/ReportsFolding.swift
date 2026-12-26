// The checks of folding: headings, lists and callouts, one by one and by
// levels, and that a folded note is still the same note.

import SunderstoneBlockEditor
import SunderstoneBlocks
import UIKit

extension AppScenario {
    private static let trip = """
        Едем вчетвером.

        ## Вещи

        Проверить до пятницы.

        ### Одежда

        - Куртка
        - Штаны
        \t- Тонкие
        \t- Тёплые
        - Шапка

        ## Дорога

        Поезд в 7:40.

        > [!tip] Совет
        > Билеты дешевле заранее.

        ## Маршрут

        Озеро, потом перевал.

        """

    private func block(_ s: String) -> Int { editor.document.blocks.firstIndex { $0.text == s || $0.text.hasPrefix(s) } ?? 0 }
    private func callout() -> Int { editor.document.blocks.firstIndex { if case .callout = $0.type { true } else { false } } ?? 0 }
    private var caretBlock: Int? { if case .text(let id, _) = editor.place { editor.document.index(of: id) } else { nil } }
    private func sees(_ s: String) -> Bool { !editor.document.isHidden(block(s)) && editor.rectOfBlock(block(s)).height > 0 }
    private func turn(_ i: Int, alike: Bool = false) { editor.turn(editor.document.blocks[i].id, alike: alike) }
    /// Where a block is on the screen.
    private func place(_ i: Int) -> CGFloat { editor.rectOfBlock(i).minY - editor.contentOffset.y }

    func folding() async {
        let path = "проверка/свёртка/Поездка.md", other = "проверка/свёртка/Другая.md", long = "проверка/свёртка/Длинная.md"
        put(path, Self.trip)
        put(other, "## Раз\n\nТекст раз.\n\n## Два\n\nТекст два. Ссылка на [[Поездка#Одежда]].\n")
        put(long, (1...150).map { a in "## Глава \(a)\n\n" + (1...8).map { "Абзац \($0) главы \(a), в нём несколько слов.\n\n" }.joined() + "- пункт\n\t- подпункт\n\t- ещё один\n\n### Подробнее \(a)\n\nЕщё текст.\n\n> [!note] Выноска \(a)\n> Её текст.\n" }.joined(separator: "\n"))
        store.send(.activated)
        await until { self.store.core.notesIn(folder: "проверка/свёртка", nested: false, order: .name).count == 3 }
        guard await open(path) else { return check("a note to fold", false) }
        check("a note opens with nothing folded", editor.document.blocks.indices.allSatisfy { !editor.document.isHidden($0) } && editor.can(.all) && !editor.can(.none))

        // One by one.
        editor.setContentOffset(CGPoint(x: 0, y: -editor.adjustedContentInset.top), animated: false)
        let things = block("Вещи"), y = place(things), height = editor.contentSize.height
        caret(block("Проверить") - editor.document.bodyStart, 4)
        turn(things)
        check("a heading folds what is under it", !sees("Проверить") && !sees("Одежда") && !sees("Тонкие") && sees("Дорога") && sees("Едем"))
        check("and stays in its place", abs(place(things) - y) < 0.5, "\(y) → \(place(things))")
        check("the note gets shorter", editor.contentSize.height < height || editor.contentSize.height <= editor.bounds.height)
        check("the caret goes to the heading", caretBlock == things, "\(String(describing: editor.place))")
        turn(things)
        check("and it opens again", sees("Проверить") && sees("Тёплые"))
        turn(block("Штаны"))
        check("a list item folds its own", !sees("Тонкие") && !sees("Тёплые") && sees("Шапка"))
        let c = callout(), open = editor.rectOfBlock(c).height
        turn(c)
        check("a callout folds to its title", editor.document.isFolded(c) && editor.rectOfBlock(c).height < open, "\(open) → \(editor.rectOfBlock(c).height)")
        turn(c)
        check("and opens", editor.rectOfBlock(c).height == open)

        // By levels, with the commands of the menu.
        Commands.run("fold.all")
        check("everything folds", ["Едем", "Вещи", "Дорога", "Маршрут"].allSatisfy(sees) && !sees("Проверить") && !sees("Поезд в") && !sees("Озеро"))
        Commands.run("fold.less")
        check("a level opens", sees("Проверить") && sees("Одежда") && !sees("Куртка") && editor.document.isFolded(callout()))
        Commands.run("fold.less")
        check("and one more", sees("Куртка") && sees("Штаны") && !sees("Тонкие"))
        Commands.run("fold.more")
        check("and back", sees("Одежда") && !sees("Куртка"))
        Commands.run("fold.level-2")
        check("to a level at once", sees("Одежда") && !sees("Куртка") && sees("Поезд в"))
        Commands.run("fold.open-all")
        check("everything opens", editor.document.blocks.indices.allSatisfy { !editor.document.isHidden($0) } && !editor.can(.none))
        turn(block("Дорога"), alike: true)
        check("all headings of a level at once", !sees("Поезд в") && !sees("Озеро") && !sees("Проверить"))
        await rest(500)
        check("the file knows nothing of it", read(path) == Self.trip)

        // What is wanted is seen.
        _ = editor.find("Тёплые")
        check("finding opens what hides the word", sees("Тёплые"))
        _ = editor.find("Озеро")
        check("and folds it again", sees("Озеро") && !sees("Тёплые"))
        editor.endFind(goThere: false)
        check("and all of it at the end", !sees("Озеро"))
        _ = editor.find("Тёплые")
        editor.endFind()
        check("going to the found word leaves it open", sees("Тёплые") && caretBlock == block("Тёплые"))
        Commands.run("fold.all")
        store.openLink("Поездка#Одежда")
        check("a link opens its heading", await until { self.sees("Одежда") && self.sees("Куртка") })
        Commands.run("fold.all")
        if let h = editor.headings.first(where: { $0.title == "Одежда" }) { editor.bring(h.id) }
        check("so does the outline", editor.headings.count == 4 && sees("Одежда") && sees("Куртка"))

        // Writing next to what is folded.
        Commands.run("fold.all")
        let i = block("Дорога")
        editor.go(to: .text(editor.document.blocks[i].id, 6..<6))
        type("!\nСначала автобус")
        check("writing under a folded heading opens it", sees("Сначала автобус") && sees("Поезд в"))
        check("and it's saved", await until { self.read(path)?.contains("## Дорога!\n\nСначала автобус\n\nПоезд") == true }, String(read(path)?.suffix(200) ?? ""))
        Commands.run("format.undo")
        while editor.document.canUndo { Commands.run("format.undo") }
        check("undo", await until { self.read(path) == Self.trip }, read(path) ?? "none")

        // Kept between visits, and through changes made elsewhere.
        Commands.run("fold.open-all")
        turn(block("Вещи"))
        put(path, Self.trip.replacingOccurrences(of: "Озеро, потом", with: "Лес, озеро, потом"))
        check("a change from outside keeps the folding", await until(6) { self.sees("Лес, озеро") } && !sees("Проверить"))
        _ = await self.open(other)
        check("another note isn't folded", sees("Текст раз") && store.prefs.local.places[path]?.folds?.count == 1, "\(String(describing: store.prefs.local.places[path]?.folds))")
        _ = await self.open(path)
        check("the note is folded as it was left", !sees("Проверить") && !sees("Куртка") && sees("Поезд в"))
        let again = BlockDocument(text: read(path) ?? "", title: "Поездка")
        again.startFolding(own: store.prefs.local.places[path]?.folds, all: false)
        check("also after the app was closed", again.blocks.indices.map(again.isHidden) == editor.document.blocks.indices.map(editor.document.isHidden))

        // The setting.
        _ = await self.open(other)
        store.prefs.foldsNotes = true
        store.tell(.settings)
        check("the setting folds the open note", !sees("Текст раз") && !sees("Текст два") && sees("Два"))
        _ = await self.open(path)
        check("not the one folded by hand", !sees("Проверить") && sees("Поезд в"))
        _ = await self.open(long)
        check("a note opens folded", !sees("Абзац 1 главы 1,") && sees("Глава 1") && sees("Глава 2") && !sees("Подробнее 1"))
        let start = editor.contentOffset.y
        await rest(400)
        check("and stays still", editor.contentOffset.y == start && editor.rectOfBlock(block("Глава 1")).height > 0)
        turn(block("Глава 1"))
        store.prefs.foldsNotes = false
        store.tell(.settings)
        check("what was opened by hand stays so", sees("Абзац 1 главы 1,") && !sees("Абзац 1 главы 2,"))
        _ = await self.open(other)
        check("the others open again", sees("Текст раз") && sees("Текст два"))

        // A long note, at once.
        _ = await self.open(long)
        await until { self.editor.document.blocks.indices.allSatisfy(self.editor.isMeasured) }
        var one: [Double] = [], all: [Double] = []
        func time(_ list: inout [Double], _ body: () -> Void) {
            let t = CACurrentMediaTime()
            body()
            editor.layoutIfNeeded()
            CATransaction.flush()
            list.append((CACurrentMediaTime() - t) * 1000)
        }
        for k in 0..<12 {
            time(&all) { Commands.run(k % 2 == 0 ? "fold.open-all" : "fold.all") }
            await rest(30)
        }
        for k in 1...12 {
            time(&one) { turn(block("Глава \(k)")) }
            await rest(30)
        }
        number("folding one heading of \(editor.document.blocks.count) blocks", one)
        number("folding all of them", all)
        check("folding is instant", one.sorted()[6] < 16 && all.sorted()[6] < 33, "\(one) \(all)")
        check("a note folded and opened is the same", read(long) == editor.document.text)
        Commands.run("fold.open-all")
    }
}
