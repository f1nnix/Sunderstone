// The open note: the editor on the core's text. The core keeps the text it
// was given, saves it, and merges what other programs write; this hands the
// editor's text over after a pause and takes new versions in.

import SunderstoneBlockEditor
import SunderstoneBlocks
import SunderstoneRust
import UIKit

final class NoteViewController: UIViewController, StoreObserver {
    let editor = BlockEditorView(style: Store.shared.style)
    private let store = Store.shared!
    let page = UIView()
    private let source = SourceView()
    private(set) lazy var base: BaseView = {
        let b = BaseView()
        b.isHidden = true
        b.onOpen = { [store] in store.openFromBase($0, newTab: $1) }
        view.insertSubview(b, aboveSubview: page)
        return b
    }()
    /// Any other file, in the same place.
    private(set) lazy var file: FilePane = {
        let f = FilePane()
        f.isHidden = true
        view.insertSubview(f, aboveSubview: page)
        return f
    }()
    let tabs = TabStrip()
    let banner = BannerView()
    let find = FindBar()
    private let top = UIView()
    private let empty = UIStackView()
    private let emptyText = Kit.label(.row, .label)
    private lazy var back = IconButton("chevron.left", tr("Назад")) { Commands.run("go.back") }
    private lazy var forward = IconButton("chevron.right", tr("Вперёд")) { Commands.run("go.forward") }
    private lazy var side = IconButton("sidebar.left", tr("Папки и список")) { Commands.run("view.list") }
    private lazy var search = IconButton("magnifyingglass", tr("Поиск")) { Commands.run("go.search") }
    private lazy var new = IconButton("square.and.pencil", tr("Новая заметка")) { Commands.run("file.new-note") }
    private lazy var more = IconButton("sidebar.right", tr("Содержание, ссылки, свойства")) { Commands.run("view.inspector") }

    /// The note in the editor, and the versions of the core's text: the one
    /// the editor's text comes from, and the last one looked at.
    private(set) var shown: (id: UInt64, path: String)?
    private var seen: UInt64 = 0
    private var observed: UInt64 = 0
    private var dirty = false
    private var handing: Task<Void, Never>?
    private var requests: Set<UInt64> = []
    private var request: UInt64 = 0
    /// Notes shown before, with their undo steps.
    private var kept: [String: BlockDocument] = [:]
    private var order: [String] = []
    private(set) var isSource = false
    /// Where the bar starts: past the window's buttons when nothing is on its left.
    var leading: CGFloat = 0 { didSet { view.setNeedsLayout() } }
    var showsSide = false { didSet { side.isHidden = !showsSide; view.setNeedsLayout() } }
    /// The text or the place in it changed: for the panel on the right.
    var onText: () -> Void = {}
    var onPlace: () -> Void = {}
    /// How long opening took (for measurements).
    private(set) var openTime = 0.0
    /// What the note in the editor is called, as far as the editor was told.
    private var called = ""
    /// Its next name, asked of the core.
    private var renaming: (to: String, until: Task<Void, Never>)?
    /// On a phone: the name in the bar, when the one in the text is out of sight.
    private let barName = Kit.label(.bar, .label)
    /// The note that is on its way gets the caret.
    private var takesFocus = false
    /// The editor has a private note without its text.
    private(set) var isClosed = false
    /// They are all there is to see of a locked note.
    private var showsProperties: Bool { store.prefs.showsProperties || isClosed }
    /// What stands in place of that text, and what it was last told of.
    private(set) lazy var locked: LockedView = {
        let v = LockedView()
        v.onFinger = { [weak self] in self?.unlock() }
        v.onText = { [weak self] in self?.unlock(with: $0) }
        v.onCode = { [weak self] in
            self?.locked.show(.code)
            self?.locked.focus()
        }
        return v
    }()
    private var lockSeen: (id: UInt64, version: UInt64, refusals: UInt64)?
    /// The system is asking for the finger.
    private var isAsking = false
    /// The code that was typed: kept on this device if it opens the note.
    private var typed: LockKeys?
    /// This note is to be opened as soon as it's shown.
    private var opensNext: String?

    /// The keyboard comes to what is seen here, never to a note under a file.
    func takeFocus() {
        if !Kit.phone, let path = store.file {
            if Store.isBase(path) { base.focus() } else { file.file?.focus() }
            return
        }
        guard shown != nil else { return }
        if isClosed, locked.field != nil { locked.focus() } else if isSource { source.becomeFirstResponder() } else { editor.focus() }
    }

    var isFocused: Bool { editor.isActive || locked.field?.isFirstResponder == true || source.isFirstResponder || base.isFocused }

