// Runs that test the app from the inside, for the scripts: SUNDERSTONE_REPORT
// drives the bare editor over a folder of notes, SUNDERSTONE_APP_REPORT the
// whole app over a copy of a folder.

import SunderstoneBlockEditor
import SunderstoneBlocks
import SunderstoneShare
import UIKit

final class EditorReport: UIViewController {
    private let editor = BlockEditorView(style: UIDevice.current.userInterfaceIdiom == .phone ? .phone : EditorStyle())
    private let notes = NotesFolder(Keeps.path("SUNDERSTONE_NOTES") ?? "/")

    override func viewDidLoad() {
        super.viewDidLoad()
        editor.frame = view.bounds
        editor.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        editor.noteNames = { [notes] in notes.names($0) }
        view.addSubview(editor)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard let path = Keeps.path("SUNDERSTONE_REPORT") else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            let data = await EditorScenario(editor).run(notes.all) { [notes] u in notes.images(for: u) }
            try? data.write(to: URL(filePath: path), options: .atomic)
            exit(0)
        }
    }
}

/// A folder read by the test itself, without the core.
final class NotesFolder {
    private let files: [String: URL]
    let all: [URL]

    init(_ path: String) {
        var files: [String: URL] = [:], notes: [URL] = []
        for case let u as URL in FileManager.default.enumerator(at: URL(filePath: path), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])! {
            files[u.lastPathComponent.lowercased().precomposedStringWithCanonicalMapping] = u
            if u.pathExtension == "md" { notes.append(u) }
        }
        self.files = files
        all = notes.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    func names(_ query: String) -> [String] { all.map { $0.deletingPathExtension().lastPathComponent }.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) } }

    func images(for note: URL) -> ImageStore {
        let files = files
        return ImageStore { target in files[((target.removingPercentEncoding ?? target) as NSString).lastPathComponent.lowercased().precomposedStringWithCanonicalMapping] }
    }
}

/// Uses the whole app as a person would, on a copy of a folder: every step
/// goes through the same commands as the menu, and is checked on the disk.
@MainActor final class AppScenario {
    private let path: String
    var lines: [String] = []
    private var failed = 0
    var store: Store { Store.shared }
    var main: MainViewController { Commands.main! }
    var editor: BlockEditorView { main.note.editor }
    var root: URL { URL(filePath: store.root!) }

    init(_ path: String) { self.path = path }

