// The checks of private notes: what is on the disk and what is on the screen
// while a note is locked, opened, changed and locked again. The passwords
// and codes are made here, the finger is `Locks.Stand`.

import SunderstoneBlockEditor
import SunderstoneBlocks
import SunderstoneRust
import UIKit

extension AppScenario {
    private static let secret = "тайноеслово"
    private static let front = "---\ntags: [личное]\n---\n"
    private static let body = "# Сейф\n\nЗдесь \(secret).\n\n- Пункт\n- Ещё пункт\n\nПоследний абзац.\n"

    private var note: NoteViewController { main.note }
    private var shut: Bool { note.isClosed && editor.foot === note.locked && editor.isLocked }

    /// Files with the secret in them: the folder's and the app's own.
    private func leaks(_ word: String) -> [String] {
        let want = Data(word.utf8)
        return [root, Keeps.support].flatMap { dir -> [String] in
            let all = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
            return all.filter { (try? Data(contentsOf: $0, options: .mappedIfSafe))?.range(of: want) != nil }.map(\.lastPathComponent)
        }
    }

    private func make(_ path: String, _ text: String) async -> Bool {
        put(path, text)
        store.send(.activated)
        await until(12) { self.store.core.notePath((path as NSString).deletingPathExtension) != nil }
        return await open(path)
    }

    /// The window that asks how, over the note at `path`.
    private func ask() async -> LockModel? {
        await until { self.main.presentedViewController == nil }
        Commands.run("file.protect")
        await until { self.main.asked != nil && self.main.presentedViewController != nil && self.main.transitionCoordinator == nil }
        return main.asked
    }

    private func isAge(_ path: String) -> Bool { read(path)?.contains("-----BEGIN AGE ENCRYPTED FILE-----") == true }