    func focus(on path: String?) {
        guard !Kit.phone, !isSource else { return }
        if let path, shown?.path == path { editor.focus() } else { takesFocus = true }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        page.addSubview(editor)
        view.addSubview(page)
        page.clipsToBounds = true
        source.isHidden = true
        page.addSubview(source)
        empty.axis = .vertical
        empty.alignment = .center
        empty.spacing = 12
        empty.addArrangedSubview(emptyText)
        view.addSubview(empty)
        view.addSubview(tabs)
        view.addSubview(banner)
        view.addSubview(find)
        if Kit.phone {
            top.isUserInteractionEnabled = false
            setUpPhone()
        } else {
            view.addSubview(top)
            for v in [side, back, forward, search, new, more] as [UIView] { top.addSubview(v) }
        }
        find.editor = editor
        find.onClose = { [weak self] in
            self?.makeRoom()
            self?.editor.focus()
        }
        banner.onAction = { [weak self] action in
            guard let self, let shown else { return }
            handOver()
            store.send(.editor(note: shown.id, input: .banner(action: action)))
        }
        source.onChange = { [weak self] in self?.changed() }
        source.onName = { [weak self] in self?.startRenaming() }
        setUpEditor()
        store.flush = { [weak self] in self?.flush() }
        store.observe(self)
        storeChanged([.look, .window, .vault])
        NotificationCenter.default.addObserver(self, selector: #selector(keyboard(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    }

    private func setUpEditor() {
        let core = store.core
        editor.foldsNotes = store.prefs.foldsNotes
        editor.noteNames = { core.completeLinks(query: $0, limit: 8).map(\.name) }
        editor.onChange = { [weak self] in self?.changed() }
        editor.onMove = { [weak self] in self?.onPlace() }
        editor.onTitle = { [weak self] in self?.rename(to: $0) }
        editor.onTitleShown = { [weak self] in self?.showBarName() }
        source.onNameShown = { [weak self] in self?.showBarName() }
        editor.onProperties = { Commands.show(inspector: .properties) }
        editor.onUnlock = { [weak self] in self?.unlock() }
        editor.onOpen = { [weak self] link, newTab in
            guard let self else { return }
            switch link {
            case .note(let target): store.openLink(target, newTab: newTab)
            case .url(let s): if let u = URL(string: s) ?? s.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init) { UIApplication.shared.open(u) }
            case .tag(let t):
                store.prefs.local.source = .tag(t)
                store.tell(.list)
                Commands.showList()
            }
        }
        editor.onAttach = { [weak self] items in
            guard let self, let shown else { return }
            request += 1
            requests.insert(request)
            let list: [AttachItem] = items.map { item in
                switch item {
                case .file(let u): .file(path: u.path(percentEncoded: false))
                case .image(let d, let ext): .image(bytes: d, ext: ext)
                }
            }
            store.send(.editor(note: shown.id, input: .attach(request: request, items: list)))
        }
    }

    // MARK: Coming and going, on a phone

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if Kit.phone { editor.isResting = true }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if Kit.phone { DispatchQueue.main.async { self.editor.isResting = false } }
    }

