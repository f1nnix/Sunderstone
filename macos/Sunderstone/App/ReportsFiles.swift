// The checks of files in notes: PDF, films, sound, texts (SampleFiles.swift).

import SunderstoneBlockEditor
import SunderstoneBlocks
import UIKit

extension UIView {
    /// The first view under this one that is what is looked for.
    func first<V: UIView>(_ type: V.Type, _ test: (V) -> Bool = { _ in true }) -> V? {
        if let v = self as? V, test(v) { return v }
        for s in subviews { if let v = s.first(type, test) { return v } }
        return nil
    }
}

extension NSObject {
    /// What a screen reader finds by its name: SwiftUI's buttons have no views.
    func spoken(_ name: String) -> NSObject? {
        if isAccessibilityElement { return accessibilityLabel == name ? self : nil }
        var inside = accessibilityElements ?? []
        if inside.isEmpty, let v = self as? UIView { inside = v.subviews }
        for case let o as NSObject in inside { if let found = o.spoken(name) { return found } }
        return nil
    }
}

/// How many clearly different colours a view has: nothing drawn has two or three.
@MainActor private func colours(_ v: UIView) -> Int {
    let small = CGSize(width: 60, height: 60), f = UIGraphicsImageRendererFormat()
    f.scale = 1
    f.preferredRange = .standard
    let i = UIGraphicsImageRenderer(size: small, format: f).image { _ in v.drawHierarchy(in: CGRect(origin: .zero, size: small), afterScreenUpdates: false) }
    guard let d = i.cgImage?.dataProvider?.data as Data? else { return 0 }
    var seen: Set<Int> = []
    for k in stride(from: 0, to: d.count - 4, by: 4) { seen.insert(Int(d[k] >> 5) << 6 | Int(d[k + 1] >> 5) << 3 | Int(d[k + 2] >> 5)) }
    return seen.count
}

extension AppScenario {
    private func item(_ title: String, _ list: [UIMenuElement]) -> UIAction? {
        for e in list {
            if let a = e as? UIAction, a.title == title { return a }
            if let m = e as? UIMenu, let a = item(title, m.children) { return a }
        }
        return nil
    }

    private func press(_ label: String, _ v: UIView?) -> Bool {
        guard let b = v?.first(UIControl.self, { $0.accessibilityLabel == label }), b.isEnabled else { return false }
        b.sendActions(for: .touchUpInside)
        return true
    }

    /// "2 / 3", as the block shows it.
    private func number(of v: UIView) -> String? { v.first(UIControl.self, { $0.accessibilityLabel == tr("Перейти к странице…") })?.accessibilityValue }

    private var embeds: [String: NoteBlock.ID] {
        Dictionary(editor.document.blocks.compactMap { b in if case .embed(let r) = b.type { (r.name, b.id) } else { nil } }, uniquingKeysWith: { a, _ in a })
    }

    private func top(_ id: NoteBlock.ID) { editor.setContentOffset(CGPoint(x: 0, y: editor.document.index(of: id).map { editor.rectOfBlock($0).minY - editor.adjustedContentInset.top - 8 } ?? 0), animated: false) }