    func locks() async {
        let path = "проверка/тайна/Сейф.md", second = "проверка/тайна/Второй.md", secret = Self.secret, text = Self.front + "\n" + Self.body
        store.prefs.lockWay = nil
        store.locks.stand = .init()
        put(second, "Второй \(secret).\n")
        guard await make(path, text) else { return check("a note to lock", false) }
        await rest(Kit.phone ? 900 : 50)
        check("an ordinary note isn't locked", !note.isClosed && editor.foot == nil && store.note?.private == nil)

        // With a password.
        caret(1, 5)
        type(" очень")
        guard let sheet = await ask() else { return check("the window that asks how", false) }
        check("it offers the finger first", sheet.way == .finger && sheet.reader == .touch && !sheet.always)
        sheet.way = .password
        (sheet.password, sheet.again) = ("верный пароль", "другой")
        sheet.go()
        check("two passwords that differ", sheet.fault != nil && !isAge(path))
        sheet.again = "верный пароль"
        sheet.go()
        check("a note is locked", await until(12) { self.shut && self.isAge(path) }, "\(note.isClosed) \(read(path) ?? "")")
        check("its properties stay open", read(path)?.hasPrefix(Self.front) == true && editor.properties.contains { $0.key == "tags" })
        let seen = { self.editor.document.blocks.contains { $0.type == .frontmatter } }
        check("they are in the note only if the user wants them there", !store.prefs.showsProperties && !seen())
        store.prefs.showsProperties = true
        store.tell(.settings)
        check("then they are", seen() && shut)
        store.prefs.showsProperties = false
        store.tell(.settings)
        check("and gone again from a locked note", !seen() && shut)
        check("its text is nowhere on the screen", !editor.document.text.contains(secret) && note.locked.face == .password)
        await until { self.store.core.notePrivate(path: path) == false }
        check("nor in the search, nor in the list", store.core.searchNotes(query: secret, folder: nil, fullText: true, limit: 9).allSatisfy { $0.path != path } && store.core.noteStart(path: path, limit: 100) ?? "" == "")
        check("the tag still finds it", store.core.taggedNotes(tag: "личное", order: .name).contains { $0.path == path && $0.private == false })
        put(second, "Второй.\n")
        store.send(.activated)
        check("nor on the disk", await until(6) { self.leaks(secret).isEmpty }, "\(leaks(secret))")
        await until { self.main.presentedViewController == nil }
        await rest(400)

        // The name and the properties of a locked one.
        editor.setProperty("оценка", .number("5"))
        check("a property of a locked note", await until(6) { self.read(path)?.contains("оценка: 5") == true && self.isAge(path) }, read(path) ?? "")
        let block = read(path).map { String($0[($0.range(of: "```age")?.lowerBound ?? $0.startIndex)...]) }
        Commands.run("file.rename")
        type("Шкаф")
        type("\n")
        let named = "проверка/тайна/Шкаф.md"
        check("a locked note takes another name", await until(6) { self.has(named) && !self.has(path) && self.store.note?.path == named }, "\(store.note?.path ?? "") \(editor.title)")
        check("and its cipher stays as it was", read(named).map { $0.hasSuffix(block ?? "?") } == true && shut)
        for c in ["edit.replace", "view.source", "file.template", "format.undo", "format.bold"] { check("\(c) is off", Commands.find(c)?.enabled() == false) }
        editor.go(to: .blocks(anchor: editor.document.blocks.last!.id, head: editor.document.blocks.last!.id), reveal: false)
        type("буквы")
        editor.insert("вставка")
        check("nothing is written in it", !editor.document.text.contains("буквы") && !editor.document.text.contains("вставка"), editor.document.text)

        // Opened again.
        note.locked.onText("неверный")
        check("a wrong password", await until(12) { !self.note.locked.isBusy && !self.note.locked.said.isEmpty } && shut)
        let start = CACurrentMediaTime()
        note.locked.onText("верный пароль")
        check("the right one", await until(12) { !self.note.isClosed && self.editor.foot == nil })
        lines.append(String(format: "     a note opens by its password: %.0f ms", (CACurrentMediaTime() - start) * 1000))
        check("the text is back, with what was typed last", editor.document.text == Self.front.replacing("---\n", with: "---\n", maxReplacements: 1).replacing("]\n---", with: "]\nоценка: 5\n---") + "\n" + Self.body.replacing("Здесь", with: "Здесь очень"), editor.document.text)
        check("and it can be written in", !editor.readOnly && !editor.isLocked && editor.document.showsFrontmatter == store.prefs.showsProperties)
        await until { self.store.core.notePrivate(path: named) == true }
        check("the search still doesn't see it", store.core.searchNotes(query: secret, folder: nil, fullText: true, limit: 9).isEmpty)
        let before = read(named)
        caret(editor.document.blocks.count - 1 - editor.document.bodyStart, 9)
        type(" Дописано" + secret + ".")
        check("a change is saved, encrypted", await until(12) { self.read(named) != before && self.store.note?.unsaved == false } && isAge(named))
        check("and nowhere else", leaks(secret).isEmpty, "\(leaks(secret))")
        if Kit.phone { editor.rest() }

        // Closed, with a word typed right before it, and left.
        caret(1, 0)
        type("Успел ")
        Commands.run("file.lock")
        check("it's locked again", await until(12) { self.shut } && isAge(named))
        check("nothing of it can be undone back", !editor.document.canUndo && !editor.can(.undo))
        _ = await open(second)
        check("another note is an ordinary one", !note.isClosed && editor.foot == nil && !editor.isLocked)
        _ = await open(named)
        check("it's still locked when it's come back to", await until { self.shut })
        note.locked.onText("верный пароль")
        check("the word typed last is in it", await until(12) { self.editor.document.text.contains("Успел Здесь очень") }, editor.document.text)
        _ = await open(second)
        _ = await open(named)
        check("an open one stays open", !note.isClosed && editor.document.text.contains(secret))
        _ = await open(second)
        store.lock(.closeAll)
        await until { self.store.core.notePrivate(path: named) == false }
        _ = await open(named)
        check("a locked screen locks them all", await until { self.shut } && !editor.document.text.contains(secret))
        note.locked.onText("верный пароль")
        await until(12) { !self.note.isClosed }
        let open = editor.document.text
        Commands.run("file.unprotect")
        check("an ordinary note again", await until(12) { self.read(named) == open && self.store.note?.private == nil } && !note.isClosed, read(named) ?? "")

        await finger(named)
        store.prefs.lockWay = nil
        store.locks.stand = .init()
    }