    // MARK: Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let b = view.bounds
        var y: CGFloat = 0
        if Kit.phone {
            y = view.safeAreaInsets.top
        } else {
            top.frame = CGRect(x: 0, y: 0, width: b.width, height: Kit.bar)
            var x: CGFloat = 8 + leading
            for v in [side, back, forward] where !v.isHidden {
                v.frame.origin = CGPoint(x: x, y: Kit.barTop)
                x += 30
            }
            more.frame.origin = CGPoint(x: b.width - 36, y: Kit.barTop)
            new.frame.origin = CGPoint(x: b.width - 66, y: Kit.barTop)
            search.frame.origin = CGPoint(x: b.width - 96, y: Kit.barTop)
            y = Kit.bar
        }
        room = strips
        for (s, h) in zip([tabs, find, banner], room) where h > 0 {
            s.place(CGRect(x: 0, y: y, width: b.width, height: h))
            y += h
        }
        // On a phone the text goes under the bars.
        let under = Kit.phone && room == [0, 0, 0]
        let f = CGRect(x: 0, y: under ? 0 : y, width: b.width, height: b.height - (under ? 0 : y))
        if page.frame != f { page.frame = f }
        if editor.frame != page.bounds { editor.frame = page.bounds }
        source.frame = page.bounds
        if let path = store.file {
            let f = CGRect(x: 0, y: Kit.bar + room[0], width: b.width, height: b.height - Kit.bar - room[0])
            if Store.isBase(path) { base.frame = f } else { file.frame = f }
        }
        let size = empty.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        empty.frame = CGRect(x: (b.width - size.width) / 2, y: b.height * 0.4 - size.height / 2, width: size.width, height: size.height)
    }

    /// How high each strip over the text wants to be, and how high it was
    /// when the text got its place.
    private var strips: [CGFloat] { [tabs.isShown ? TabStrip.height : 0, find.isShown ? find.wanted(view.bounds.width) : 0, banner.isShown ? banner.wanted(view.bounds.width) : 0] }
    private var room: [CGFloat] = [0, 0, 0]

    /// A strip came or went: the text is seen moving.
    private func makeRoom() {
        guard view.window != nil, strips != room else { return view.setNeedsLayout() }
        Kit.move {
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
        }
    }

    // MARK: State

    func storeChanged(_ what: Store.Change) {
        if what.contains(.look) {
            let s = store.style
            view.backgroundColor = s.host
            page.backgroundColor = s.host
            if editor.style.theme != s.theme || editor.style.bodySize != s.bodySize || editor.style.scale != s.scale { editor.style = s }
            for b in [side, back, forward, search, new, more] { b.colors(s) }
            barName.textColor = s.text
            emptyText.textColor = s.faint
            tabs.colors(s)
            banner.colors(s)
            find.colors(s)
            source.colors(s)
            locked.colors(s)
            view.setNeedsLayout()
        }
        if what.contains(.settings), editor.document.showsFrontmatter != showsProperties {
            editor.showProperties(showsProperties)
            for d in kept.values { _ = d.showFrontmatter(store.prefs.showsProperties) }
        }
        if what.contains(.settings), editor.foldsNotes != store.prefs.foldsNotes {
            editor.foldsNotes = store.prefs.foldsNotes
            editor.changeFoldStart()
            for d in kept.values { d.changeStart(all: store.prefs.foldsNotes) }
        }
        if !what.isDisjoint(with: [.window, .vault]) { apply() }
        if what.contains(.files) {
            editor.lookAgain()
            // Of a note that was locked meanwhile nothing stays.
            for p in kept.keys where store.core.notePrivate(path: p) == false { forget(p) }
        }
    }

    private func apply() {
        guard store.snapshot.ready else { return }
        let w = store.window
        back.isEnabled = store.canGoBack
        forward.isEnabled = store.file == nil && w?.canGoForward ?? false
        more.isOn = store.prefs.showsInspector && !Kit.phone
        let baseName = store.file.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
        if store.tabs.count < 2 || Kit.phone { tabs.go() } else if !tabs.isShown {
            tabs.come()
            // The tabs go to their places in it.
            tabs.place(CGRect(x: 0, y: Kit.bar, width: view.bounds.width, height: TabStrip.height))
        }
        tabs.show(store.tabs.map { ($0.id, $0.id == w?.id && baseName != nil ? baseName! : $0.note?.title ?? tr("Новая вкладка")) }, active: w?.id)
        defer { makeRoom() }
        if let path = store.file {
            // The note stays under it as it was.
            let writing = editor.isActive || source.isFirstResponder
            if writing {
                editor.rest()
                source.resignFirstResponder()
            }
            if find.isShown { find.close() }
            page.isHidden = true
            banner.show(nil)
            empty.isHidden = true
            title = baseName
            if Store.isBase(path) {
                if file.path != nil { file.close() }
                file.isHidden = true
                base.isHidden = false
                base.open(path, view: store.filePart)
                if writing { base.focus() }
            } else {
                if base.path != nil { base.close() }
                base.isHidden = true
                file.isHidden = false
                file.open(path, part: store.filePart)
            }
            return
        }
        if store.isPhone == false, base.path != nil {
            let focused = base.isFocused
            base.isHidden = true
            base.close()
            if focused { editor.focus() }
        }
        if store.isPhone == false, file.path != nil {
            file.isHidden = true
            file.close()
        }
        guard let note = w?.note else {
            if shown != nil {
                keep()
                shown = nil
                (isClosed, editor.isLocked, editor.foot) = (false, false, nil)
                editor.open(BlockDocument(text: ""), images: ImageStore { _ in nil })
                onText()
            }
            page.isHidden = true
            banner.show(nil)
            emptyText.text = store.root == nil ? "" : tr("Выберите заметку или создайте новую")
            empty.isHidden = false
            title = ""
            return
        }
        empty.isHidden = true
        page.isHidden = false
        title = note.title
        barName.text = note.title
        let closed = note.private?.open == false
        editor.isLocked = closed
        editor.readOnly = note.readOnly || closed
        if note.id != shown?.id {
            keep()
            show(note)
        } else {
            if let old = shown?.path, old != note.path {
                store.prefs.moved(old, to: note.path)
                shown?.path = note.path
            }
            take(name: note.title)
            if note.version != observed || closed != isClosed { moved(note) }
        }
        showLock(note)
        banner.show(note.banner)
        for a in note.attached where requests.contains(a.request) {
            requests.remove(a.request)
            if !a.text.isEmpty {
                editor.insert(a.text.trimmingCharacters(in: .newlines))
                changed()
            }
        }
        go()
    }

    /// Where a link, a search result or a new note wants to be.
    private func go() {
        guard let goal = store.goal, let shown, shown.path == store.note?.path, store.goalPath == nil || store.goalPath == shown.path, !isSource else { return }
        store.goal = nil
        switch goal {
        case .line(let n): editor.go(toLine: n)
        case .heading(let h): editor.go(toHeading: h)
        case .start: editor.startWriting()
        }
    }

    // MARK: Notes coming and going

    private func show(_ note: NoteSnapshot) {
        let start = CACurrentMediaTime()
        let text = store.core.noteText(note: note.id) ?? ""
        let document: BlockDocument
        isClosed = note.private?.open == false
        if isClosed {
            forget(note.path)
            leaveSource()
        }
        if let k = kept.removeValue(forKey: note.path) {
            document = k
            if document.text != text { _ = document.merge(text) }
            _ = document.setTitle(note.title)
            order.removeAll { $0 == note.path }
        } else {
            document = BlockDocument(text: text, title: note.title, showsFrontmatter: showsProperties)
        }
        shown = (note.id, note.path)
        called = note.title
        seen = note.version
        observed = note.version
        dirty = false
        let position = isClosed ? nil : store.prefs.local.places[note.path]
        // At the start the block that was left is picked, and the arrows go on from it.
        let active = editor.isActive || locked.field?.isFirstResponder == true || takesFocus || openTime == 0 && position?.block != nil
        takesFocus = false
        editor.open(document, images: images(note), at: position)
        if isSource { source.show(text, name: note.title) }
        openTime = CACurrentMediaTime() - start
        // On a phone the keyboard doesn't stay over another note.
        if Kit.phone { editor.giveKeyboardUp() } else if active { editor.focus() }
        if find.isShown { find.again() }
        onText()
    }

    /// The note that is leaving the editor: its place and its undo steps.
    private func keep() {
        guard let shown else { return }
        if dirty { handOver() }
        editor.finishTitle()
        // The file may be called otherwise by the time it's shown again.
        let path = renaming?.to ?? shown.path
        renaming?.until.cancel()
        renaming = nil
        guard !isClosed else { return }
        store.prefs.leave(path, at: editor.position)
        kept[path] = editor.document
        order.removeAll { $0 == path }
        order.append(path)
        if order.count > 12 { kept[order.removeFirst()] = nil }
    }

    private func forget(_ path: String) {
        kept[path] = nil
        order.removeAll { $0 == path }
    }

    private func images(_ note: NoteSnapshot) -> ImageStore {
        store.images(near: URL(filePath: note.absPath))
    }

    /// A new version of the text shown.
    private func moved(_ note: NoteSnapshot) {
        observed = note.version
        let known = !dirty && (note.kind == .load || seen == note.editsFrom)
        // It isn't for the text the editor has: the core merges the two.
        guard known else { return handOver() }
        let text = store.core.noteText(note: note.id) ?? "", closed = note.private?.open == false
        if closed != isClosed {
            isClosed = closed
            turn(note, text)
        } else {
            editor.merge(text)
            if isSource { source.take(text) }
        }
        seen = note.version
        dirty = false
        if note.kind == .edit { store.send(.editor(note: note.id, input: .applied(version: note.version))) }
        onText()
    }

    /// The text went, or came. Another document takes the place of the one in
    /// the editor: nothing in it leads back to the text that was.
    private func turn(_ note: NoteSnapshot, _ text: String) {
        if isClosed {
            leaveSource()
            if find.isShown { find.close() }
        }
        let document = BlockDocument(text: text, title: note.title, showsFrontmatter: showsProperties)
        let active = isFocused, position = isClosed ? nil : store.prefs.local.places[note.path]
        Kit.redraw(editor) { self.editor.open(document, images: self.images(note), at: position) }
        if Kit.phone { view.endEditing(true) } else if active { editor.focus() }
    }

    var text: String { isSource ? source.text : editor.document.text }

    private func changed() {
        let first = !dirty
        dirty = true
        if first {
            // The core hears of it a turn later: it may be its own edit.
            DispatchQueue.main.async { [weak self] in
                guard let self, dirty, let shown else { return }
                store.send(.editor(note: shown.id, input: .edited))
            }
        }
        handing?.cancel()
        handing = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            if !Task.isCancelled { self?.handOver() }
        }
        onText()
    }

    private func handOver() {
        handing?.cancel()
        guard dirty, let shown else { return }
        dirty = false
        store.send(.editor(note: shown.id, input: .textChanged(text: text, seen: seen)))
    }

    func flush() {
        handOver()
        // Nobody wants a note without a name because of a look at another app.
        if !editor.isNaming || !Commands.fileName(editor.title).isEmpty { editor.finishTitle() }
        if let shown, !isClosed { store.prefs.leave(renaming?.to ?? shown.path, at: editor.position) }
    }

    // MARK: The file as it is

    /// A locked note has no source to show.
    private func leaveSource() {
        guard isSource else { return }
        isSource = false
        source.isHidden = true
        source.text = ""
        editor.isHidden = false
        showBarName()
    }

    func toggleSource() {
        guard shown != nil, !isClosed else { return }
        if isSource {
            let text = source.text ?? ""
            isSource = false
            source.isHidden = true
            editor.isHidden = false
            editor.merge(text)
            editor.focus()
        } else {
            editor.finishTitle()
            editor.rest()
            isSource = true
            source.show(editor.document.text, name: editor.title)
            source.isHidden = false
            editor.isHidden = true
            source.becomeFirstResponder()
        }
        find.go()
        makeRoom()
        showBarName()
        onText()
    }

    // MARK: A private note

    /// What stands in place of the text, as the core has it.
    private func showLock(_ note: NoteSnapshot) {
        guard let p = note.private, !p.open else {
            let opened = lockSeen?.id == note.id
            lockSeen = nil
            guard editor.foot != nil else { return }
            editor.foot = nil
            locked.empty()
            if opened {
                keepTyped()
                if !Kit.phone { editor.focus() }
            }
            return
        }
        if lockSeen?.id != note.id || lockSeen?.version != note.version {
            if lockSeen?.id != note.id {
                locked.empty()
                typed = nil
            }
            lockSeen = (note.id, note.version, p.refusals)
            face(p)
        }
        if editor.foot == nil { editor.foot = locked }
        locked.work(p.busy || isAsking)
        if let seen = lockSeen?.refusals, p.refusals > seen, !p.busy {
            lockSeen?.refusals = p.refusals
            refused(p)
        }
        if opensNext == note.path {
            opensNext = nil
            // The note is seen first.
            DispatchQueue.main.async { self.unlock() }
        }
    }

    private func face(_ p: PrivateNote) {
        switch p.kind {
        case .password: locked.show(.password)
        case .key:
            if let r = store.locks.reader, store.locks.hasAny { return locked.show(.finger(r)) }
            locked.show(.code)
            if store.locks.reader != nil { locked.say(tr("Ключа от этой заметки здесь ещё нет. Введите код один раз.")) }
        case .other: locked.show(.shut(tr("Заметку зашифровала другая программа, своим способом. Здесь её не открыть.")))
        }
    }

    private func refused(_ p: PrivateNote) {
        typed = nil
        switch p.refused {
        case .wrong, nil:
            switch locked.face {
            case .password: locked.say(tr("Пароль не подошёл"), shake: true)
            case .code: locked.say(tr("Код от другого ключа"), shake: true)
            default:
                locked.show(.code)
                locked.say(tr("Ключа от этой заметки здесь ещё нет. Введите код один раз."))
            }
            locked.focus()
        case .damaged: locked.show(.shut(tr("Зашифрованный текст в файле повреждён. Прежняя версия файла могла остаться в резервной копии.")))
        case .unknown: locked.show(.shut(tr("Заметку зашифровала другая программа, своим способом. Здесь её не открыть.")))
        }
    }

    /// Opens the note shown: by the finger, or with the field that is there.
    func unlock() {
        guard let note = store.note, note.id == shown?.id, let p = note.private, !p.open, !p.busy, !isAsking else { return }
        guard case .finger = locked.face else { return locked.focus() }
        isAsking = true
        locked.say(nil)
        locked.work(true)
        Task {
            let answer: Result<[String: String], Locks.Fault>
            do throws(Locks.Fault) { answer = .success(try await store.locks.codes(tr("открыть приватную заметку"))) } catch { answer = .failure(error) }
            isAsking = false
            guard let now = store.note, now.id == note.id, now.private?.open == false else { return }
            switch answer {
            case .success(let codes): store.lock(.open(path: now.path, with: .keys(codes: Array(codes.values))))
            case .failure(let fault):
                locked.work(false)
                if case .changed = fault { locked.show(.code) } else { locked.offersCode = true }
                locked.say(fault.text)
                if case .changed = fault { locked.focus() }
            }
        }
    }

    /// As soon as it's shown.
    func unlock(next path: String) { if isClosed, shown?.path == path { unlock() } else { opensNext = path } }

    /// With what was typed.
    private func unlock(with text: String) {
        guard let shown, isClosed else { return }
        guard locked.face == .code else { return store.lock(.open(path: shown.path, with: .password(password: text))) }
        guard let keys = lockKeys(code: text) else { return locked.say(tr("Это не код восстановления: он начинается с AGE-SECRET-KEY-1"), shake: true) }
        typed = keys
        store.lock(.open(path: shown.path, with: .keys(codes: [keys.code])))
    }

    /// The code opened the note: from now on the finger is enough.
    private func keepTyped() {
        guard let keys = typed else { return }
        typed = nil
        guard let r = store.locks.reader, (try? store.locks.keep(keys)) != nil else { return }
        if store.locks.folderKey == nil { store.locks.folderKey = keys.publicKey }
        Commands.main?.say(tr("Теперь заметки этой папки открывает \(r.name)"))
    }

    // MARK: Finding

    func showFind(replace: Bool) {
        guard shown != nil, !isSource, !isClosed else { return }
        find.open(replace: replace)
        makeRoom()
    }

    func findNext(_ by: Int) { if !find.isShown { showFind(replace: false) } else { editor.findNext(by); find.count() } }

    // MARK: The name

    var isNaming: Bool { !isSource && editor.isNaming }

    /// The name is the first block of the text: the caret goes there.
    func startRenaming() {
        guard shown != nil, store.file == nil || Kit.phone else { return }
        if isSource { toggleSource() }
        editor.editTitle()
    }

    /// The user is done with the name. The file is renamed by its path, so
    /// another note coming meanwhile changes nothing.
    private func rename(to new: String) {
        guard let shown else { return }
        if dirty { handOver() }
        // Renamed again before the first time is done: from there on.
        let from = renaming?.to ?? shown.path
        renaming?.until.cancel()
        renaming = nil
        guard let to = Commands.rename(from, to: new) else { return editor.setTitle(called) }
        renaming = (to, Task { [weak self] in
            // The core said why it couldn't.
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self else { return }
            renaming = nil
            if !editor.isNaming { editor.setTitle(called) }
        })
    }

    /// What the file is called now goes over the text.
    private func take(name new: String) {
        guard new != called else { return }
        called = new
        renaming?.until.cancel()
        renaming = nil
        source.name = new
        editor.setTitle(new)
    }

    // MARK: On a phone

    private func setUpPhone() {
        let menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in done(self?.phoneMenu() ?? []) }])
        navigationItem.rightBarButtonItems = [UIBarButtonItem(title: tr("Действия с заметкой"), image: UIImage(systemName: "ellipsis"), menu: menu)]
        navigationItem.largeTitleDisplayMode = .never
        barName.alpha = 0
        barName.lineBreakMode = .byTruncatingTail
        // In a box: the bar sets the opacity of the view it's given itself.
        navigationItem.titleView = UIStackView(arrangedSubviews: [barName])
    }

    private func showBarName() {
        guard Kit.phone else { return }
        let on = isSource ? !source.showsName : !editor.showsTitle
        barName.isAccessibilityElement = on
        Kit.fade(on ? Motion.appear : Motion.fade) { self.barName.alpha = on ? 1 : 0 }
    }

    private func phoneMenu() -> [UIMenuElement] {
        func a(_ title: String, _ icon: String, _ id: String) -> UIAction { UIAction(title: title, image: UIImage(systemName: icon)) { _ in Commands.run(id) } }
        return [
            UIMenu(options: .displayInline, children: [a(tr("Содержание"), "list.bullet.indent", "view.outline"), a(tr("Ссылки сюда"), "link", "view.backlinks"), a(tr("Свойства"), "tag", "view.properties")]),
            UIMenu(options: .displayInline, children: [a(tr("Найти в заметке"), "magnifyingglass", "edit.find"), a(isSource ? tr("Блоки") : tr("Исходный Markdown"), "curlybraces", "view.source")]),
            UIMenu(options: .displayInline, children: foldMenu.map { [$0] } ?? []),
            UIMenu(options: .displayInline, children: store.note.map { Commands.lockMenu($0.path, $0.private?.open) } ?? []),
            UIMenu(options: .displayInline, children: [
                a(tr("Переименовать"), "pencil", "file.rename"), a(tr("Переместить…"), "folder", "file.move"),
                UIAction(title: tr("Поделиться…"), image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in self?.share() },
                UIAction(title: tr("Убрать в корзину"), image: UIImage(systemName: "trash"), attributes: .destructive) { _ in Commands.run("file.trash") },
            ]),
        ]
    }

    /// Folding the whole note; what is of one block is in the block's menu.
    private var foldMenu: UIMenu? {
        let list = Commands.all.filter { $0.menu == .fold && $0.part > 0 && $0.enabled() }
        guard !list.isEmpty else { return nil }
        return UIMenu(title: tr("Сворачивание"), image: UIImage(systemName: "chevron.down.square"), children: Dictionary(grouping: list, by: \.part).sorted { $0.key < $1.key }.map { part in
            UIMenu(options: .displayInline, children: part.value.map { c in UIAction(title: c.title, image: UIImage(systemName: c.icon)) { _ in Commands.run(c.id) } })
        })
    }

    private func share() {
        guard store.note != nil else { return }
        flush()
        // A file that is being renamed is shared by its new name.
        guard renaming == nil else { return DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.shareFile() } }
        shareFile()
    }

    private func shareFile() {
        guard let note = store.note else { return }
        let s = UIActivityViewController(activityItems: [URL(filePath: note.absPath)], applicationActivities: nil)
        s.popoverPresentationController?.barButtonItem = navigationItem.rightBarButtonItem
        present(s, animated: true)
    }

    @objc private func keyboard(_ n: Notification) {
        guard let end = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, let window = view.window else { return }
        let covered = max(0, page.convert(page.bounds, to: window).maxY - window.convert(end, from: window.screen.coordinateSpace).minY - view.safeAreaInsets.bottom)
        for v in [editor, source] as [UIScrollView] {
            v.contentInset.bottom = covered
            v.verticalScrollIndicatorInsets.bottom = covered
        }
        if isClosed {
            Kit.move {
                self.editor.setNeedsLayout()
                self.editor.layoutIfNeeded()
            }
        }
    }
}