    /// Every kind in one note: shown, in its place, and the note as it was.
    func embeddedFiles() async {
        let dir = "проверка/файлы"
        // A name written as other programs do, `й` in two letters.
        let slides = "Слайды проверки.pdf", apart = slides.decomposedStringWithCanonicalMapping
        put("\(dir)/Список.txt", "Мука\nМолоко\n")
        SampleFiles.pdf(url("\(dir)/Книга.pdf"), pages: 6, "Книга")
        SampleFiles.pdf(url("\(dir)").appending(path: apart), pages: 3, "Слайд", CGSize(width: 960, height: 540))
        SampleFiles.sound(url("\(dir)/Голос.m4a"), seconds: 3)
        await SampleFiles.film(url("\(dir)/Плёнка.mp4"))
        put("\(dir)/Расходы.csv", "Дата;Сколько\n" + (1...200).map { "\($0 % 28 + 1).11.2026;\($0),50\n" }.joined())
        put("\(dir)/печь.py", (1...60).map { "x\($0) = \($0)  # строка\n" }.joined())
        put("\(dir)/План.canvas", SampleFiles.canvas)
        put("\(dir)/Блин.svg", SampleFiles.svg)
        put("\(dir)/Архив.zip", "PK")
        put("\(dir)/Сломан.pdf", "не PDF")
        let shown = ["Книга.pdf", "\(slides)#page=2", "Голос.m4a", "Плёнка.mp4", "Расходы.csv", "печь.py", "Список.txt", "План.canvas", "Архив.zip", "Сломан.pdf", "Нет такого.pdf"]
        let text = "Начало  \n\n" + shown.map { "![[\($0)]]\n\n" }.joined() + "* конец\n"
        put("\(dir)/Все файлы.md", text)
        store.send(.activated)
        check("files are found", await until(12) { self.store.core.resolveFile(target: slides) != nil && self.store.core.notePath("Все файлы") != nil && self.store.core.resolveFile(target: "Архив.zip") != nil })
        guard await open("\(dir)/Все файлы.md") else { return check("a note with files opens", false) }
        let ids = embeds
        editor.layoutIfNeeded()
        await until { self.editor.document.blocks.indices.allSatisfy { self.editor.isMeasured($0) } }
        let places = editor.document.blocks.indices.map { editor.rectOfBlock($0) }
        var kinds: [String] = []
        for (name, kind) in [("Книга.pdf", .pdf), (slides, .pdf), ("Голос.m4a", .audio), ("Плёнка.mp4", .video), ("Расходы.csv", .table), ("печь.py", .text(language: "py")), ("Список.txt", .text(language: "")), ("План.canvas", .canvas), ("Архив.zip", .other), ("Сломан.pdf", .other)] as [(String, FileKind)] {
            guard let id = ids[name] else { kinds.append("\(name): no block"); continue }
            top(id)
            if await !until(3, { self.editor.fileView(id)?.facts.kind == kind }) { kinds.append("\(name): \(String(describing: editor.fileView(id)?.facts.kind))") }
            await rest(120)
        }
        check("every kind of file is shown in the note", kinds.isEmpty, kinds.joined(separator: ", "))
        check("a file that isn't there is a card", ids["Нет такого.pdf"].map { editor.fileView($0) == nil } ?? false)
        check("nothing moves when files load", editor.document.blocks.indices.map { editor.rectOfBlock($0) } == places)
        if let id = ids[slides] {
            top(id)
            var seen: Set<String> = []
            for _ in 0..<60 {
                if let s = editor.fileView(id).flatMap({ number(of: $0) }) { seen.insert(s) }
                await rest(8)
            }
            check("its number doesn't blink when it wakes", seen == ["2 / 3"], "\(seen)")
            check("a PDF starts at the page of its link", await until { self.editor.fileView(id)?.page == 2 && self.editor.fileView(id)?.isAwake == true }, "\(editor.fileView(id)?.page ?? 0)")
            let y = editor.contentOffset.y
            check("its page is drawn", await until { self.editor.fileView(id).map { colours($0) > 3 } ?? false })
            check("the next page", press(tr("Следующая страница"), editor.fileView(id)) ? await until { self.editor.fileView(id)?.page == 3 } : false, "\(editor.fileView(id)?.page ?? 0)")
            let at = editor.contentOffset.y
            check("turning pages leaves the note where it is", at == y)
            check("the pages end", !press(tr("Следующая страница"), editor.fileView(id)))
            // The caret is far from here, and undo doesn't go to it.
            editor.go(to: .text(editor.document.blocks[0].id, 0..<0), reveal: false)
            item(tr("Начинать с этой страницы"), editor.fileView(id)?.menu() ?? [])?.performWithSender(nil, target: nil)
            check("a PDF starts at another page", editor.document.text == text.replacing("#page=2", with: "#page=3"))
            Commands.run("format.undo")
            check("and undo takes it back", editor.document.text == text, editor.document.text)
            check("undo stays at the file", editor.contentOffset.y == y, "\(y) \(editor.contentOffset.y)")
            let before = FileHost.options
            for pages in FileOptions.Pages.allCases {
                FileHost.options.pages = pages
                await rest(80)
                let now = editor.fileView(id)?.page ?? 0
                check("the page stays with pages \(pages.rawValue)", now == 3 || pages == .two && now >= 2, "\(now)")
            }
            FileHost.options.fit = .page
            FileHost.options.themed = true
            await rest(80)
            check("the options are kept", store.prefs.files == FileHost.options)
            check("and the note stands still", editor.contentOffset.y == y, "\(y) \(editor.contentOffset.y)")
            FileHost.options = before
            top(ids["Архив.zip"] ?? id)
            await rest(200)
            top(id)
            check("a PDF is where it was left", await until { self.editor.fileView(id)?.isAwake == true && self.editor.fileView(id)?.page == 3 }, "\(editor.fileView(id)?.page ?? 0)")
        }
        if let id = ids["Голос.m4a"] {
            top(id)
            await until { self.editor.fileView(id) != nil }
            let v = editor.fileView(id)
            check("sound plays", press(tr("Слушать"), v) ? await until(6) { v?.first(UISlider.self).map { $0.value > 0.02 } ?? false } : false)
            check("and stops", press(tr("Пауза"), v) && v?.isPlaying == false)
        }
        if let id = ids["План.canvas"] {
            top(id)
            check("a canvas is drawn", await until { self.editor.fileView(id).map { colours($0) > 3 } ?? false }, "\(editor.fileView(id).map(colours) ?? 0)")
        }
        store.flush()
        await rest(300)
        check("a note with files is written as it was", read("\(dir)/Все файлы.md") == text)
        await alone(dir, slides)
        await speed(dir)
    }