    /// The folder's key: made, used, lost and brought back by its code.
    private func finger(_ path: String) async {
        let secret = Self.secret, second = "проверка/тайна/Второй.md", locks = store.locks
        try? FileManager.default.removeItem(at: url(".sunderstone/lock.json"))
        guard let sheet = await ask() else { return check("the window for the finger", false) }
        sheet.go()
        guard case .save(let keys, false) = sheet.step else { return check("the first time the code is shown", false) }
        check("the first time the code is shown", keys.code.hasPrefix("AGE-SECRET-KEY-1") && !isAge(path) && locks.folderKey == nil)
        locks.stand.fault = .cancelled
        sheet.go()
        await until { !sheet.isBusy }
        check("without the finger nothing is locked", !isAge(path) && locks.folderKey == nil && main.presentedViewController != nil)
        locks.stand.fault = nil
        sheet.go()
        check("a note is locked with the finger", await until(12) { self.shut && self.isAge(path) } && note.locked.face == .finger(.touch))
        check("the folder has the half that opens nothing", read(".sunderstone/lock.json")?.contains(keys.publicKey) == true && leaks(keys.code).isEmpty, "\(leaks(keys.code))")
        await until { self.main.presentedViewController == nil }

        let asked = locks.stand.asked, start = CACurrentMediaTime()
        note.locked.onFinger()
        check("the finger opens it", await until { !self.note.isClosed && self.editor.document.text.contains(secret) } && locks.stand.asked == asked + 1)
        lines.append(String(format: "     a note opens by the key: %.0f ms", (CACurrentMediaTime() - start) * 1000))

        // The way chosen for good asks nothing more.
        _ = await open(second)
        guard let next = await ask() else { return check("the window again", false) }
        next.always = true
        next.go()
        check("the second note needs no code", await until(12) { self.shut && self.isAge(second) } && store.prefs.lockWay == .finger)
        await until { self.main.presentedViewController == nil }
        _ = await open(path)
        Commands.run("file.lock")
        await until(12) { self.shut }
        Commands.unlock(second)
        check("opened from the list", await until(12) { self.note.shown?.path == second && !self.note.isClosed })
        Commands.run("file.unprotect")
        await until(12) { !self.isAge(second) && self.store.note?.private == nil }
        Commands.protect(second)
        check("nothing is asked when the way is chosen", await until(12) { self.shut && self.isAge(second) } && main.presentedViewController == nil)

        // The finger doesn't do.
        locks.stand.fault = .cancelled
        note.unlock()
        check("a finger that wasn't given", await until { !self.note.locked.isBusy && self.note.locked.offersCode } && shut)
        locks.stand.fault = .changed
        note.unlock()
        check("another finger in the system: the code is asked for", await until { self.note.locked.face == .code } && shut)
        locks.stand.fault = nil

        // A device that has no key.
        try? FileManager.default.removeItem(at: Keeps.support.appending(path: "keys.json"))
        _ = await open(path)
        check("without the key the code is asked for", await until { self.shut && self.note.locked.face == .code })
        note.locked.onText("не код")
        check("not a code", !note.locked.said.isEmpty && shut)
        note.locked.onText(newLockKeys().code)
        check("a code of another key", await until(6) { !self.note.locked.isBusy && self.store.note?.private?.refused == .wrong } && shut && !locks.has(keys.publicKey))
        note.locked.onText(" " + keys.code.lowercased() + "\n")
        check("the right code", await until(6) { !self.note.isClosed && self.editor.document.text.contains(secret) })
        check("and it's kept for the finger", await until { locks.has(keys.publicKey) })
        Commands.run("file.lock")
        await until(12) { self.shut }
        note.locked.onFinger()
        check("which opens it from now on", await until(6) { !self.note.isClosed })
        Commands.run("file.lock")
        await until(12) { self.shut }

        #if !targetEnvironment(macCatalyst)
            // The app goes away, for a moment and for long.
            note.locked.onFinger()
            await until(6) { !self.note.isClosed }
            if let scene = main.view.window?.windowScene, let d = scene.delegate as? SceneDelegate {
                d.sceneDidEnterBackground(scene)
                check("an open note isn't in the picture the system takes", d.covering != nil && d.window?.subviews.last === d.covering)
                d.sceneWillEnterForeground(scene)
                check("a moment away leaves it open", await until { d.window?.subviews.allSatisfy { $0.alpha > 0 && $0 !== d.covering } == true } && !note.isClosed && d.covering == nil)
                d.sceneDidEnterBackground(scene)
                d.left = .now - .seconds(61)
                d.sceneWillEnterForeground(scene)
                check("a minute away locks it", await until(6) { self.shut })
                await rest(400)
            }
        #endif

        // No finger at all: the code and the password are left.
        locks.stand.reader = nil
        _ = await open(second)
        _ = await open(path)
        check("a device that knows no fingers", await until { self.note.locked.face == .code } && LockModel(path, close: {}).way == .password)
        check("no secret is left on the disk", leaks(secret).isEmpty, "\(leaks(secret))")
        if Kit.phone {
            main.showList()
            await rest(500)
        }
    }
}