/// The note as it is in the file, with its marks.
final class SourceView: UITextView, UITextViewDelegate {
    var onChange: () -> Void = {}
    /// The note's name was clicked: it's written among the blocks.
    var onName: () -> Void = {}
    /// The name went out of sight, or came back.
    var onNameShown: () -> Void = {}
    private(set) var showsName = true
    private let title = Kit.label(.row, .label)
    /// The space over the name, the same as in the editor: it doesn't move.
    private var above: CGFloat = 0
    var name = "" { didSet { title.text = name; setNeedsLayout() } }

    init() {
        super.init(frame: .zero, textContainer: nil)
        delegate = self
        alwaysBounceVertical = true
        if !Kit.phone { contentInsetAdjustmentBehavior = .never }
        smartQuotesType = .no
        smartDashesType = .no
        autocapitalizationType = .none
        focusEffect = nil
        title.numberOfLines = 0
        title.isUserInteractionEnabled = true
        title.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        addSubview(title)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func tapped() { onName() }

    func colors(_ s: EditorStyle) {
        title.face = { s.titleFont }
        above = s.topMargin
        title.textColor = s.titleColor
        font = .monospacedSystemFont(ofSize: s.codeSize, weight: .regular)
        textColor = s.text
        tintColor = s.accent
        backgroundColor = s.host
    }

    func show(_ t: String, name: String) {
        self.name = name
        text = t
        setContentOffset(CGPoint(x: 0, y: -adjustedContentInset.top), animated: false)
        selectedRange = NSRange(location: 0, length: 0)
    }

    /// Text from outside, the caret where it was.
    func take(_ t: String) {
        guard t != text else { return }
        let r = selectedRange, y = contentOffset
        text = t
        selectedRange = NSRange(location: min(r.location, (t as NSString).length), length: 0)
        contentOffset = y
    }

    func textViewDidChange(_ v: UITextView) { onChange() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = max(20, (bounds.width - 720) / 2)
        let w = bounds.width - 2 * side - 10, h = title.sizeThatFits(CGSize(width: w, height: 1000)).height.rounded(.up)
        title.frame = CGRect(x: side + 5, y: above, width: w, height: h)
        let i = UIEdgeInsets(top: title.frame.maxY + 16, left: side, bottom: 120, right: side)
        if textContainerInset != i { textContainerInset = i }
        lookAtName()
    }

    func scrollViewDidScroll(_ v: UIScrollView) { lookAtName() }

    private func lookAtName() {
        let on = title.frame.maxY - 4 > contentOffset.y + adjustedContentInset.top
        guard on != showsName else { return }
        showsName = on
        onNameShown()
    }
}

// MARK: - Tabs

final class TabStrip: Strip {
    static var height: CGFloat { max(32, Kit.sized(32)) }
    private var tabs: [(id: UInt64, title: String)] = []
    private var views: [UInt64: TabView] = [:]
    private var active: UInt64?
    private var style = Store.shared.style
    private let line = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(line)
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError() }