    /// Files over the whole pane: from the list and by a link.
    private func alone(_ dir: String, _ slides: String) async {
        let note = "\(dir)/Все файлы.md"
        for name in ["Книга.pdf", "Расходы.csv", "печь.py", "План.canvas", "Блин.svg", "Голос.m4a", "Плёнка.mp4"] {
            if Kit.phone { main.showList(); await until { !self.main.isShowingNote } }
            store.open("\(dir)/\(name)")
            guard await until(4, { self.main.shownFile?.path == "\(dir)/\(name)" && self.main.shownFile?.file != nil }) else { check("\(name) opens by itself", false, "\(main.shownFile?.path ?? "none")"); continue }
        }
        check("files open by themselves", main.shownFile?.path?.hasSuffix("Плёнка.mp4") == true)
        if Kit.phone { main.back(); await until { self.main.shownFile == nil } } else { Commands.run("go.back") }
        guard await open(note) else { return check("the note comes back after a file", false) }
        check("the note comes back after a file", main.shownFile == nil && editor.document.blocks.count > 10)
        // It was left on another page.
        store.openLink("Книга.pdf#page=2", newTab: false)
        await until { self.main.shownFile?.file?.isAwake == true }
        if Kit.phone { main.back(); await until { self.main.shownFile == nil } } else { Commands.run("go.back") }
        _ = await open(note)
        store.openLink("Книга.pdf#page=4", newTab: false)
        check("a link opens a file at its page", await until(6) { self.main.shownFile?.file?.isAwake == true && self.main.shownFile?.file?.page == 4 }, "\(main.shownFile?.file?.page ?? 0)")
        await rest(400)
        if Kit.phone { main.back(); await until { self.main.shownFile == nil } } else { Commands.run("go.back") }
        check("back to the note from a file", await until { self.main.shownFile == nil && self.main.note.shown?.path == note })
        await rest(400)
    }

    /// Sixty PDFs and forty other files in one note.
    private func speed(_ dir: String) async {
        let first = url("\(dir)/много")
        try? FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        SampleFiles.pdf(first.appending(path: "п0.pdf"), pages: 20, "Много")
        // Real ones, if there are any (SUNDERSTONE_PDFS): made ones are all alike.
        let real = Keeps.path("SUNDERSTONE_PDFS").map { d in ((try? FileManager.default.contentsOfDirectory(atPath: d)) ?? []).filter { $0.hasSuffix(".pdf") }.sorted().map { URL(filePath: d).appending(path: $0) } } ?? []
        for n in 1..<60 { try? FileManager.default.copyItem(at: n < real.count ? real[n] : first.appending(path: "п0.pdf"), to: first.appending(path: "п\(n).pdf")) }
        for n in 0..<20 {
            put("\(dir)/много/т\(n).csv", (1...100).map { "\($0),\($0 * n)\n" }.joined())
            put("\(dir)/много/к\(n).py", (1...100).map { "x\($0) = \($0)\n" }.joined())
        }
        put("\(dir)/Много файлов.md", (0..<60).map { n in "Абзац \(n).\n\n![[п\(n).pdf]]\n\n" + (n % 3 == 0 ? "![[т\(n / 3).csv]]\n\n![[к\(n / 3).py]]\n\n" : "") }.joined())
        store.send(.activated)
        await until(12) { self.store.core.resolveFile(target: "к19.py") != nil && self.store.core.notePath("Много файлов") != nil }
        await rest(500)
        let stalls = Stalls()
        var opening: [Double] = [], steps: [Double] = [], waking: [Double] = []
        for _ in 0..<3 {
            _ = stalls.take()
            _ = await open("\(dir)/Много файлов.md")
            await rest(30)
            opening.append(stalls.take())
            await until { self.editor.document.blocks.indices.allSatisfy { self.editor.isMeasured($0) } }
            _ = await open("\(dir)/Все файлы.md")
            await rest(300)
        }
        number("a note with 100 files, the main thread", opening)
        check("a note with 100 files opens at once", opening.max()! < (Kit.phone ? 120 : 60), "\(opening)")
        _ = await open("\(dir)/Много файлов.md")
        await rest(400)
        let last = editor.contentSize.height - editor.bounds.height
        for n in 0..<240 {
            let start = CACurrentMediaTime()
            editor.setContentOffset(CGPoint(x: 0, y: min(last, CGFloat(n) * 130)), animated: false)
            editor.layoutIfNeeded()
            CATransaction.flush()
            steps.append((CACurrentMediaTime() - start) * 1000)
            await rest(4)
        }
        number("a step of scrolling over files", steps)
        let late = steps.filter { $0 > 8.3 }.count
        check("scrolling over files keeps up", late <= (Kit.phone ? 12 : 5), "\(late) of \(steps.count) steps over 8 ms, the longest \(steps.max()!)")
        await rest(500)
        for n in 0..<8 {
            editor.setContentOffset(CGPoint(x: 0, y: CGFloat(n * 2 + 1) * 1500), animated: false)
            _ = stalls.take()
            await rest(450)
            waking.append(stalls.take())
        }
        number("waking a PDF, the main thread", waking)
        check("a PDF wakes without a hitch", waking.max()! < (Kit.phone ? 100 : 50), "\(waking)")
        stalls.stop()
        _ = await open("проверка/Вторая.md")
    }
}