extension AppTour {
    /// Private notes: the window that asks how, each face of a locked note,
    /// the rows of the list and the settings.
    func locks() async {
        let notes = store.core.notesIn(folder: "", nested: true, order: .modified).map(\.path)
        guard let first = notes.first, let second = notes.dropFirst().first else { return }
        func until(_ ok: () -> Bool) async { for _ in 0..<300 where !ok() { await rest(20) } }
        func show(_ path: String) async {
            store.open(path)
            main.showNote()
            await until { self.main.note.shown?.path == path }
            await rest(500)
        }
        func ask() async -> LockModel {
            Commands.run("file.protect")
            await until { self.main.asked != nil }
            return main.asked!
        }
        await show(first)
        let sheet = await ask()
        await shot("how", 900)
        sheet.way = .password
        await shot("a password", 700)
        (sheet.password, sheet.again) = ("раз", "два")
        sheet.go()
        await shot("not the same", 700)
        sheet.way = .finger
        sheet.go()
        await shot("the code", 700)
        sheet.go()
        await until { self.main.note.isClosed }
        await shot("locked with the finger", 900)
        main.note.locked.offersCode = true
        main.note.locked.say(Locks.Fault.lockedOut.text)
        await shot("the finger didn't do")
        main.note.locked.show(.code)
        main.note.locked.say(tr("Ключа от этой заметки здесь ещё нет. Введите код один раз."))
        await shot("by the code")
        main.note.locked.show(.shut(tr("Зашифрованный текст в файле повреждён. Прежняя версия файла могла остаться в резервной копии.")))
        await shot("damaged")
        await show(second)
        let again = await ask()
        again.way = .password
        (again.password, again.again) = ("раз", "раз")
        again.go()
        await until { self.main.note.isClosed }
        await shot("locked with a password", 900)
        main.note.locked.focus()
        main.note.locked.onText("два")
        await until { !self.main.note.locked.said.isEmpty }
        await shot("a wrong password", 600)
        main.note.locked.onText("раз")
        await until { !self.main.note.isClosed }
        await shot("open")
        if Kit.phone {
            main.view.endEditing(true)
            main.showList()
            await shot("rows", 900)
        }
        main.showSettings(.notes)
        await shot("settings", 900)
        func scrolls(_ v: UIView?) -> UIScrollView? { v.flatMap { v in (v as? UIScrollView).flatMap { $0.contentSize.height > $0.bounds.height + 1 ? $0 : nil } ?? v.subviews.lazy.compactMap(scrolls).first } }
        if let v = scrolls(main.presentedViewController?.view) { v.setContentOffset(CGPoint(x: 0, y: v.contentSize.height - v.bounds.height + v.adjustedContentInset.bottom), animated: false) }
        await shot("settings, private notes", 700)
        main.dismiss(animated: false)
        await rest(300)
        if notes.count > 2 {
            await show(notes[2])
            try? FileManager.default.removeItem(at: Keeps.support.appending(path: "keys.json"))
            let other = await ask()
            other.go()
            await shot("the code of another device", 900)
            other.anew()
            await shot("a new key", 700)
            other.close()
            await rest(600)
        }
        store.quit()
        exit(0)
    }
}