    func colors(_ s: EditorStyle) {
        style = s
        line.backgroundColor = s.line
        for v in views.values { v.colors(s) }
    }

    func show(_ list: [(UInt64, String)], active: UInt64?) {
        tabs = list.map { (id: $0.0, title: $0.1) }
        self.active = active
        for (id, v) in views where !tabs.contains(where: { $0.id == id }) {
            views[id] = nil
            Kit.fade { v.alpha = 0 } done: { v.removeFromSuperview() }
        }
        for t in tabs {
            let fresh = views[t.id] == nil
            let v = views[t.id] ?? TabView(id: t.id)
            if fresh {
                views[t.id] = v
                v.colors(style)
                addSubview(v)
                v.frame = place(tabs.count - 1)
                v.alpha = 0
            }
            v.title.text = t.title
            v.isActive = t.id == active
        }
        Kit.move {
            self.setNeedsLayout()
            self.layoutIfNeeded()
            for v in self.views.values { v.alpha = 1 }
        }
    }

    private func place(_ i: Int) -> CGRect {
        let w = min(200, (bounds.width - 12) / CGFloat(max(1, tabs.count)))
        return CGRect(x: 6 + CGFloat(i) * w, y: 2, width: w - 4, height: Self.height - 6)
    }

    override func layoutSubviews() {
        line.frame = CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)
        for (i, t) in tabs.enumerated() { views[t.id]?.frame = place(i) }
    }
}

