// Everything the app can do, once: for the menu bar, the palette, the keys
// (the user's own too) and the buttons.

import SunderstoneBlockEditor
import SunderstoneBlocks
import SunderstoneRust
import UIKit

struct AppCommand {
    enum Menu { case app, file, edit, format, view, fold, go, window }
    var id: String
    var title: String
    var menu: Menu
    /// Commands of one part stand together in the menu.
    var part: Int
    var icon: String
    var key: String?
    var isHidden = false
    var enabled: @MainActor () -> Bool = { true }
    var isOn: @MainActor () -> Bool = { false }
    var run: @MainActor () -> Void
}

@MainActor enum Commands {
    static weak var main: MainViewController?
    private static var store: Store { Store.shared }
    private static var hasFolder: Bool { store.root != nil }
    private static var hasNote: Bool { store.note != nil }
    /// Of a locked note the text isn't here.
    private static var hasText: Bool { hasNote && store.note?.private?.open != false }

    private(set) static var all: [AppCommand] = make()
    private static var byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })

    /// Speaks `l` from now on (none: as the system does): the screens are
    /// made anew, where they were.
    static func speak(_ l: Language?) {
        Keeps.language = l
        let next = l ?? Keeps.systemLanguage
        guard next != Language.now else { return }
        store.flush()
        Language.now = next
        all = make()
        byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        store.send(.names(note: tr("Без названия"), folder: tr("Новая папка")))
        applyKeys()
        main?.renew()
    }

    static func find(_ id: String) -> AppCommand? { byID[id] }
    static func run(_ id: String) {
        guard let c = byID[id], c.enabled() else { return }
        c.run()
    }

    /// The user's key, or the command's own.
    static func key(_ c: AppCommand) -> KeyCombo? {
        if let own = store.prefs.keys[c.id] { return own.isEmpty ? nil : KeyCombo(own) }
        return c.key.flatMap(KeyCombo.init)
    }

    static func setKey(_ id: String, _ combo: KeyCombo?) {
        guard let c = byID[id] else { return }
        let text = combo?.text ?? ""
        store.prefs.keys[id] = text == (c.key.flatMap(KeyCombo.init)?.text ?? "") ? nil : text
        applyKeys()
    }

    static func resetKeys() {
        store.prefs.keys = [:]
        applyKeys()
    }

    /// Who else has this key.
    static func holder(of combo: KeyCombo, except id: String) -> AppCommand? { all.first { $0.id != id && key($0) == combo } }

    static func applyKeys() {
        var keys: [EditorCommand: (input: String, flags: UIKeyModifierFlags)] = [:]
        for e in EditorCommand.allCases { if let c = byID["format." + e.rawValue], let k = key(c) { keys[e] = (k.input, k.flags) } }
        BlockEditorView.keys = keys
        UIMenuSystem.main.setNeedsRebuild()
    }

    // MARK: The list

    private static func make() -> [AppCommand] {
        var list: [AppCommand] = []
        func add(_ menu: AppCommand.Menu, _ part: Int, _ id: String, _ title: String, _ icon: String, _ key: String? = nil, hidden: Bool = false, enabled: @escaping @MainActor () -> Bool = { true }, on: @escaping @MainActor () -> Bool = { false }, _ run: @escaping @MainActor () -> Void) {
            list.append(AppCommand(id: id, title: title, menu: menu, part: part, icon: icon, key: key, isHidden: hidden, enabled: enabled, isOn: on, run: run))
        }
        let folder: @MainActor () -> Bool = { hasFolder }, note: @MainActor () -> Bool = { hasNote }, text: @MainActor () -> Bool = { hasText }

        add(.app, 0, "app.settings", tr("Настройки…"), "gearshape", "cmd+,") { main?.showSettings() }

        add(.file, 0, "file.new-note", tr("Новая заметка"), "square.and.pencil", "cmd+n", enabled: folder) { newNote() }
        add(.file, 0, "file.new-folder", tr("Новая папка"), "folder.badge.plus", "shift+cmd+n", enabled: folder) { main?.newFolder() }
        add(.file, 0, "file.new-tab", tr("Новая вкладка"), "plus.square.on.square", "cmd+t", enabled: folder) { newTab() }
        add(.file, 0, "daily.today", tr("Заметка на сегодня"), "calendar", "shift+cmd+return", enabled: folder) { store.command("daily.today") }
        add(.file, 0, "file.template", tr("Вставить шаблон…"), "doc.badge.plus", enabled: text) { main?.palette(.templates) }
        add(.file, 1, "file.open", tr("Открыть заметку…"), "magnifyingglass", "cmd+o", enabled: folder) { main?.palette(.notes) }
        add(.file, 1, "file.open-folder", tr("Открыть папку…"), "folder", "shift+cmd+o") { if let main { store.vault.choose(over: main) } }
        add(.file, 2, "file.save", tr("Сохранить"), "square.and.arrow.down", "cmd+s", enabled: note) { store.command("file.save") }
        add(.file, 2, "file.close-tab", tr("Закрыть вкладку"), "xmark", "cmd+w", enabled: { store.tabs.count > 1 || hasNote || store.file != nil }) { closeTab() }
        add(.file, 3, "file.rename", tr("Переименовать"), "pencil", "f2", enabled: note) { main?.note.startRenaming() }
        add(.file, 3, "file.move", tr("Переместить…"), "folder", "shift+cmd+m", enabled: note) { if let p = store.note?.path { chooseFolder(for: p) } }
        add(.file, 3, "file.duplicate", tr("Дублировать заметку"), "doc.on.doc", enabled: note) { if let p = store.note?.path { duplicate(p) } }
        add(.file, 3, "file.copy-link", tr("Скопировать ссылку на заметку"), "link", "alt+cmd+c", enabled: note) { if let n = store.note { UIPasteboard.general.string = "[[\(n.title)]]" } }
        add(.file, 3, "file.reveal", Kit.phone ? tr("Показать в «Файлах»") : tr("Показать в Finder"), "arrow.up.forward.app", "alt+cmd+r", enabled: { hasNote || store.file != nil }) { if let p = store.file ?? store.note?.path { store.files(.reveal(path: p)) } }
        add(.file, 4, "file.protect", tr("Защитить…"), "lock", enabled: { hasNote && store.note?.private == nil && store.note?.readOnly == false }) { if let p = store.note?.path { protect(p) } }
        add(.file, 4, "file.lock", tr("Запереть"), "lock", "ctrl+cmd+l", enabled: { store.note?.private?.open == true }) { if let p = store.note?.path { store.lock(.close(path: p)) } }
        add(.file, 4, "file.unlock", tr("Отпереть"), "lock.open", enabled: { store.note?.private?.open == false }) { if let p = store.note?.path { unlock(p) } }
        add(.file, 4, "file.unprotect", tr("Снять защиту"), "lock.slash", enabled: { store.note?.private?.open == true }) { if let p = store.note?.path { store.lock(.unprotect(path: p)) } }
        add(.file, 5, "file.trash", tr("Убрать в корзину"), "trash", enabled: note) { if let p = store.note?.path { trash(p) } }

        add(.edit, 0, "edit.find", tr("Найти в заметке"), "magnifyingglass", "cmd+f", enabled: { hasText || store.file != nil }) { if let f = main?.shownFile?.file { f.find() } else { main?.note.showFind(replace: false) } }
        add(.edit, 0, "edit.replace", tr("Найти и заменить"), "arrow.2.squarepath", "alt+cmd+f", enabled: text) { main?.note.showFind(replace: true) }
        add(.edit, 0, "edit.find-next", tr("Найти дальше"), "chevron.down", "cmd+g", enabled: text) { main?.note.findNext(1) }
        add(.edit, 0, "edit.find-previous", tr("Найти раньше"), "chevron.up", "shift+cmd+g", enabled: text) { main?.note.findNext(-1) }
        add(.edit, 0, "go.find-in-notes", tr("Искать во всех заметках"), "text.magnifyingglass", "shift+cmd+f", enabled: folder) { main?.palette(.text) }

        let keys: [EditorCommand: String] = [
            .undo: "cmd+z", .redo: "shift+cmd+z", .bold: "cmd+b", .italic: "cmd+i", .strike: "shift+cmd+x", .highlight: "shift+cmd+h", .code: "cmd+e", .link: "cmd+k",
            .paragraph: "alt+cmd+0", .heading1: "alt+cmd+1", .heading2: "alt+cmd+2", .heading3: "alt+cmd+3", .bullet: "alt+cmd+8", .ordered: "alt+cmd+7", .task: "alt+cmd+9", .quote: "alt+cmd+q", .codeBlock: "alt+cmd+e",
            .toggleTask: "cmd+return", .moveUp: "alt+cmd+up", .moveDown: "alt+cmd+down", .duplicate: "cmd+d",
        ]
        let parts: [(Int, [EditorCommand])] = [
            (0, [.bold, .italic, .strike, .highlight, .code, .link]), (1, [.paragraph, .heading1, .heading2, .heading3]), (2, [.bullet, .ordered, .task, .quote, .codeBlock, .table, .rule]),
            (3, [.toggleTask, .indent, .outdent, .moveUp, .moveDown, .duplicate, .remove]),
        ]
        for (part, commands) in parts {
            for c in commands {
                add(.format, part, "format." + c.rawValue, c.title, c.icon, keys[c], enabled: { hasNote && main?.note.editor.can(c) ?? false && main?.note.isSource == false }) { edit(c) }
            }
        }
        for c in [EditorCommand.undo, .redo] {
            add(.edit, 1, "format." + c.rawValue, c.title, c.icon, keys[c], hidden: true, enabled: { hasNote && main?.note.editor.can(c) ?? false }) { edit(c) }
        }

        add(.view, 0, "view.folders", tr("Папки"), "sidebar.left", "cmd+\\", enabled: folder, on: { store.prefs.showsFolders }) { main?.toggleFolders() }
        add(.view, 0, "view.list", tr("Список заметок"), "list.bullet.rectangle", "shift+cmd+\\", enabled: folder, on: { store.prefs.showsList }) { main?.toggleList() }
        add(.view, 0, "view.inspector", tr("Правая панель"), "sidebar.right", "alt+cmd+i", enabled: note, on: { store.prefs.showsInspector }) { main?.toggleInspector() }
        add(.view, 1, "view.outline", tr("Содержание"), "list.bullet.indent", "shift+cmd+j", enabled: note) { show(inspector: .outline) }
        add(.view, 1, "view.backlinks", tr("Ссылки сюда"), "link", enabled: note) { show(inspector: .links) }
        add(.view, 1, "view.properties", tr("Свойства"), "tag", enabled: note) { show(inspector: .properties) }
        add(.view, 2, "view.source", tr("Исходный Markdown"), "curlybraces", "cmd+/", enabled: text, on: { main?.note.isSource ?? false }) { main?.note.toggleSource() }
        add(.view, 3, "view.zoom-in", tr("Крупнее"), "plus.magnifyingglass", "cmd+=") { zoom(1.1) }
        add(.view, 3, "view.zoom-out", tr("Мельче"), "minus.magnifyingglass", "cmd+-") { zoom(1 / 1.1) }
        add(.view, 3, "view.zoom-reset", tr("Обычный размер"), "1.magnifyingglass", "cmd+0") { store.edit(.textScale(scale: 1)) }
        add(.view, 4, "view.light", tr("Светлый вид"), "sun.max", on: { store.settings.theme == "light" }) { store.edit(.theme(theme: "light")) }
        add(.view, 4, "view.dark", tr("Тёмный вид"), "moon", on: { store.settings.theme == "dark" }) { store.edit(.theme(theme: "dark")) }
        add(.view, 4, "view.system", tr("Как в системе · вид"), "circle.lefthalf.filled", on: { store.settings.theme == "system" }) { store.edit(.theme(theme: "system")) }

        let folds: [(Int, String, String, String, String?, FoldCommand)] = [
            (0, "here", tr("Свернуть · блок"), "chevron.right", "alt+cmd+left", .fold), (0, "open-here", tr("Развернуть · блок"), "chevron.down", "alt+cmd+right", .unfold),
            (1, "all", tr("Свернуть всё"), "arrow.down.and.line.horizontal.and.arrow.up", "alt+shift+cmd+left", .all), (1, "open-all", tr("Развернуть всё"), "arrow.up.and.line.horizontal.and.arrow.down", "alt+shift+cmd+right", .none),
            (2, "more", tr("Свернуть ещё уровень"), "minus.square", nil, .more), (2, "less", tr("Развернуть ещё уровень"), "plus.square", nil, .less),
        ] + (1...6).map { (3, "level-\($0)", tr("Свернуть до уровня \($0)"), "\($0).square", "alt+shift+cmd+\($0)", .level($0)) }
        for (part, id, title, icon, key, c) in folds {
            add(.fold, part, "fold." + id, title, icon, key, enabled: { hasNote && main?.note.isSource == false && main?.note.editor.can(c) ?? false }) { main?.note.editor.fold(c) }
        }

        add(.go, 0, "go.back", tr("Назад"), "chevron.left", "cmd+[", enabled: { store.canGoBack }) { store.goBack() }
        add(.go, 0, "go.forward", tr("Вперёд"), "chevron.right", "cmd+]", enabled: { store.window?.canGoForward ?? false }) { store.command("go.forward") }
        add(.go, 1, "go.commands", tr("Палитра команд"), "command", "shift+cmd+p") { main?.palette(.commands) }
        add(.go, 1, "go.search", tr("Поиск"), "magnifyingglass", "cmd+p", enabled: folder) { main?.palette(.notes) }
        add(.go, 2, "daily.previous", tr("Предыдущая ежедневная"), "calendar.badge.minus", "ctrl+cmd+left", enabled: folder) { store.command("daily.previous") }
        add(.go, 2, "daily.next", tr("Следующая ежедневная"), "calendar.badge.plus", "ctrl+cmd+right", enabled: folder) { store.command("daily.next") }
        add(.go, 3, "go.reveal", tr("Показать в списке"), "scope", "alt+cmd+j", enabled: note) { main?.revealNote() }
        add(.go, 3, "go.focus-folders", tr("К папкам"), "sidebar.left", "ctrl+cmd+1", enabled: folder) { main?.focus(.folders) }
        add(.go, 3, "go.focus-list", tr("К списку"), "list.bullet", "ctrl+cmd+2", enabled: folder) { main?.focus(.list) }
        add(.go, 3, "go.focus-note", tr("К заметке"), "doc.text", "ctrl+cmd+3", enabled: note) { main?.focus(.note) }

        add(.window, 0, "window.next-tab", tr("Следующая вкладка"), "arrow.right.square", "shift+cmd+]", enabled: { store.tabs.count > 1 }) { store.step(tab: 1) }
        add(.window, 0, "window.previous-tab", tr("Предыдущая вкладка"), "arrow.left.square", "shift+cmd+[", enabled: { store.tabs.count > 1 }) { store.step(tab: -1) }
        for n in 1...9 {
            add(.window, 1, "window.tab-\(n)", tr("Вкладка \(n)"), "\(n).square", "cmd+\(n)", hidden: true, enabled: { store.tabs.count > 1 }) {
                let t = store.tabs
                store.select(tab: t[min(n == 9 ? t.count - 1 : n - 1, t.count - 1)].id)
            }
        }
        return list
    }

    // MARK: What needs more than a line

    enum Inspector: Int { case outline, links, properties }

    static func show(inspector tab: Inspector) { main?.show(inspector: tab) }
    static func showList() { main?.showList() }

    private static func edit(_ c: EditorCommand) {
        guard let n = main?.note, !n.isSource, hasNote else { return }
        n.editor.run(c)
    }

    private static func zoom(_ by: Double) { store.edit(.textScale(scale: min(max((store.settings.textScale * by * 20).rounded() / 20, 0.5), 2))) }

    static func newNote() {
        var folder: String?
        if case .folder(let p) = store.prefs.local.source, !p.isEmpty { folder = p }
        store.files(.newNote(folder: folder))
        main?.showNote()
    }

    private static func newTab() {
        store.command("file.new-tab")
        main?.palette(.notes)
    }

    /// The last tab only loses its note: the window stays.
    private static func closeTab() {
        if store.file != nil { return store.closeFile() }
        if store.tabs.count > 1, let w = store.window { store.close(tab: w.id) } else { main?.closeWindow() }
    }

    /// A name a file can have, the way the core makes it.
    static func fileName(_ s: String) -> String {
        var s = String(s.trimmingCharacters(in: .whitespacesAndNewlines).map { "/\\:".contains($0) ? "-" : $0 }).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        while s.utf8.count > BlockDocument.longestTitle { s.removeLast() }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns where the note or folder is going to be; nil when it stays
    /// what it was: no name, the same one, or one that is taken (then the
    /// core says so).
    @discardableResult
    static func rename(_ path: String, to name: String) -> String? {
        let name = fileName(name), old = (path as NSString).lastPathComponent, ext = (old as NSString).pathExtension
        guard !name.isEmpty, name != (old as NSString).deletingPathExtension else { return nil }
        store.files(.rename(path: path, name: name))
        let to = String(path.dropLast(old.count)) + name + (ext.isEmpty ? "" : "." + ext)
        let taken = store.root.map { FileManager.default.fileExists(atPath: URL(filePath: $0).appending(path: to).path(percentEncoded: false)) } ?? false
        guard !taken || to.lowercased() == path.lowercased() else { return nil }
        store.prefs.moved(path, to: to)
        return to
    }

    static func move(_ from: String, into folder: String) {
        let name = (from as NSString).lastPathComponent, to = folder.isEmpty ? name : folder + "/" + name
        guard to != from, folder != from, !folder.hasPrefix(from + "/") else { return }
        store.files(.move(from: from, to: to, updateLinks: true))
        store.prefs.moved(from, to: to)
        store.tell(.list)
    }

    static func chooseFolder(for path: String) { main?.palette(.folders(path)) }

    static func trash(_ path: String) {
        // The next one in the list comes in its place.
        if store.note?.path == path, !Kit.phone, let next = main?.list.neighbour(of: path) { store.open(next) }
        store.files(.trash(path: path))
        store.prefs.local.pinned.removeAll { $0 == path }
        if Kit.phone, main?.isShowingNote == true { main?.showList() }
    }

    // MARK: Private notes

    /// What can be done with the lock of a note; `open` is nil for an ordinary
    /// one. `short`: a row's menu, which has to fit on a phone.
    static func lockMenu(_ path: String, _ open: Bool?, short: Bool = false) -> [UIMenuElement] {
        func a(_ title: String, _ icon: String, _ run: @escaping @MainActor () -> Void) -> UIAction { UIAction(title: title, image: UIImage(systemName: icon)) { _ in run() } }
        return switch open {
        case nil: [a(tr("Защитить…"), "lock") { protect(path) }]
        case true?: [a(tr("Запереть"), "lock") { store.lock(.close(path: path)) }] + (short ? [] : [a(tr("Снять защиту"), "lock.slash") { store.lock(.unprotect(path: path)) }])
        case false?: [a(tr("Отпереть"), "lock.open") { unlock(path) }]
        }
    }

    /// Asks how, unless the way is chosen for good and needs nothing more.
    static func protect(_ path: String) {
        let locks = store.locks
        if store.prefs.lockWay == .finger, locks.reader != nil, let key = locks.folderKey, locks.has(key) { return store.lock(.protect(path: path, to: .key(publicKey: key))) }
        main?.askHow(toLock: path)
    }

    static func unlock(_ path: String) {
        main?.note.unlock(next: path)
        if store.note?.path != path { store.open(path) }
        main?.showNote()
    }

    static func duplicate(_ path: String) {
        guard let root = store.root else { return }
        store.flush()
        let from = URL(filePath: root).appending(path: path), dir = from.deletingLastPathComponent(), stem = from.deletingPathExtension().lastPathComponent
        var to = dir.appending(path: tr("\(stem) копия") + ".md"), n = 2
        while FileManager.default.fileExists(atPath: to.path(percentEncoded: false)) {
            to = dir.appending(path: tr("\(stem) копия \(n)") + ".md")
            n += 1
        }
        let target = to
        Task {
            // What was typed last is on its way to the file.
            for _ in 0..<20 where store.tabs.contains(where: { $0.note?.path == path && $0.note?.unsaved == true }) { try? await Task.sleep(for: .milliseconds(50)) }
            guard (try? FileManager.default.copyItem(at: from, to: target)) != nil else { return }
            await openMade(String(target.path(percentEncoded: false).dropFirst(root.count + 1)))
        }
    }

    /// Opens a note written past the core, once the core has seen it.
    static func openMade(_ path: String) async {
        store.send(.activated)
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(50))
            if store.core.notePath(path) == path { break }
        }
        store.open(path)
    }

    // MARK: Templates

    /// The folder of the user's templates: the one chosen here, else the one
    /// in Obsidian's settings, if the vault has them.
    static var templatesFolder: String {
        if let own = Keeps.defaults.string(forKey: "templates"), !own.isEmpty { return own }
        if let root = store.root, let data = try? Data(contentsOf: URL(filePath: root).appending(path: ".obsidian/templates.json")),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let folder = json["folder"] as? String, !folder.isEmpty
        {
            return folder.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        return "templates"
    }

    static func insertTemplate(_ path: String) {
        guard let text = store.core.textOf(path: path) else { return }
        main?.note.editor.insert(Template.fill(text, title: store.note?.title ?? "", date: Date()))
    }
}