    func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        if !ok { failed += 1 }
        lines.append((ok ? "ok   " : "FAIL ") + name + (ok ? "" : "  — " + detail()))
        write()
    }

    func number(_ name: String, _ v: [Double], _ unit: String = "ms") {
        let s = v.sorted()
        guard !s.isEmpty else { return }
        lines.append(String(format: "     %@: median %.1f, max %.1f %@ (%d)", name, s[s.count / 2], s.last!, unit, s.count))
        write()
    }

    func write() { try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8) }

    /// Waits for something to come true, at most this long.
    @discardableResult
    func until(_ seconds: Double = 4, _ c: () -> Bool) async -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            if c() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return c()
    }

    func rest(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
    func url(_ p: String) -> URL { root.appending(path: p) }
    func read(_ p: String) -> String? { try? String(contentsOf: url(p), encoding: .utf8) }
    func has(_ p: String) -> Bool { FileManager.default.fileExists(atPath: url(p).path(percentEncoded: false)) }
    func put(_ p: String, _ s: String) {
        try? FileManager.default.createDirectory(at: url(p).deletingLastPathComponent(), withIntermediateDirectories: true)
        #if targetEnvironment(macCatalyst)
            try? s.write(to: url(p), atomically: true, encoding: .utf8)
        #else
            // As iCloud Drive and the Files app write.
            NSFileCoordinator().coordinate(writingItemAt: url(p), options: .forReplacing, error: nil) { try? s.write(to: $0, atomically: true, encoding: .utf8) }
        #endif
    }
    func open(_ p: String, newTab: Bool = false) async -> Bool {
        store.open(p, newTab: newTab)
        let open = await until { self.main.note.shown?.path == p }
        // A phone shows one screen of three.
        if Kit.phone, !main.isShowingNote {
            main.showNote()
            await until { self.main.note.view.window != nil && self.main.note.transitionCoordinator == nil }
        }
        return open
    }

    /// `block`: from the first one under the name.
    func caret(_ block: Int, _ at: Int = 0) { editor.go(to: .text(editor.document.blocks[editor.document.bodyStart + block].id, at..<at)) }

    func type(_ s: String) {
        for c in s {
            guard let f = main.view.window?.firstKeyInput else { return }
            f.insertText(String(c))
        }
    }

    /// ⌫ as the system sends it: to a key command first, if there is one.
    func backspace() {
        guard let f = main.view.window?.firstKeyInput else { return }
        if let k = f.keyCommands?.last(where: { $0.input == UIKeyCommand.inputDelete && $0.modifierFlags.isEmpty }) { _ = f.perform(k.action, with: k) } else { f.deleteBackward() }
    }

    func run() async {
        await until(20) { self.store.snapshot.ready && self.store.root != nil }
        if let only = ProcessInfo.processInfo.environment["SUNDERSTONE_ONLY"] {
            await until { self.store.core.notePath("Вторая") != nil }
            if only == "files" { await embeddedFiles() }
            if only == "code" { await code(); await deleting() }
            if only == "folding" { await code(); await folding() }
            if only == "motion" { await motion() }
            if only == "modes" { await modes() }
            if only == "sizes" { await linkedSizes() }
            if only == "locks" { await locks() }
            return done()
        }
        lines.append(String(format: "     from start to the folder: %.0f ms", (CACurrentMediaTime() - AppDelegate.started) * 1000))
        await until { self.main.note.shown != nil }
        lines.append(String(format: "     from start to the note: %.0f ms", (CACurrentMediaTime() - AppDelegate.started) * 1000))
        await until(20) { self.store.core.searchNotes(query: "уникальноеслово", folder: nil, fullText: true, limit: 1).isEmpty && self.store.core.tags().count > 3 }
        lines.append(String(format: "     from start to the index: %.0f ms", (CACurrentMediaTime() - AppDelegate.started) * 1000))
        // What the steps need.
        put("проверка/Первая.md", "# Первая\n\nТекст первой. Ссылка на [[Вторая]] и на [[Вторая|неё же]].\n\n" + (1...80).map { ($0 == 40 ? "## Середина\n\n" : "") + "Абзац номер \($0) с несколькими словами." }.joined(separator: "\n\n") + "\n")
        put("проверка/Вторая.md", "---\ntags: [одно]\n---\n\n## Начало\n\nВторая заметка, уникальноеслово здесь.\n\n## Конец\n\nВсё.\n")
        store.send(.activated)
        check("notes written by another program are seen", await until { self.store.core.notesIn(folder: "проверка", nested: false, order: .name).count == 2 })
        put("проверка/Заказ.md", "Заказ #123-4567890-1234567 и #нетег.\n")
        store.send(.activated)
        // The whole folder is being read at this time.
        let start = CACurrentMediaTime()
        await until(20) { self.store.core.noteStart(path: "проверка/Заказ.md", limit: 9) != nil && self.store.core.tags().contains { $0.name == "одно" } }
        let tags = store.core.tags().map(\.name)
        check("tags are read in the properties, not in the text", tags.contains("одно") && !tags.contains { $0 == "нетег" || $0.hasPrefix("123-") }, String(format: "%.1f s, %d tags, %@ %@", CACurrentMediaTime() - start, tags.count, "\(tags.contains("одно"))", store.core.noteStart(path: "проверка/Заказ.md", limit: 9) ?? "not read"))
        try? FileManager.default.removeItem(at: url("проверка/Заказ.md"))
        store.send(.activated)
        await until { self.store.core.notesIn(folder: "проверка", nested: false, order: .name).count == 2 }
        await opening()
        await writing()
        await modes()
        await code()
        await deleting()
        await naming()
        await locks()
        await outside()
        await files()
        await sharing()
        await places()
        await folding()
        await motion()
        await looking()
        await bases()
        await embeddedFiles()
        await looks()
        await linkedSizes()
        await languages()
        await leaving()
        done()
    }

    private func done() {
        lines.append(failed == 0 ? "ALL OK" : "\(failed) FAILED")
        write()
        exit(0)
    }

    /// The app quits while a name and a text are being written.
    private func leaving() async {
        for (n, t) in [("Уход", "Текст."), ("Память", "Ссылка на [[Уход]].\n")] { put("проверка/уход/\(n).md", t) }
        store.send(.activated)
        await until { self.store.core.backlinks(path: "проверка/уход/Уход.md").count == 1 }
        guard await open("проверка/уход/Уход.md") else { return check("a note to leave", false) }
        await rest(Kit.phone ? 700 : 50)
        caret(0, 6)
        type(" Дописано.")
        Commands.run("file.rename")
        await rest(50)
        type("Ушёл")
        store.quit()
        check("quitting keeps the name being written", has("проверка/уход/Ушёл.md") && !has("проверка/уход/Уход.md"))
        check("and the text", read("проверка/уход/Ушёл.md") == "Текст. Дописано.", read("проверка/уход/Ушёл.md") ?? read("проверка/уход/Уход.md") ?? "none")
        check("and the links", read("проверка/уход/Память.md") == "Ссылка на [[Ушёл]].\n", read("проверка/уход/Память.md") ?? "none")
    }

    /// A base: found, shown, followed as notes change, and left again.
    private func bases() async {
        for (n, t) in [("Раз", 1), ("Два", 5), ("Три", 9)] { put("проверка/база/\(n).md", "---\nсчёт: \(t)\nготово: \(t > 4)\n---\nтекст\n") }
        put("проверка/Проба.base", "filters:\n  and:\n    - file.inFolder(\"проверка/база\")\nviews:\n  - type: table\n    name: Все\n    order:\n      - file.name\n      - note.счёт\n      - готово\n    sort:\n      - property: note.счёт\n        direction: DESC\n  - type: cards\n    name: Готовые\n    filters: note.готово == true\n    order:\n      - file.name\n      - счёт\n")
        store.send(.activated)
        check("a base is found", await until(12) { self.store.bases.contains("проверка/Проба.base") && self.store.core.notesIn(folder: "проверка/база", nested: false, order: .name).count == 3 })
        store.prefs.local.source = .folder("проверка")
        store.tell(.list)
        check("a base is in the list", main.list.rows.contains { $0.path == "проверка/Проба.base" })
        guard await open("проверка/Вторая.md") || true else { return }
        let before = store.window?.note?.path
        let start = CACurrentMediaTime()
        store.openFile("проверка/Проба.base")
        guard let view = main.shownBase else { return check("a base opens", false) }
        func names() -> [String] { view.answer?.groups.flatMap(\.rows).map(\.name) ?? [] }
        check("a base shows its notes", await until { names() == ["Три", "Два", "Раз"] }, "\(names())")
        lines.append(String(format: "     a base from the click: %.0f ms", (CACurrentMediaTime() - start) * 1000))
        if !Kit.phone {
            main.focus(.note)
            check("no keys for the note under a base", view.isFocused && !editor.isActive)
        }
        view.choose(named: "Готовые")
        check("another view of it", await until { names() == ["Два", "Три"] }, "\(names())")
        put("проверка/база/Раз.md", "---\nсчёт: 2\nготово: true\n---\nтекст\n")
        store.send(.activated)
        check("a base follows its notes", await until(12) { names().count == 3 }, "\(names())")
        view.onOpen("проверка/база/Раз.md", false)
        check("a note opens from a base", await until { self.main.note.shown?.path == "проверка/база/Раз.md" && self.store.file == nil })
        if Kit.phone {
            await until { self.main.isShowingNote }
            await rest(700)
            let stack = main.screens
            main.back()
            check("back to the base", await until { self.main.shownBase != nil }, "\(stack) \(main.screens)")
            await rest(500)
            main.showList()
            await rest(500)
        } else {
            Commands.run("go.back")
            check("back to the base", store.file == "проверка/Проба.base" && !main.note.base.isHidden)
            Commands.run("go.back")
            check("back past the base", await until { self.store.file == nil && self.main.note.shown?.path == before && self.main.note.base.isHidden }, "\(before ?? "") | \(store.file ?? "") | \(main.note.shown?.path ?? "")")
        }
        // The user's own, if the copy has them.
        var times: [Double] = []
        for b in store.bases where !b.hasPrefix("проверка") {
            let start = CACurrentMediaTime()
            store.openFile(b)
            guard let v = main.shownBase else { continue }
            let ok = await until(6) { v.path == b && v.answer != nil }
            check("base " + b, ok && v.answer?.error == nil, v.answer?.error ?? "nothing")
            for name in v.answer?.base.views.map(\.name) ?? [] {
                v.choose(named: name)
                await until { v.answer.map { $0.base.views[$0.view].name == name } ?? false }
                main.view.layoutIfNeeded()
            }
            times.append((CACurrentMediaTime() - start) * 1000 / Double(max(1, v.answer?.base.views.count ?? 1)))
            if Kit.phone {
                main.showList()
                await rest(500)
            }
        }
        number("a view of the user's bases", times)
        store.closeFile()
        check("a base changes no file", read("проверка/Проба.base")?.hasPrefix("filters:") == true)
    }

    private func opening() async {
        var times: [Double] = [], whole: [Double] = []
        let all = store.core.notesIn(folder: "", nested: true, order: .name).map(\.path).filter { !$0.hasPrefix("проверка") }
        var seen = 0
        for p in stride(from: 0, to: all.count, by: max(1, all.count / 60)).map({ all[$0] }) {
            let start = CACurrentMediaTime()
            guard await open(p) else { continue }
            main.view.layoutIfNeeded()
            whole.append((CACurrentMediaTime() - start) * 1000)
            times.append(main.note.openTime * 1000)
            seen += 1
            await rest(12)
        }
        check("notes open", seen >= 50, "\(seen)")
        number("opening, in the editor", times)
        number("opening, from the click", whole)
        // Folders in the list.
        var lists: [Double] = []
        for f in store.tree {
            let start = CACurrentMediaTime()
            store.prefs.local.source = .folder(f.path)
            store.tell(.list)
            main.view.layoutIfNeeded()
            lists.append((CACurrentMediaTime() - start) * 1000)
        }
        number("another folder in the list", lists)
        store.prefs.local.source = .folder("")
        store.tell(.list)
    }

    /// Tab in code is a tab.
    private func code() async {
        put("проверка/код/Код.md", "Строка.\n\n```\nодин\n```\n")
        store.send(.activated)
        await until { self.store.core.notesIn(folder: "проверка/код", nested: false, order: .name).count == 1 }
        guard await open("проверка/код/Код.md") else { return check("a note with code", false) }
        caret(1, 4)
        type("\tдва\n\tтри")
        check("Tab and Return in code", editor.document.text == "Строка.\n\n```\nодин\tдва\n\tтри\n```\n", editor.document.text)

        // A clipboard of its own: the user's stays as it is.
        let board = UIPasteboard.withUniqueName(), code = "один\tдва\n\tтри", fenced = "```\nодин\tдва\n\tтри\n```", first = editor.document.bodyStart
        editor.clipboard = board
        defer {
            editor.clipboard = .general
            UIPasteboard.remove(withName: board.name)
        }
        func pick(_ i: Int, to j: Int? = nil) { editor.go(to: .blocks(anchor: editor.document.blocks[i].id, head: editor.document.blocks[j ?? i].id)) }
        var text: String { editor.document.text }
        pick(first + 1)
        check("a picked block can be copied", editor.canPerformAction(#selector(UIResponder.copy(_:)), withSender: nil))
        editor.copy(nil)
        check("copied code has no fence", board.string == code, board.string ?? "none")
        editor.paste(nil)
        check("pasted after a block it's code again", text == "Строка.\n\n\(fenced)\n\n\(fenced)\n", text)
        pick(first + 2)
        board.string = ""
        editor.cut(nil)
        check("cut code has none either", board.string == code && text == "Строка.\n\n\(fenced)\n", "\(board.string ?? "none") \(text)")
        caret(1)
        main.view.window?.firstKeyInput?.paste(nil)
        check("in code it's pasted as text", text == "Строка.\n\n```\n\(code)\(code)\n```\n", text)
        caret(0, 7)
        main.view.window?.firstKeyInput?.paste(nil)
        check("after a paragraph it's a block", text == "Строка.\n\n\(fenced)\n\n```\n\(code)\(code)\n```\n", text)
        pick(first, to: first + 1)
        editor.copy(nil)
        check("code among other blocks keeps its fence", board.string == "Строка.\n\n\(fenced)", board.string ?? "none")
    }

    /// ⌫ at the very end of a text takes its last letter, whatever is below.
    private func deleting() async {
        let path = "проверка/удаление/Удаление.md", whole = "Первый.\n\nВторой.\n\n```\nодин\n\n```\n\n| Раз | Два |\n| --- | --- |\n| три | пять |\n\nТретий.\n"
        put(path, whole)
        store.send(.activated)
        await until { self.store.core.notesIn(folder: "проверка/удаление", nested: false, order: .name).count == 1 }
        guard await open(path) else { return check("a note to delete in", false) }
        func deletes(_ name: String, _ from: String, _ to: String) {
            backspace()
            check(name, editor.document.text == whole.replacingOccurrences(of: from, with: to) && editor.title == "Удаление", editor.document.text.debugDescription)
            while editor.can(.undo) { editor.run(.undo) }
        }
        caret(0, 7)
        deletes("⌫ before another paragraph", "Первый.", "Первый")
        caret(1, 7)
        deletes("⌫ before code", "Второй.", "Второй")
        caret(2, 5)
        deletes("⌫ on the last line of code, an empty one", "один\n\n", "один\n")
        caret(4, 7)
        deletes("⌫ at the end of the note", "Третий.", "Третий")
        let table = editor.document.blocks[editor.document.bodyStart + 3].id
        editor.go(to: .cell(table, CellIndex(1, 1), 4..<4))
        deletes("⌫ in a cell", "пять", "пят")
        editor.go(to: .text(editor.document.blocks[0].id, 8..<8))
        backspace()
        check("⌫ in the name", editor.title == "Удалени" && editor.document.text == whole, editor.title)
        while editor.can(.undo) { editor.run(.undo) }
        check("and undo", editor.title == "Удаление" && editor.document.text == whole, editor.title)
        editor.rest()
    }

    private func writing() async {
        check("open", await open("проверка/Первая.md"))
        editor.focus()
        check("without a caret, focus scrolls nothing", editor.contentOffset.y <= 0 && editor.position.block == 0, "\(editor.contentOffset.y) \(editor.position)")
        caret(1)
        check("the caret goes to the text", editor.isActive)
        var keys: [Double] = []
        for c in "Набрано " {
            let start = CACurrentMediaTime()
            type(String(c))
            keys.append((CACurrentMediaTime() - start) * 1000)
            await rest(16)
        }
        number("a key", keys)
        check("typed text is in the note", editor.document.text.contains("Набрано"), String(editor.document.text.prefix(120)))
        check("and on the disk soon", await until { self.read("проверка/Первая.md")?.contains("Набрано") == true })
        check("nothing else changed in the file", read("проверка/Первая.md")?.replacingOccurrences(of: "Набрано ", with: "").hasPrefix("# Первая\n\nТекст первой. Ссылка на [[Вторая]] и на [[Вторая|неё же]].\n\nАбзац номер 1") == true, String(read("проверка/Первая.md")?.prefix(200) ?? "none"))
        // Leaving at once loses nothing.
        type("Сразу ")
        store.open("проверка/Вторая.md")
        check("leaving saves", await until { self.read("проверка/Первая.md")?.contains("Сразу") == true })
        await until { self.main.note.shown?.path == "проверка/Вторая.md" }
        Commands.run("go.back")
        check("back", await until { self.main.note.shown?.path == "проверка/Первая.md" })
        check("the caret is where it was", editor.position.block == 1, "\(editor.position)")
        editor.run(.undo)
        check("undo still works after coming back", !editor.document.text.contains("Сразу"), String(editor.document.text.prefix(160)))
        Commands.run("go.forward")
        check("forward", await until { self.main.note.shown?.path == "проверка/Вторая.md" })
    }

    /// The name is the first block of the text, and the file follows it.
    private func naming() async {
        for (n, t) in [("Имя", "Текст.\n\nЕщё.\n"), ("Занято", "---\ntags: [два]\n---\nСсылка на [[Имя]].\n")] { put("проверка/имена/\(n).md", t) }
        store.send(.activated)
        await until { self.store.core.backlinks(path: "проверка/имена/Имя.md").count == 1 }
        func at(_ name: String) -> String { "проверка/имена/\(name).md" }
        func shown(_ name: String) async -> Bool { await until { self.main.note.shown?.path == at(name) && self.editor.title == name && self.has(at(name)) } }
        guard await open(at("Имя")) else { return check("a note to rename", false) }
        await rest(Kit.phone ? 700 : 50)
        check("the name is the first block", editor.document.blocks[0].type == .title && editor.title == "Имя" && editor.showsTitle)
        Commands.run("file.rename")
        await rest(50)
        check("renaming puts the caret there", main.note.isNaming && editor.place == .text(editor.document.blocks[0].id, 0..<3), "\(String(describing: editor.place))")
        type("Новое имя")
        await rest(700)
        check("nothing is renamed while it's written", has(at("Имя")) && !has(at("Новое имя")))
        type("\n")
        check("Return leaves for the text", !main.note.isNaming && editor.isActive && editor.document.blocks.count == 4, "\(editor.document.blocks.count) \(String(describing: editor.place))")
        check("and the file is renamed", await shown("Новое имя") && !has(at("Имя")), main.note.shown?.path ?? "none")
        check("links follow", await until(6) { self.read(at("Занято"))?.contains("[[Новое имя]]") == true }, read(at("Занято")) ?? "none")
        editor.run(.undo)
        editor.run(.undo)
        check("undo brings the old name", editor.title != "Новое имя", editor.title)
        while editor.title != "Имя", editor.can(.undo) { editor.run(.undo) }
        caret(0)
        check("for the file, too", await shown("Имя"))
        // Names a file can't have.
        editor.editTitle()
        type("Занято")
        caret(0)
        check("a name that is taken isn't given", await until { self.editor.title == "Имя" } && has(at("Имя")) && read(at("Занято"))?.contains("tags") == true, editor.title)
        editor.editTitle()
        type(" ")
        caret(0)
        check("nor is an empty one", await until { self.editor.title == "Имя" }, editor.title)
        editor.editTitle()
        type("Имя: а/б")
        caret(1, 2)
        check("what a file's name can't have is written another way", await shown("Имя- а-б"), "\(editor.title) \(main.note.shown?.path ?? "")")
        check("the caret stays in the text", editor.place == .text(editor.document.blocks[editor.document.bodyStart + 1].id, 2..<2), "\(String(describing: editor.place))")
        check("the text is as it was", read(at("Имя- а-б")) == "Текст.\n\nЕщё.\n", read(at("Имя- а-б")) ?? "none")
        // Another note comes while the name is being written.
        editor.editTitle()
        type("Имя")
        store.open(at("Занято"))
        check("another note opens", await shown("Занято"))
        check("the first one gets its name", await until { self.has(at("Имя")) && !self.has(at("Имя- а-б")) })
        _ = await open(at("Имя"))
        check("and comes back with its undo", editor.title == "Имя" && editor.can(.undo))
        // Renamed by somebody else.
        Commands.rename(at("Имя"), to: "Чужое")
        check("a rename from outside is seen", await shown("Чужое"))
        // The properties are over the text only when asked for.
        _ = await open(at("Занято"))
        // The link in it follows that rename, a little later.
        check("the link follows it into the open note", await until(6) { self.read(at("Занято"))?.contains("[[Чужое]]") == true && self.editor.document.text == self.read(at("Занято")) }, read(at("Занято")) ?? "none")
        let text = read(at("Занято"))
        check("no properties in the text", !editor.document.blocks.contains { $0.type == .frontmatter } && editor.properties.count == 1)
        store.prefs.showsProperties = true
        store.tell(.settings)
        check("properties in the text", editor.document.blocks[1].type == .frontmatter && editor.document.text == text)
        store.prefs.showsProperties = false
        store.tell(.settings)
        check("and gone again", editor.document.blocks.count == 2 && editor.document.text == text && editor.properties.count == 1)
        await rest(700)
        check("the file isn't touched", read(at("Занято")) == text, read(at("Занято")) ?? "none")
    }

    private func outside() async {
        _ = await open("проверка/Первая.md")
        await rest(900)
        editor.setContentOffset(CGPoint(x: 0, y: 900), animated: false)
        let y = editor.contentOffset.y, before = read("проверка/Первая.md")!
        put("проверка/Первая.md", before.replacingOccurrences(of: "номер 80 ", with: "номер 80, исправленный снаружи, "))
        check("an outside change comes into the open note", await until(6) { self.editor.document.text.contains("исправленный снаружи") })
        check("and nothing scrolls", abs(editor.contentOffset.y - y) < 0.5, "\(y) → \(editor.contentOffset.y)")
        // Both sides, in different places.
        caret(0)
        type("X")
        put("проверка/Первая.md", read("проверка/Первая.md")!.replacingOccurrences(of: "номер 79 ", with: "номер 79 тоже "))
        check("both changes are kept", await until(8) { let t = self.read("проверка/Первая.md") ?? ""; return t.contains("номер 79 тоже") && t.contains("X") && self.editor.document.text.contains("номер 79 тоже") }, String(read("проверка/Первая.md")?.prefix(80) ?? ""))
        await rest(800)
        // The same place on both sides.
        let base = read("проверка/Первая.md")!
        caret(1)
        type("Моё ")
        put("проверка/Первая.md", base.replacingOccurrences(of: "Текст первой", with: "Чужой текст"))
        await rest(2500)
        let mine = read("проверка/Первая.md") ?? "", others = (try? FileManager.default.contentsOfDirectory(atPath: url("проверка").path(percentEncoded: false))) ?? []
        check("a conflict loses neither", mine.contains("Моё") && (mine.contains("Чужой") || others.contains { $0 != "Первая.md" && (self.read("проверка/" + $0)?.contains("Чужой") ?? false) }), "\(others) \(mine.prefix(120))")
        lines.append("     conflict: \(others.sorted()) banner: \(store.note?.banner.map { Strings.banner($0.message) } ?? "none")")
        // A note that is deleted while it's open.
        put("проверка/Уйдёт.md", "Скоро удалят.\n")
        store.send(.activated)
        await until { self.store.core.resolveNote(target: "Уйдёт") != nil }
        _ = await open("проверка/Уйдёт.md")
        try? FileManager.default.removeItem(at: url("проверка/Уйдёт.md"))
        check("a deleted note goes from the list", await until(6) { !self.store.core.notesIn(folder: "проверка", nested: false, order: .name).contains { $0.name == "Уйдёт" } })
    }

    private func files() async {
        store.prefs.local.source = .folder("проверка")
        store.tell(.list)
        Commands.run("file.new-note")
        check("a new note in the picked folder", await until { self.main.note.shown?.path == "проверка/Без названия.md" }, main.note.shown?.path ?? "none")
        await rest(Kit.phone ? 1200 : 150)
        check("its name is being written", main.note.isNaming && editor.place == .text(editor.document.blocks[0].id, 0..<12), "\(String(describing: editor.place))")
        type("Третья\n")
        check("named", await until { self.main.note.shown?.path == "проверка/Третья.md" }, main.note.shown?.path ?? "none")
        await rest(100)
        check("then the caret is in the text", editor.isActive)
        type("Привет, см. [[Вторая]]")
        check("written", await until { self.read("проверка/Третья.md")?.contains("Привет") == true }, read("проверка/Третья.md") ?? "none")
        // A rename fixes the links.
        await until { self.store.core.backlinks(path: "проверка/Вторая.md").count >= 2 }
        // The caret comes back with the note, the keyboard stays where it is.
        let was = main.note.shown?.path ?? ""
        if Kit.phone {
            main.showList()
            await rest(700)
        }
        _ = await open("проверка/Вторая.md")
        if !Kit.phone { main.list.focus() }
        _ = await open("проверка/Первая.md")
        if Kit.phone {
            main.showNote()
            await rest(900)
        }
        check("a note opened from the list doesn't take the keyboard", !editor.isActive && editor.position.block != nil && (Kit.phone || main.list.isFocused), "\(editor.isActive) \(editor.position)")
        _ = await open(was)
        Commands.rename("проверка/Вторая.md", to: "Новая вторая")
        check("renamed", await until { self.has("проверка/Новая вторая.md") && !self.has("проверка/Вторая.md") })
        check("links follow, also in the open note", await until(6) { self.read("проверка/Первая.md")?.contains("[[Новая вторая]]") == true && self.read("проверка/Первая.md")?.contains("[[Новая вторая|неё же]]") == true && self.editor.document.text.contains("[[Новая вторая]]") }, (read("проверка/Первая.md")?.prefix(200).description ?? "") + " | " + editor.document.text)
        // Folders.
        store.files(.newFolder(folder: "проверка"))
        check("a new folder", await until { self.has("проверка/Новая папка") && Folder.find("проверка/Новая папка", in: self.store.tree) != nil })
        store.files(.rename(path: "проверка/Новая папка", name: "Внутри"))
        check("renamed folder", await until { self.has("проверка/Внутри") })
        Commands.move("проверка/Третья.md", into: "проверка/Внутри")
        check("moved, and still open", await until { self.has("проверка/Внутри/Третья.md") && !self.has("проверка/Третья.md") && self.main.note.shown?.path == "проверка/Внутри/Третья.md" }, main.note.shown?.path ?? "none")
        Commands.duplicate("проверка/Внутри/Третья.md")
        check("a copy opens", await until(6) { self.main.note.shown?.path == "проверка/Внутри/Третья копия.md" }, main.note.shown?.path ?? "none")
        check("the copy has the text", read("проверка/Внутри/Третья копия.md") == read("проверка/Внутри/Третья.md"))
        // Bin: the file must be there, and is taken out of it again.
        let odd = "sunderstone-проверка-\(Int(Date().timeIntervalSince1970))"
        put("проверка/\(odd).md", "В корзину\n")
        store.send(.activated)
        await until { self.store.core.resolveNote(target: odd) != nil }
        _ = await open("проверка/\(odd).md")
        Commands.trash("проверка/\(odd).md")
        check("to the bin", await until { !self.has("проверка/\(odd).md") })
        check("the note closes with it", await until { self.main.note.shown?.path != "проверка/\(odd).md" })
        #if targetEnvironment(macCatalyst)
            let bin = URL(filePath: "/Users/" + NSUserName()).appending(path: ".Trash/\(odd).md")
            check("it's in the bin", FileManager.default.fileExists(atPath: bin.path(percentEncoded: false)))
            try? FileManager.default.removeItem(at: bin)
        #endif
        // The disk has what the tree has.
        put("проверка/a.png", "")
        // The next note comes a moment after this one is gone.
        lines.append("     after the bin: \(main.note.shown?.path ?? "no note")")
        check("another note comes in its place", await until { self.main.note.shown != nil && self.main.note.shown?.id == self.store.note?.id })
        let n = editor.document.blocks.count
        editor.focus()
        editor.onAttach([.image(UIImage(systemName: "star")!.pngData()!, ext: "png")])
        check("a pasted picture is a file and a link to it", await until(6) { self.editor.document.blocks.count > n && self.editor.document.text.contains("![") }, String(editor.document.text.suffix(80)) + " \(main.note.shown?.path ?? "none") \(store.note?.attached.count ?? -1)")
        // Two at once: one block with both, side by side.
        editor.onAttach(["sun.max", "moon"].map { .image(UIImage(systemName: $0)!.pngData()!, ext: "png") })
        func pair() -> Int? { editor.document.blocks.firstIndex { if case .gallery(let all) = $0.type { all.count == 2 } else { false } } }
        check("two pictures put in at once are one block", await until(6) { pair() != nil }, String(editor.document.text.suffix(120)))
        if let i = pair() {
            check("both are drawn", await until(6) { self.editor.pictures(i).count == 2 }, "\(editor.pictures(i))")
            let p = editor.pictures(i), block = editor.rectOfBlock(i)
            check("side by side, inside it", p.count == 2 && p[0].minY == p[1].minY && p[0].maxX < p[1].minX && p.allSatisfy { CGRect(origin: .zero, size: block.size).contains($0) }, "\(p) in \(block)")
        }
    }

    /// What other apps give: opened files, and what the share extension
    /// left in the box.
    private func sharing() async {
        let away = URL.temporaryDirectory.appending(path: "sunderstone-share-\(UUID().uuidString)")
        func file(_ name: String, _ text: String) -> URL {
            let u = away.appending(path: name)
            try? FileManager.default.createDirectory(at: away, withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: u)
            return u
        }
        func listed(_ path: String) -> Bool { main.list.rows.contains { $0.path == path } }
        store.prefs.local.source = .folder("проверка")
        store.tell(.list)
        store.incoming.open([file("Присланная.markdown", "# Привет\n\nИз другой программы.\n")])
        check("a shared note opens", await until(6) { self.main.note.shown?.path == "проверка/Присланная.md" && (!Kit.phone || self.main.isShowingNote) }, main.note.shown?.path ?? "none")
        check("as it was", read("проверка/Присланная.md") == "# Привет\n\nИз другой программы.\n", read("проверка/Присланная.md") ?? "none")
        check("the one given stays", FileManager.default.fileExists(atPath: away.appending(path: "Присланная.markdown").path(percentEncoded: false)))
        await rest(Kit.phone ? 700 : 50)
        store.incoming.open([url("проверка/Первая.md")])
        check("a note of the folder opens where it is", await until(6) { self.main.note.shown?.path == "проверка/Первая.md" } && !has("проверка/Первая 1.md"), main.note.shown?.path ?? "none")
        await rest(Kit.phone ? 700 : 50)
        // From the extension, twice: the first one waits for the second.
        guard let box = Incoming.box, var first = try? box.pack(), var second = try? box.pack() else { return check("a box to share through", false) }
        try? first.add(file: file("Смета.pdf", "%PDF-1.4"))
        try? second.add(data: Data("просто текст".utf8), named: "Список.txt")
        second.add(.link(URL(string: "https://example.com/a")!, title: "Пример | Сайт"))
        try? box.send(first)
        try? box.send(second)
        store.comeBack()
        check("shared files are in the folder", await until(6) { self.has("проверка/Смета.pdf") && self.read("проверка/Список.txt") == "просто текст" })
        check("a link is a note", await until(6) { self.main.note.shown?.path == "проверка/Пример - Сайт.md" } && read("проверка/Пример - Сайт.md") == "[Пример | Сайт](https://example.com/a)\n", (main.note.shown?.path ?? "none") + " " + (read("проверка/Пример - Сайт.md") ?? "none"))
        check("the box is empty", await until { box.waiting().isEmpty })
        check("files are in the list", await until(6) { listed("проверка/Смета.pdf") && listed("проверка/Список.txt") }, "\(store.loose.map(\.row.path))")
        check("a file says what it is", store.loose.first { $0.row.path == "проверка/Смета.pdf" }?.about.hasPrefix("PDF · 8") == true, store.loose.first { $0.row.path == "проверка/Смета.pdf" }?.about ?? "none")
        // A file in a note is seen there.
        put("проверка/Со сметой.md", "![[Смета.pdf]]\n")
        store.send(.activated)
        check("a file shown by a note isn't", await until(8) { !listed("проверка/Смета.pdf") && listed("проверка/Список.txt") })
        try? FileManager.default.removeItem(at: url("проверка/Со сметой.md"))
        store.send(.activated)
        check("and is again without it", await until(12) { listed("проверка/Смета.pdf") })
        Commands.rename("проверка/Смета.pdf", to: "Счёт")
        check("a file is renamed", await until(6) { self.has("проверка/Счёт.pdf") && !self.has("проверка/Смета.pdf") && listed("проверка/Счёт.pdf") })
        Commands.move("проверка/Счёт.pdf", into: "проверка/Внутри")
        check("and moved", await until(6) { self.has("проверка/Внутри/Счёт.pdf") && !self.has("проверка/Счёт.pdf") })
        let odd = "sunderstone-файл-\(Int(Date().timeIntervalSince1970)).pdf"
        put("проверка/" + odd, "x")
        store.send(.activated)
        await until(6) { listed("проверка/" + odd) }
        Commands.trash("проверка/" + odd)
        check("and goes to the bin", await until(6) { !self.has("проверка/" + odd) && !listed("проверка/" + odd) })
        #if targetEnvironment(macCatalyst)
            try? FileManager.default.removeItem(at: URL(filePath: "/Users/" + NSUserName()).appending(path: ".Trash/" + odd))
        #endif
        store.incoming.open([file("Отчёт.pdf", "%PDF-1.4 два")])
        check("a shared file is shown in the list", await until(6) { listed("проверка/Отчёт.pdf") && (!Kit.phone || !self.main.isShowingNote) })
        if Kit.phone { check("from its start", await until { abs(self.main.list.table.contentOffset.y + self.main.list.table.adjustedContentInset.top) < 1 }, "\(main.list.table.contentOffset.y) \(main.list.table.adjustedContentInset.top)") }
        if Kit.phone { await underBar() }
        store.incoming.open([away.appending(path: "нет такого.pdf")])
        await rest(300)
        check("what isn't there makes nothing", !has("проверка/нет такого.pdf"))
        try? FileManager.default.removeItem(at: away)
        _ = await open("проверка/Первая.md")
        await rest(Kit.phone ? 700 : 50)
    }

    /// On the iPhone the last note is opened before its screen is ever
    /// shown, when nothing is over it yet.
    private func underBar() async {
        let text = (1...80).map { "Строка \($0)" }.joined(separator: "\n\n") + "\n"
        for y in [CGFloat(0), 900] {
            var place: EditorPosition?, seen: [String] = []
            // Three starts of the app: each leaves the place for the next.
            for start in 0..<3 {
                let e = BlockEditorView(style: editor.style), screen = UIViewController()
                e.frame = main.view.bounds
                e.open(BlockDocument(text: text, title: "Имя"), images: editor.images, at: place)
                place = e.position
                screen.additionalSafeAreaInsets.top = 54
                screen.view.frame = main.view.bounds
                screen.view.alpha = 0.02
                screen.view.addSubview(e)
                main.addChild(screen)
                main.view.addSubview(screen.view)
                screen.didMove(toParent: main)
                await rest(60)
                main.view.layoutIfNeeded()
                if start == 0 { e.setContentOffset(CGPoint(x: 0, y: y - e.adjustedContentInset.top), animated: false) }
                e.layoutIfNeeded()
                seen.append("\(Int(e.contentOffset.y.rounded()))+\(Int(e.adjustedContentInset.top))")
                // Every other time the app goes before the note was shown.
                if start != 1 { place = e.position }
                screen.willMove(toParent: nil)
                screen.view.removeFromSuperview()
                screen.removeFromParent()
            }
            check("a note opened before its screen is where it was left, \(Int(y))", Set(seen).count == 1 && !seen[0].hasSuffix("+0"), seen.joined(separator: " → "))
        }
    }

    private func places() async {
        // A note reopens where it was left.
        _ = await open("проверка/Первая.md")
        editor.setContentOffset(CGPoint(x: 0, y: 1200), animated: false)
        // The same text on top; what is above may have grown meanwhile.
        let y = editor.position
        _ = await open("проверка/Новая вторая.md")
        _ = await open("проверка/Первая.md")
        main.view.layoutIfNeeded()
        check("a note reopens where it was left", editor.position.top == y.top && abs(editor.position.offset - y.offset) < 1.5, "\(y) → \(editor.position)")
        // Tabs.
        let before = store.tabs.count
        _ = await open("проверка/Новая вторая.md", newTab: true)
        check("a new tab", store.tabs.count == before + 1, "\(before) → \(store.tabs.count)")
        store.step(tab: 1)
        check("another tab", await until { self.main.note.shown?.path == "проверка/Первая.md" }, main.note.shown?.path ?? "none")
        store.step(tab: -1)
        await until { self.main.note.shown?.path == "проверка/Новая вторая.md" }
        Commands.run("file.close-tab")
        check("a tab closes", await until { self.store.tabs.count == before && self.main.note.shown?.path == "проверка/Первая.md" })
        // The panes.
        let widths = main.note.view.frame.width
        Commands.run("view.folders")
        await rest(350)
        check("folders hide", Kit.phone || main.note.view.frame.width > widths)
        Commands.run("view.folders")
        await rest(350)
        check("and come back", main.note.view.frame.width == widths)
        // Links in the text.
        _ = await open("проверка/Новая вторая.md")
        store.openLink("Первая#Середина")
        check("a link opens at its heading", await until { self.main.note.shown?.path == "проверка/Первая.md" && self.editor.currentHeading == self.editor.headings.last?.id }, "\(editor.contentOffset.y) \(main.note.shown?.path ?? "") goal \(String(describing: store.goal)) \(editor.headings.map(\.title)) \(editor.scrollLog.suffix(4))")
        store.openLink("Совсем новая")
        check("a link to nothing makes the note", await until { self.main.note.shown?.path.hasSuffix("Совсем новая.md") == true }, main.note.shown?.path ?? "none")
    }

    private func looking() async {
        await until(10) { !self.store.core.searchNotes(query: "уникальноеслово", folder: nil, fullText: true, limit: 5).isEmpty }
        var name: [Double] = [], text: [Double] = []
        for q in ["п", "пер", "прове", "daily", "xyzzy", "про гр"] {
            var t = CACurrentMediaTime()
            _ = store.core.searchNotes(query: q, folder: nil, fullText: false, limit: 40)
            name.append((CACurrentMediaTime() - t) * 1000)
            t = CACurrentMediaTime()
            _ = store.core.searchNotes(query: q, folder: nil, fullText: true, limit: 60)
            text.append((CACurrentMediaTime() - t) * 1000)
        }
        number("search by name", name)
        number("search in the text", text)
        let hit = store.core.searchNotes(query: "уникальноеслово", folder: nil, fullText: true, limit: 5)
        check("search finds the text", hit.first?.path == "проверка/Новая вторая.md", "\(hit.map(\.path))")
        if let h = hit.first {
            store.open(h.path, at: h.line.map { .line(Int($0) - 1) })
            check("and opens at the line", await until { self.main.note.shown?.path == h.path && self.store.goal == nil })
        }
        // Properties.
        editor.setProperty("оценка", .number("5"))
        check("a property is written", await until { self.read("проверка/Новая вторая.md")?.contains("оценка: 5") == true }, String(read("проверка/Новая вторая.md")?.prefix(80) ?? ""))
        check("others are as they were", read("проверка/Новая вторая.md")?.hasPrefix("---\ntags: [одно]\nоценка: 5\n---\n\n## Начало") == true, String(read("проверка/Новая вторая.md")?.prefix(80) ?? ""))
        // Finding in the note.
        _ = await open("проверка/Первая.md")
        check("finding in the note", editor.find("номер 7") >= 10, "\(editor.foundCount)")
        editor.endFind()
        // The day's note.
        Commands.run("daily.today")
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        let today = f.string(from: Date())
        check("the day's note", await until { self.main.note.shown?.path.contains(today) == true }, main.note.shown?.path ?? "none")
        check("templates know dates", Template.fill("{{title}} {{date:YYYY-MM-DD}} {{x}}", title: "a", date: Date()) == "a \(today) {{x}}")
    }

    private func looks() async {
        let old = store.style.theme
        for t in Theme.ready {
            store.themes.save(t)
            main.view.layoutIfNeeded()
            let icons = Set(main.folders.shownColors.map(\.hex)), many = store.style.color(.pink) != nil
            for (look, dark) in [("light", UIUserInterfaceStyle.light), ("dark", .dark)] {
                let traits = UITraitCollection(userInterfaceStyle: dark), c = store.style.dim.resolvedColor(with: traits).contrast(store.style.host.resolvedColor(with: traits))
                check("small text of «\(t.name)» is read in the \(look)", c >= 4.5 && c < 7, "\(c)")
                let e = store.style.error.resolvedColor(with: traits), read = e.contrast(store.style.host.resolvedColor(with: traits))
                check("an error too, and it is red", read >= 4.5 && (e.hue < 0.05 || e.hue > 0.9), "\(read) \(e.hex)")
            }
            check("the colours of «\(t.name)» keep to the theme", many == (t.name == Theme.standard.name) && (many ? icons.count > min(3, store.tree.count) : icons.isEmpty), "\(icons.count) of \(store.tree.count)")
        }
        check("the theme is in the folder", read(".sunderstone/theme.json")?.contains(Theme.ready.last!.name) == true)
        // As the files of the themes have always been.
        put(".sunderstone/theme.json", ##"{"name":"Старая","light":{"background":"#FAFAF0","text":"#111111","accent":"#0050D0","window":"#EEEEE0"},"dark":{"background":"#101010","text":"#EEEEEE","accent":"#66B3FF"}}"##)
        let day = UITraitCollection(userInterfaceStyle: .light)
        check("a theme's file has the names it had", await until(5) { self.store.style.host.resolvedColor(with: day).hex == "#FAFAF0" && self.store.style.background.resolvedColor(with: day).hex == "#EEEEE0" }, store.style.theme.name)
        let kept = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(store.style.theme)) as? [String: Any])?["light"] as? [String: String]
        check("and is written with them", kept?["background"] == "#FAFAF0" && kept?["window"] == "#EEEEE0" && kept?["host"] == nil, "\(kept ?? [:])")
        var own = old
        own.size = 19
        own.name = "Снаружи"
        put(".sunderstone/theme.json", String(data: try! JSONEncoder().encode(own), encoding: .utf8)!)
        check("a theme changed outside is taken", await until(5) { self.store.style.theme.size == 19 && self.editor.style.theme.size == 19 })
        store.themes.save(old)
        let size = editor.style.bodySize
        store.edit(.textScale(scale: 1.5))
        check("bigger text", await until { self.editor.style.bodySize > size })
        store.edit(.textScale(scale: 1))
        await until { self.editor.style.bodySize == size }
        store.edit(.theme(theme: "dark"))
        check("dark", await until { self.store.settings.theme == "dark" })
        store.edit(.theme(theme: "system"))
        await rest(300)
        var info = task_vm_info_data_t(), n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) } }
        lines.append(String(format: "     memory: %.0f MB", Double(info.phys_footprint) / 1_048_576))
    }

    /// Every language in turn, with the settings open and without.
    private func languages() async {
        let path = main.note.shown?.path
        func speaks(_ l: Language?, _ what: String, _ more: () -> Bool = { true }) async {
            let before = main
            Commands.speak(l)
            let fresh = await until(5) { self.main !== before && self.main.view.window != nil }
            check(what, fresh && Keeps.language == l && tr("Папки") == names[Language.now] && Commands.all.contains { $0.title == names[Language.now] } && more())
        }
        for l in Language.allCases + [.ru] where l != Language.now { await speaks(l, "speaks \(l.name)") { Language.now == l } }
        check("the same note", await until(5) { self.main.note.shown?.path == path }, main.note.shown?.path ?? "none")
        main.showSettings(.look)
        await until { self.main.presentedViewController != nil }
        await rest(400)
        let sheet = main.presentedViewController
        await speaks(.nl, "the settings stay open") { sheet != nil && self.main.presentedViewController === sheet }
        await rest(400)
        main.dismiss(animated: false)
        await until { self.main.presentedViewController == nil }
        let before = Set(store.core.notesIn(folder: "", nested: false, order: .name).map(\.path))
        Commands.run("file.new-note")
        check("new notes in the language too", await until(5) { self.main.note.shown?.path.contains("Naamloos") == true }, main.note.shown?.path ?? "none")
        if let made = main.note.shown?.path, !before.contains(made) { try? FileManager.default.removeItem(at: root.appending(path: made)) }
        await speaks(nil, "as the system does") { Language.now == .ru }
        await rest(400)
    }

    private let names: [Language: String] = [.en: "Folders", .ru: "Папки", .uk: "Папки", .de: "Ordner", .fr: "Dossiers", .nl: "Mappen"]
}