final class TabView: UIView {
    let title = Kit.label(.rowSmall, .label)
    private let id: UInt64
    private var style = Store.shared.style
    private lazy var close = IconButton("xmark", tr("Закрыть вкладку"), Kit.smallIcon) { [id] in Store.shared.close(tab: id) }
    var isActive = false { didSet { if isActive != oldValue { shade() } } }
    private var over = false { didSet { if over != oldValue { shade() } } }

    init(id: UInt64) {
        self.id = id
        super.init(frame: .zero)
        layer.round(Corner.control)
        title.textAlignment = .center
        addSubview(title)
        addSubview(close)
        close.alpha = 0
        isAccessibilityElement = false
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap)))
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover)))
    }

    required init?(coder: NSCoder) { fatalError() }

    func colors(_ s: EditorStyle) {
        style = s
        close.colors(s)
        shade()
    }

    private func shade() {
        let color = isActive ? style.row : over ? style.over : .clear, ink = isActive ? style.text : style.dim
        Kit.fade(Motion.shade) {
            self.backgroundColor = color
            self.close.alpha = self.over ? 1 : 0
        }
        if title.textColor != ink { Kit.fade(Motion.shade, title) { self.title.textColor = ink } }
    }

    @objc private func tap() { Store.shared.select(tab: id) }
    @objc private func hover(_ g: UIHoverGestureRecognizer) { over = g.state == .began || g.state == .changed }

    override func layoutSubviews() {
        close.frame = CGRect(x: 4, y: (bounds.height - 18) / 2, width: 18, height: 18)
        title.frame = CGRect(x: 24, y: 0, width: max(0, bounds.width - 48), height: bounds.height)
    }
}