/// `{{date}}`, `{{date:YYYY-MM-DD}}`, `{{time}}` and `{{title}}`.
enum Template {
    static func fill(_ text: String, title: String, date: Date) -> String {
        var out = "", rest = text[...]
        while let open = rest.range(of: "{{"), let close = rest[open.upperBound...].range(of: "}}") {
            out += rest[..<open.lowerBound]
            let inside = rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
            let parts = inside.split(separator: ":", maxSplits: 1).map(String.init)
            switch parts.first?.lowercased() {
            case "title": out += title
            case "date": out += format(date, parts.count > 1 ? parts[1] : "YYYY-MM-DD")
            case "time": out += format(date, parts.count > 1 ? parts[1] : "HH:mm")
            default: out += rest[open.lowerBound..<close.upperBound]
            }
            rest = rest[close.upperBound...]
        }
        return out + rest
    }

    /// Patterns such as `YYYY-MM-DD HH:mm`; `[text]` is kept as it is.
    static func format(_ date: Date, _ pattern: String) -> String {
        let f = DateFormatter()
        f.locale = Language.locale
        var icu = "", chars = pattern[...]
        let known = [("YYYY", "yyyy"), ("YY", "yy"), ("MMMM", "LLLL"), ("MMM", "LLL"), ("MM", "MM"), ("M", "M"), ("dddd", "EEEE"), ("ddd", "EEE"), ("DD", "dd"), ("D", "d"), ("HH", "HH"), ("H", "H"), ("mm", "mm"), ("ss", "ss"), ("WW", "ww"), ("Q", "q")]
        while !chars.isEmpty {
            if chars.first == "[", let end = chars.firstIndex(of: "]") {
                icu += "'" + chars[chars.index(after: chars.startIndex)..<end].replacing("'", with: "''") + "'"
                chars = chars[chars.index(after: end)...]
            } else if let k = known.first(where: { chars.hasPrefix($0.0) }) {
                icu += k.1
                chars = chars.dropFirst(k.0.count)
            } else {
                let c = chars.removeFirst()
                icu += c.isLetter ? "'\(c)'" : c == "'" ? "''" : String(c)
            }
        }
        f.dateFormat = icu
        return f.string(from: date)
    }
}