/// Goes through the screens and leaves a picture of each (SUNDERSTONE_SHOTS).
@MainActor final class AppTour {
    private let dir: URL
    private var n = 0
    var store: Store { Store.shared }
    var main: MainViewController { Commands.main! }

    init(_ path: String) {
        dir = URL(filePath: path)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func rest(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

    func shot(_ name: String, _ wait: Int = 450) async {
        await rest(wait)
        guard let w = main.presentedViewController?.view.window ?? main.view.window else { return }
        n += 1
        let f = UIGraphicsImageRendererFormat()
        f.scale = Kit.phone ? 1.5 : 1.25
        let i = UIGraphicsImageRenderer(bounds: w.bounds, format: f).image { _ in w.drawHierarchy(in: w.bounds, afterScreenUpdates: true) }
        try? i.pngData()?.write(to: dir.appending(path: String(format: "%02d %@.png", n, name)))
    }

    /// Notes from top to bottom, a screen at a time, and other files as they
    /// are: for blocks that hold files (SUNDERSTONE_FILES, with `|` between).
    private func files(_ list: [String]) async {
        for path in list {
            store.open(path)
            if Store.isNote(path) { main.showNote() }
            await shot((path as NSString).lastPathComponent, 1600)
            guard Store.isNote(path) else {
                if Kit.phone { main.showList(); await rest(600) }
                continue
            }
            let e = main.note.editor
            for _ in 0..<12 {
                let y = e.contentOffset.y, most = e.contentSize.height - e.bounds.height + e.adjustedContentInset.bottom
                guard y < most - 1 else { break }
                e.setContentOffset(CGPoint(x: 0, y: min(most, y + e.bounds.height * 0.75)), animated: false)
                await shot((path as NSString).lastPathComponent, 1300)
            }
            guard e.can(.all) else { continue }
            e.setContentOffset(CGPoint(x: 0, y: -e.adjustedContentInset.top), animated: false)
            for (name, c) in [("folded", FoldCommand.all), ("a level more", .less), ("open", .none)] {
                e.fold(c)
                await shot(name, 700)
            }
        }
        store.quit()
        exit(0)
    }

    func run() async {
        for _ in 0..<200 where store.root == nil { await rest(20) }
        await rest(700)
        let env = ProcessInfo.processInfo.environment
        if env["SUNDERSTONE_ONLY"] == "locks" { return await locks() }
        if let list = env["SUNDERSTONE_FILES"] { return await files(list.split(separator: "|").map(String.init)) }
        if Kit.phone { await shot("list") }
        if let p = env["SUNDERSTONE_NOTE"] {
            store.open(p)
            main.showNote()
        } else if Kit.phone {
            store.open(store.core.notesIn(folder: "", nested: true, order: .modified).first?.path ?? "")
            main.showNote()
        }
        await shot("note", 900)
        if Kit.phone {
            let e = main.note.editor, y = e.contentOffset.y
            e.setContentOffset(CGPoint(x: 0, y: y + 260), animated: false)
            await shot("name in the bar", 500)
            e.setContentOffset(CGPoint(x: 0, y: y), animated: false)
        }
        if let b = main.note.editor.document.blocks.first(where: { $0.type == .paragraph && $0.text.count > 20 }) {
            let e = main.note.editor
            e.go(to: .blocks(anchor: b.id, head: b.id))
            await shot("picked", 500)
            e.go(to: .text(b.id, 5..<5))
            for c in " /" { main.view.firstKeyInput?.insertText(String(c)) }
            await shot("menu")
            for _ in 0..<2 { main.view.firstKeyInput?.deleteBackward() }
            if !Kit.phone {
                e.go(to: .text(b.id, 0..<3))
                e.run(.bold)
                await shot("format bar")
                e.run(.bold)
            }
            e.go(to: .text(b.id, 0..<0))
        }
        if let t = main.note.editor.document.blocks.first(where: { $0.type == .table }), let table = t.table {
            main.note.editor.go(to: .cell(t.id, CellIndex(1, table.columns - 1), 0..<0))
            await shot("last cell", 500)
        }
        for (name, id) in [("find", "edit.replace"), ("outline", "view.outline")] {
            Commands.run(id)
            await shot(name, 700)
        }
        main.dismiss(animated: false)
        Commands.show(inspector: .links)
        await shot("links", 700)
        main.dismiss(animated: false)
        Commands.show(inspector: .properties)
        await shot("properties", 700)
        main.dismiss(animated: false)
        if !Kit.phone { main.toggleInspector() }
        store.prefs.showsProperties = true
        store.tell(.settings)
        await shot("properties in the note", 700)
        store.prefs.showsProperties = false
        store.tell(.settings)
        main.note.startRenaming()
        await shot("naming", 500)
        main.view.firstKeyInput?.deleteBackward()
        await shot("no name", 500)
        main.note.editor.finishTitle()
        Commands.run("view.source")
        await shot("source")
        if Kit.phone {
            (main.view.firstKeyInput as? SourceView)?.contentOffset.y += 200
            await shot("source, the name in the bar", 500)
        }
        Commands.run("view.source")
        main.palette(.notes)
        await shot("palette")
        main.palette(.folders(store.note?.path ?? ""))
        await shot("folders")
        main.closePalette()
        if !Kit.phone {
            main.toggleList()
            main.toggleFolders()
            await shot("only the note")
            main.toggleList()
            await shot("list and note")
            main.toggleFolders()
            store.open(store.core.notesIn(folder: "", nested: true, order: .modified).first { $0.path.hasPrefix("dutch") }?.path ?? "AGENTS.md", newTab: true)
            await shot("tabs")
            store.files(.newFolder(folder: "нет такой/папки"))
            store.files(.move(from: "нет.md", to: "нет/нет.md", updateLinks: false))
            await shot("notice")
        }
        if let b = store.bases.first(where: { $0.hasPrefix("recipes/Р") }) ?? store.bases.first {
            if Kit.phone {
                main.showList()
                await rest(600)
            }
            store.openFile(b)
            await shot("base", 1500)
            for name in ["Все рецепты", "По кухням"] {
                main.shownBase?.choose(named: name)
                await shot("base " + name, 700)
            }
            if Kit.phone { main.showList() } else { store.closeFile() }
            await rest(500)
        }
        for p in SettingsView.Page.allCases where !(Kit.phone && p == .keys) {
            main.showSettings(p)
            await shot("settings " + p.rawValue, 900)
            main.dismiss(animated: false)
            for _ in 0..<100 where main.presentedViewController != nil { await rest(20) }
            await rest(200)
        }
        if Kit.phone {
            main.showList()
            await rest(500)
            main.back()
            await shot("folders of the phone", 700)
        }
        store.quit()
        exit(0)
    }
}

extension UIColor {
    /// 0 and 1 are red.
    fileprivate var hue: CGFloat {
        var h: CGFloat = 0
        getHue(&h, saturation: nil, brightness: nil, alpha: nil)
        return h
    }
}

extension UIView {
    /// What gets the keys now.
    var firstKeyInput: (UIView & UIKeyInput)? {
        if isFirstResponder, let k = self as? (UIView & UIKeyInput) { return k }
        for v in subviews { if let k = v.firstKeyInput { return k } }
        return nil
    }
}

/// How long the main thread was busy without a break: what a finger feels.
@MainActor final class Stalls {
    private var began: CFTimeInterval = 0
    private(set) var worst: Double = 0
    private var observer: CFRunLoopObserver?

    init() {
        observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { [weak self] _, a in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = CACurrentMediaTime()
                if a == .afterWaiting { self.began = now } else if self.began > 0 { self.worst = max(self.worst, (now - self.began) * 1000) }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    /// The longest since the last time it was asked, in ms.
    func take() -> Double {
        defer { worst = 0 }
        return worst
    }

    func stop() { if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) } }
}