// MARK: - What the core says about the note

final class BannerView: Strip {
    var onAction: (BannerAction) -> Void = { _ in }
    private let text = Kit.label(.rowSmall, .label)
    private let icon = UIImageView()
    private var buttons: [UIButton] = []
    private var now: Banner?
    private var style = Store.shared.style

    override init(frame: CGRect) {
        super.init(frame: frame)
        text.numberOfLines = 0
        icon.contentMode = .center
        addSubview(text)
        addSubview(icon)
    }

    required init?(coder: NSCoder) { fatalError() }

    func colors(_ s: EditorStyle) {
        style = s
        backgroundColor = s.fill
        text.textColor = s.text
        icon.tintColor = s.dim
        for b in buttons {
            b.tintColor = s.accent
            b.titleLabel?.font = .rowSmall
        }
        setNeedsLayout()
    }

    func show(_ b: Banner?) {
        guard b != now else { return }
        now = b
        guard let b else { return go() }
        text.text = Strings.banner(b.message)
        icon.image = Kit.symbol(b.symbol == .trash ? "trash" : b.symbol == .lock ? "lock" : "exclamationmark.triangle")
        buttons.forEach { $0.removeFromSuperview() }
        buttons = b.buttons.map { item in
            let v = UIButton(type: .system, primaryAction: UIAction(title: Strings.button(item.action)) { [weak self] _ in self?.onAction(item.action) })
            v.preferredBehavioralStyle = .pad
            v.titleLabel?.font = .rowSmall
            v.tintColor = style.accent
            addSubview(v)
            return v
        }
        setNeedsLayout()
        come()
    }

    private var side: CGFloat { buttons.reduce(0) { $0 + $1.intrinsicContentSize.width + 14 } }
    private var high: CGFloat { max(24, Kit.sized(24)) }

    func wanted(_ width: CGFloat) -> CGFloat {
        let own = width - 44 - 16
        let one = own - side
        let narrow = one < 200
        return text.sizeThatFits(CGSize(width: narrow ? own : one, height: 400)).height + 16 + (narrow ? high + 6 : 0)
    }

    override func layoutSubviews() {
        let own = bounds.width - 44 - 16, narrow = own - side < 200
        let h = text.sizeThatFits(CGSize(width: narrow ? own : own - side, height: 400)).height
        icon.frame = CGRect(x: 14, y: 8, width: 20, height: min(h, 18))
        text.frame = CGRect(x: 44, y: 8, width: narrow ? own : own - side, height: h)
        var x = narrow ? 44 : bounds.width - 16 - side + 14
        for b in buttons {
            let w = b.intrinsicContentSize.width
            b.frame = CGRect(x: x, y: narrow ? h + 12 : (bounds.height - high) / 2, width: w, height: high)
            x += w + 14
        }
    }
}

// MARK: - Finding in the note

final class FindBar: Strip, UITextFieldDelegate {
    weak var editor: BlockEditorView?
    var onClose: () -> Void = {}
    private let field = Field(tr("Найти в заметке"))
    private let other = Field(tr("Заменить на"))
    private let number = Kit.label(.rowSmall, .label)
    private lazy var up = IconButton("chevron.up", tr("Предыдущее")) { [weak self] in self?.step(-1) }
    private lazy var down = IconButton("chevron.down", tr("Следующее")) { [weak self] in self?.step(1) }
    private lazy var shut = IconButton("xmark", tr("Закрыть")) { [weak self] in self?.close() }
    private lazy var one = Self.text(tr("Заменить")) { [weak self] in self?.replace(all: false) }
    private lazy var all = Self.text(tr("Заменить все")) { [weak self] in self?.replace(all: true) }
    private let line = UIView()
    /// The second line, for replacing.
    private var replacing = false {
        didSet {
            guard replacing != oldValue else { return }
            for v in [other, one, all] as [UIView] {
                v.isHidden = false
                Kit.fade(replacing ? Motion.appear : Motion.fade) { v.alpha = self.replacing ? 1 : 0 } done: { v.isHidden = !self.replacing }
            }
        }
    }
    func wanted(_ width: CGFloat) -> CGFloat { CGFloat(replacing ? tight(width) ? 3 : 2 : 1) * (high + 8) + 4 }
    /// Of a field.
    private var high: CGFloat { max(26, Kit.sized(26)) }
    /// How much the buttons leave of their line.
    private func left(_ width: CGFloat) -> CGFloat { width - one.intrinsicContentSize.width - all.intrinsicContentSize.width - 50 }
    /// With large text the buttons go under the field.
    private func tight(_ width: CGFloat) -> Bool { left(width) < 110 }