/// A key with its modifiers: `shift+cmd+p`.
struct KeyCombo: Hashable {
    var input: String
    var flags: UIKeyModifierFlags

    private static let names: [(String, String, String)] = [
        ("up", UIKeyCommand.inputUpArrow, "↑"), ("down", UIKeyCommand.inputDownArrow, "↓"), ("left", UIKeyCommand.inputLeftArrow, "←"), ("right", UIKeyCommand.inputRightArrow, "→"),
        ("return", "\r", "↩"), ("tab", "\t", "⇥"), ("delete", UIKeyCommand.inputDelete, "⌫"), ("space", " ", ""), ("escape", UIKeyCommand.inputEscape, "⎋"), ("f2", UIKeyCommand.f2, "F2"),
        ("f1", UIKeyCommand.f1, "F1"), ("f3", UIKeyCommand.f3, "F3"), ("f4", UIKeyCommand.f4, "F4"), ("f5", UIKeyCommand.f5, "F5"), ("f6", UIKeyCommand.f6, "F6"),
    ]

    init(input: String, flags: UIKeyModifierFlags) {
        self.input = input.lowercased() == input ? input : input.count == 1 ? input.lowercased() : input
        self.flags = flags.intersection([.command, .shift, .alternate, .control])
    }

    init?(_ text: String) {
        var flags: UIKeyModifierFlags = [], rest = text[...]
        for (name, f) in [("ctrl+", UIKeyModifierFlags.control), ("alt+", .alternate), ("shift+", .shift), ("cmd+", .command)] where rest.hasPrefix(name) {
            flags.insert(f)
            rest = rest.dropFirst(name.count)
        }
        guard !rest.isEmpty else { return nil }
        self.init(input: Self.names.first { $0.0 == rest }?.1 ?? String(rest), flags: flags)
    }

    var text: String {
        (flags.contains(.control) ? "ctrl+" : "") + (flags.contains(.alternate) ? "alt+" : "") + (flags.contains(.shift) ? "shift+" : "") + (flags.contains(.command) ? "cmd+" : "")
            + (Self.names.first { $0.1 == input }?.0 ?? input)
    }

    var shown: String {
        (flags.contains(.control) ? "⌃" : "") + (flags.contains(.alternate) ? "⌥" : "") + (flags.contains(.shift) ? "⇧" : "") + (flags.contains(.command) ? "⌘" : "")
            + (input == " " ? tr("Пробел") : Self.names.first { $0.1 == input }?.2 ?? input.uppercased())
    }

    static func == (a: KeyCombo, b: KeyCombo) -> Bool { a.input == b.input && a.flags == b.flags }
    func hash(into h: inout Hasher) {
        h.combine(input)
        h.combine(flags.rawValue)
    }
}

/// The modifier keys held now.
@MainActor enum Keys {
    static var held: UIKeyModifierFlags = []
    /// While a key is chosen in the settings the menus have none, or they
    /// would take it.
    static var isRecording = false {
        didSet { if isRecording != oldValue { UIMenuSystem.main.setNeedsRebuild() } }
    }

    /// The key as an English keyboard has it: a shortcut is a place on the
    /// keyboard, whatever the language is.
    static func input(_ key: UIKey) -> String {
        let typed = key.charactersIgnoringModifiers.lowercased(), code = key.keyCode.rawValue
        if typed.count == 1, let c = typed.first, c.isASCII, c.isLetter || c.isNumber { return typed }
        let letters = Array("abcdefghijklmnopqrstuvwxyz1234567890").map(String.init)
        if (4..<40).contains(code) { return letters[code - 4] }
        return [0x2C: " ", 0x2D: "-", 0x2E: "=", 0x2F: "[", 0x30: "]", 0x31: "\\", 0x33: ";", 0x34: "'", 0x35: "`", 0x36: ",", 0x37: ".", 0x38: "/"][code] ?? typed
    }
}

/// Notes the modifiers of every event.
final class AppWindow: UIWindow {
    private static let logs = ProcessInfo.processInfo.environment["SUNDERSTONE_LOG"] != nil
    override func sendEvent(_ event: UIEvent) {
        Keys.held = event.modifierFlags
        if Self.logs { NSLog("event \(event.type.rawValue) flags \(event.modifierFlags.rawValue)") }
        super.sendEvent(event)
    }
}