    override init(frame: CGRect) {
        super.init(frame: frame)
        number.textAlignment = .right
        for f in [field, other] {
            f.delegate = self
            f.onEscape = { [weak self] in self?.close() }
        }
        field.addTarget(self, action: #selector(typed), for: .editingChanged)
        for v in [field, other, number, up, down, shut, one, all, line] as [UIView] { addSubview(v) }
        for v in [other, one, all] as [UIView] {
            v.isHidden = true
            v.alpha = 0
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func text(_ title: String, _ run: @escaping () -> Void) -> UIButton {
        let b = UIButton(type: .system, primaryAction: UIAction(title: title) { _ in run() })
        b.preferredBehavioralStyle = .pad
        b.titleLabel?.font = .rowSmall
        return b
    }

    func colors(_ s: EditorStyle) {
        backgroundColor = s.host
        line.backgroundColor = s.line
        number.textColor = s.dim
        for f in [field, other] { f.colors(s) }
        for b in [up, down, shut] { b.colors(s) }
        for b in [one, all] {
            b.tintColor = s.accent
            b.titleLabel?.font = .rowSmall
        }
        setNeedsLayout()
    }

    func open(replace: Bool) {
        replacing = replace
        come()
        setNeedsLayout()
        field.becomeFirstResponder()
        field.selectAll(nil)
        again()
    }

    func again() {
        editor?.find(field.text ?? "")
        count()
    }

    func count() {
        guard let e = editor, !(field.text ?? "").isEmpty else {
            number.text = ""
            return
        }
        number.text = e.foundCount == 0 ? tr("нет · найдено") : tr("\(e.foundNumber) из \(e.foundCount)")
    }

    private func step(_ by: Int) {
        editor?.findNext(by)
        count()
    }

    private func replace(all: Bool) {
        editor?.replaceFound(with: other.text ?? "", all: all)
        count()
    }

    func close() {
        guard isShown else { return }
        go()
        editor?.endFind()
        onClose()
    }

    @objc private func typed() { again() }

    func textFieldShouldReturn(_ f: UITextField) -> Bool {
        if f === other { replace(all: false) } else { step(Keys.held.contains(.shift) ? -1 : 1) }
        return false
    }

    override func layoutSubviews() {
        let b = bounds, size = Kit.button, h = high, y = h / 2 + 6 - size.height / 2, count = Kit.sized(70), below = h + 14
        // On a phone the buttons are larger, and stand side by side.
        let w = min(b.width - (Kit.phone ? 20 + 3 * size.width : 140), 420)
        field.frame = CGRect(x: 12, y: 6, width: w, height: h)
        number.frame = CGRect(x: field.frame.maxX - count - 8, y: 6, width: count, height: h)
        number.isHidden = w < count + 100
        bringSubviewToFront(number)
        up.frame.origin = CGPoint(x: field.frame.maxX + 6, y: y)
        down.frame.origin = CGPoint(x: up.frame.maxX, y: y)
        shut.frame.origin = CGPoint(x: b.width - size.width - (Kit.phone ? 2 : 8), y: y)
        let tight = tight(b.width), row = tight ? below + h + 8 : below
        other.frame = CGRect(x: 12, y: below, width: tight ? b.width - 24 : min(w, left(b.width)), height: h)
        one.frame = CGRect(x: tight ? 12 : other.frame.maxX + 10, y: row, width: one.intrinsicContentSize.width, height: h)
        all.frame = CGRect(x: one.frame.maxX + (tight ? 20 : 12), y: row, width: all.intrinsicContentSize.width, height: h)
        line.frame = CGRect(x: 0, y: b.height - 1, width: b.width, height: 1)
    }
}

/// A plain text field in the theme's colours.
final class Field: UITextField {
    var onEscape: () -> Void = {}
    var onArrow: ((Int) -> Void)?
    private let hint: String
    /// The shade is a view of its own: one given to the field itself is
    /// painted again by what the system puts into the field.
    private let back = UIView()

    init(_ hint: String, plain: Bool = false) {
        self.hint = hint
        super.init(frame: .zero)
        focusEffect = nil
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        accessibilityLabel = hint
        if !plain {
            back.layer.round(Corner.control)
            back.isUserInteractionEnabled = false
            insertSubview(back, at: 0)
            leftView = UIView(frame: CGRect(x: 0, y: 0, width: 8, height: 1))
            leftViewMode = .always
        }
        self.plain = plain
        font = face
    }
    private var plain = false
    /// The one of the search is a little larger.
    private var face: UIFont { plain ? Kit.font(Kit.phone ? 17 : 15) : .row }

    required init?(coder: NSCoder) { fatalError() }

    func colors(_ s: EditorStyle) {
        font = face
        textColor = s.text
        tintColor = s.accent
        back.backgroundColor = s.row
        attributedPlaceholder = NSAttributedString(string: hint, attributes: [.foregroundColor: s.faint])
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if !plain { back.frame = bounds }
    }

    override var keyCommands: [UIKeyCommand]? {
        func k(_ input: String, _ a: Selector) -> UIKeyCommand {
            let c = UIKeyCommand(input: input, modifierFlags: [], action: a)
            c.wantsPriorityOverSystemBehavior = true
            c.repeatBehavior = .repeatable
            return c
        }
        var keys = [k(UIKeyCommand.inputEscape, #selector(escape))]
        if onArrow != nil { keys += [k(UIKeyCommand.inputUpArrow, #selector(up)), k(UIKeyCommand.inputDownArrow, #selector(down))] }
        return keys
    }

    @objc private func escape() { onEscape() }
    @objc private func up() { onArrow?(-1) }
    @objc private func down() { onArrow?(1) }
}
