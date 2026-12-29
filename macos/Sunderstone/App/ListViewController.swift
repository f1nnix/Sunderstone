// The notes of the picked folder or tag: a name, a date and how the text
// starts.

import SunderstoneBlockEditor
import SunderstoneBlocks
import SunderstoneRust
import UIKit

final class ListViewController: UIViewController, StoreObserver, UITableViewDelegate, UITableViewDataSource, UITableViewDragDelegate {
    private let store = Store.shared!
    let table = RowTable()
    private let name = Kit.label(.rowBold, .label)
    private lazy var side = IconButton("sidebar.left", tr("Папки")) { Commands.run("view.folders") }
    private lazy var sort = IconButton("arrow.up.arrow.down", tr("Порядок"))
    private let empty = Kit.label(.row, .label)
    private(set) var rows: [NoteRow] = []
    private var pinned = 0
    private var source: Source?
    private var asked = false
    /// Where the bar starts: past the window's buttons when the folders are hidden.
    var leading: CGFloat = 0 { didSet { view.setNeedsLayout() } }
    var onOpen: () -> Void = {}
    var onRight: () -> Void = {}
    var onLeft: () -> Void = {}

    override func viewDidLoad() {
        super.viewDidLoad()
        table.dataSource = self
        table.delegate = self
        table.dragDelegate = self
        table.dragInteractionEnabled = true
        table.register(NoteCell.self, forCellReuseIdentifier: "n")
        table.rowHeight = Self.rowHeight
        table.step = { [weak self] in self?.step($0) }
        table.enter = { [weak self] in self?.onRight() }
        table.side = { [weak self] in $0 > 0 ? self?.onRight() : self?.onLeft() }
        table.delete = { [weak self] in
            guard let self, let p = store.note?.path, rows.contains(where: { $0.path == p }) else { return }
            Commands.trash(p)
        }
        empty.textAlignment = .center
        for v in [table, empty] as [UIView] { view.addSubview(v) }
        if Kit.phone {
            navigationItem.rightBarButtonItem = UIBarButtonItem(title: tr("Порядок"), image: UIImage(systemName: "arrow.up.arrow.down"), menu: UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] in $0(self?.sortMenu().children ?? []) }]))
            toolbarItems = [
                UIBarButtonItem(title: tr("Поиск"), image: UIImage(systemName: "magnifyingglass"), primaryAction: UIAction { _ in Commands.run("go.search") }),
                .flexibleSpace(),
                UIBarButtonItem(title: tr("Новая заметка"), image: UIImage(systemName: "square.and.pencil"), primaryAction: UIAction { _ in Commands.run("file.new-note") }),
            ]
        } else {
            for v in [side, name, sort] as [UIView] { view.addSubview(v) }
            sort.menu = { [weak self] in self?.sortMenu() ?? UIMenu() }
        }
        store.observe(self)
        storeChanged([.files, .look, .list])
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let b = view.bounds
        if Kit.phone {
            table.frame = b
        } else {
            side.frame.origin = CGPoint(x: 8 + leading, y: Kit.barTop)
            sort.frame.origin = CGPoint(x: b.width - 36, y: Kit.barTop)
            name.frame = CGRect(x: side.frame.maxX + 6, y: Kit.barTop, width: sort.frame.minX - side.frame.maxX - 12, height: 26)
            table.frame = CGRect(x: 0, y: Kit.bar, width: b.width, height: b.height - Kit.bar)
            table.contentInset.bottom = 8
        }
        empty.frame = CGRect(x: 16, y: Kit.phone ? b.midY - 40 : 90, width: b.width - 32, height: max(24, Kit.sized(24)))
    }

    private static var rowHeight: CGFloat { Kit.touched(Kit.phone ? 64 : 50) }

    // MARK: State

    func storeChanged(_ what: Store.Change) {
        if what.contains(.look) {
            let s = store.style
            view.backgroundColor = s.host
            name.textColor = s.text
            empty.textColor = s.faint
            side.colors(s)
            sort.colors(s)
            table.redraw(rows: Self.rowHeight)
        }
        if what.contains(.list) || what.contains(.vault) {
            reload()
        } else if what.contains(.files) {
            // Dates come in bursts while notes are saved.
            guard !asked else { return }
            asked = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.asked = false
                self?.reload()
            }
        }
        if what.contains(.window) { mark() }
    }

    private func reload() {
        let p = store.prefs, now = p.local.source
        let order: NoteOrder = switch p.local.order {
        case .modified: .modified
        case .created: .created
        case .name: .name
        }
        var list: [NoteRow] = []
        var shown = now
        switch now {
        case .folder(let path):
            if !path.isEmpty, Folder.find(path, in: store.tree) == nil, store.root != nil, !store.tree.isEmpty || store.snapshot.ready {
                shown = .folder("")
                p.local.source = shown
            }
            if case .folder(let path) = shown {
                list = store.root == nil ? [] : store.core.notesIn(folder: path, nested: p.isNested(path), order: order)
                addFiles(to: &list, path, nested: p.isNested(path), order: order)
                name.text = path.isEmpty ? tr("Все заметки") : (path as NSString).lastPathComponent
            }
        case .tag(let t):
            list = store.core.taggedNotes(tag: t, order: order)
            name.text = "#" + t
        }
        if Kit.phone { title = name.text }
        // Pinned ones on top, in the order they were pinned.
        let pins = p.local.pinned.compactMap { path in list.first { $0.path == path } }
        if !pins.isEmpty {
            let set = Set(pins.map(\.path))
            list = pins + list.filter { !set.contains($0.path) }
        }
        let count = pins.count
        empty.text = list.isEmpty && store.root != nil ? tr("Здесь пока пусто") : ""
        let old = rows, same = shown == source && pinned == count
        source = shown
        rows = list
        pinned = count
        guard same, view.window != nil, !old.isEmpty else {
            table.reloadData()
            if !same { table.setContentOffset(CGPoint(x: 0, y: -table.adjustedContentInset.top), animated: false) }
            return
        }
        guard old != list else { return mark() }
        // A few notes came, went or changed places: they are seen going.
        let change = list.map(\.path).difference(from: old.map(\.path)).inferringMoves()
        guard change.count <= 24 else { return table.reloadData() }
        var gone: [IndexPath] = [], come: [IndexPath] = [], moves: [(IndexPath, IndexPath)] = []
        for c in change {
            switch c {
            case .remove(let i, _, let to): if let to { moves.append((IndexPath(row: i, section: 0), IndexPath(row: to, section: 0))) } else { gone.append(IndexPath(row: i, section: 0)) }
            case .insert(let i, _, let from): if from == nil { come.append(IndexPath(row: i, section: 0)) }
            }
        }
        if !change.isEmpty {
            Kit.move {
                self.table.performBatchUpdates {
                    self.table.deleteRows(at: gone, with: .fade)
                    self.table.insertRows(at: come, with: .fade)
                    for (a, b) in moves { self.table.moveRow(at: a, to: b) }
                }
            }
        }
        mark()
    }

    /// The folder's bases and other files, in their places among the notes.
    private func addFiles(to list: inout [NoteRow], _ folder: String, nested: Bool, order: NoteOrder) {
        guard let root = store.root else { return }
        let bases = store.bases.map { path in
            let a = try? FileManager.default.attributesOfItem(atPath: root + "/" + path)
            func ms(_ k: FileAttributeKey) -> Int64? { (a?[k] as? Date).map { Int64($0.timeIntervalSince1970 * 1000) } }
            return NoteRow(path: path, name: ((path as NSString).lastPathComponent as NSString).deletingPathExtension, folder: (path as NSString).deletingLastPathComponent, modifiedMs: ms(.modificationDate), createdMs: ms(.creationDate), private: nil)
        }
        func goesBefore(_ a: NoteRow, _ b: NoteRow) -> Bool {
            switch order {
            case .modified: a.modifiedMs ?? .max > b.modifiedMs ?? .max
            case .created: a.createdMs ?? .max > b.createdMs ?? .max
            case .name: a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
        var files = (bases + store.loose.map(\.row)).filter { $0.folder == folder || (nested && (folder.isEmpty || $0.folder.hasPrefix(folder + "/"))) }.sorted(by: goesBefore)[...]
        guard !files.isEmpty else { return }
        var all: [NoteRow] = []
        all.reserveCapacity(list.count + files.count)
        for n in list {
            while let f = files.first, goesBefore(f, n) { all.append(files.removeFirst()) }
            all.append(n)
        }
        list = all + files
    }

    /// What the window shows: a note or a file.
    private var shownPath: String? { store.file ?? store.note?.path }

    /// The rows on screen, brought up to date in place.
    private func mark() {
        for case let c as NoteCell in table.visibleCells {
            if let i = table.indexPath(for: c), rows.indices.contains(i.row), !c.isRenaming { fill(c, i.row) }
        }
    }

    private func fill(_ c: NoteCell, _ i: Int) {
        let r = rows[i]
        c.recolor()
        c.isPicked = r.path == shownPath && !Kit.phone
        let date = store.prefs.local.order == .created ? r.createdMs : r.modifiedMs
        let about = r.private.map { $0 ? tr("Отперта") : tr("Заперта") } ?? (Store.isNote(r.path) ? store.core.noteStart(path: r.path, limit: 140) : Store.isBase(r.path) ? tr("База") : store.loose.first { $0.row.path == r.path }?.about)
        c.set(r.name, Dates.short(date), about ?? "", pinned: i < pinned, lock: r.private)
    }

    private func sortMenu() -> UIMenu {
        let p = store.prefs
        var items: [UIMenuElement] = SortOrder.allCases.map { o in
            UIAction(title: o.title, state: p.local.order == o ? .on : .off) { [weak self] _ in
                p.local.order = o
                self?.store.tell(.list)
            }
        }
        if case .folder(let path) = p.local.source {
            items.append(UIMenu(options: .displayInline, children: [
                UIAction(title: tr("С вложенными папками"), state: p.isNested(path) ? .on : .off) { [weak self] _ in
                    p.local.nested[path] = !p.isNested(path)
                    self?.store.tell(.list)
                },
            ]))
        }
        return UIMenu(children: items)
    }

    // MARK: Opening

    private func open(_ i: Int, newTab: Bool = false) {
        guard rows.indices.contains(i) else { return }
        store.open(rows[i].path, newTab: newTab)
    }

    private func step(_ by: Int) {
        // Past the files another program shows.
        let shown = rows.indices.filter { Store.isNote(rows[$0].path) || FileKind(rows[$0].path).isShown }
        let now = shown.firstIndex { rows[$0].path == shownPath }
        guard !shown.isEmpty else { return }
        let i = shown[now.map { min(max($0 + by, 0), shown.count - 1) } ?? 0]
        open(i)
        table.scrollToRow(at: IndexPath(row: i, section: 0), at: .none, animated: false)
    }

    func focus() { table.becomeFirstResponder() }
    var isFocused: Bool { table.isFirstResponder }

    func rename(_ path: String) {
        guard let i = rows.firstIndex(where: { $0.path == path }) else { return }
        let at = IndexPath(row: i, section: 0)
        table.scrollToRow(at: at, at: .none, animated: false)
        table.layoutIfNeeded()
        guard let c = table.cellForRow(at: at) as? NoteCell else { return }
        let old = rows[i].name
        c.startRenaming(old) { [weak self] new in
            self?.mark()
            if let new { Commands.rename(path, to: new) }
        }
    }

    // MARK: Table

    func tableView(_ t: UITableView, numberOfRowsInSection s: Int) -> Int { rows.count }

    func tableView(_ t: UITableView, cellForRowAt i: IndexPath) -> UITableViewCell {
        let c = t.dequeueReusableCell(withIdentifier: "n", for: i) as! NoteCell
        fill(c, i.row)
        return c
    }

    func tableView(_ t: UITableView, didSelectRowAt i: IndexPath) {
        t.deselectRow(at: i, animated: false)
        if !Kit.phone { table.becomeFirstResponder() }
        open(i.row, newTab: Keys.held.contains(.command))
        if Store.isNote(rows[i.row].path) { onOpen() }
    }

    func tableView(_ t: UITableView, itemsForBeginning session: any UIDragSession, at i: IndexPath) -> [UIDragItem] {
        if Store.isBase(rows[i.row].path) { return [] }
        // Into the text it goes as a link, a file as itself.
        let path = rows[i.row].path
        let item = UIDragItem(itemProvider: NSItemProvider(object: (Store.isNote(path) ? "[[\(rows[i.row].name)]]" : "![[\((path as NSString).lastPathComponent)]]") as NSString))
        item.localObject = path
        return [item]
    }

    func tableView(_ t: UITableView, dragSessionDidEnd session: any UIDragSession) { mark() }

    func tableView(_ t: UITableView, contextMenuConfigurationForRowAt i: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        let r = rows[i.row]
        return UIContextMenuConfiguration(identifier: r.path as NSString, actionProvider: { [weak self] _ in self?.menu(r) })
    }

    private func menu(_ r: NoteRow) -> UIMenu {
        let p = store.prefs, isPinned = p.local.pinned.contains(r.path)
        if Store.isBase(r.path) {
            return UIMenu(children: [
                UIAction(title: tr("Открыть"), image: UIImage(systemName: "tablecells")) { [weak self] _ in self?.store.openFile(r.path) },
                UIAction(title: isPinned ? tr("Открепить") : tr("Закрепить"), image: UIImage(systemName: isPinned ? "pin.slash" : "pin")) { [weak self] _ in self?.pin(r.path) },
                UIAction(title: tr("Скопировать ссылку"), image: UIImage(systemName: "link")) { _ in UIPasteboard.general.string = "[[\((r.path as NSString).lastPathComponent)]]" },
                UIAction(title: Kit.phone ? tr("Показать в «Файлах»") : tr("Показать в Finder"), image: UIImage(systemName: "arrow.up.forward.app")) { [weak self] _ in
                    if let root = self?.store.root { Files.reveal(URL(filePath: root).appending(path: r.path)) }
                },
            ])
        }
        let isNote = Store.isNote(r.path)
        return UIMenu(children: [
            isNote
                ? UIAction(title: tr("Открыть в новой вкладке"), image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in
                    self?.store.open(r.path, newTab: true)
                    self?.onOpen()
                } : UIAction(title: tr("Открыть"), image: UIImage(systemName: "doc")) { [weak self] _ in self?.store.open(r.path) },
            isNote ? nil : UIAction(title: tr("Поделиться…"), image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
                guard let self, let root = store.root else { return }
                let i = rows.firstIndex { $0.path == r.path }
                FileHost.share([URL(filePath: root).appending(path: r.path)], from: i.flatMap { table.cellForRow(at: IndexPath(row: $0, section: 0)) } ?? view)
            },
            UIAction(title: isPinned ? tr("Открепить") : tr("Закрепить"), image: UIImage(systemName: isPinned ? "pin.slash" : "pin")) { [weak self] _ in self?.pin(r.path) },
            UIMenu(options: .displayInline, children: [
                UIAction(title: tr("Переименовать"), image: UIImage(systemName: "pencil")) { [weak self] _ in DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self?.rename(r.path) } },
                UIAction(title: tr("Переместить…"), image: UIImage(systemName: "folder")) { _ in Commands.chooseFolder(for: r.path) },
                isNote ? UIAction(title: tr("Дублировать"), image: UIImage(systemName: "doc.on.doc")) { _ in Commands.duplicate(r.path) } : nil,
                UIAction(title: tr("Скопировать ссылку"), image: UIImage(systemName: "link")) { _ in UIPasteboard.general.string = "[[\(isNote ? r.name : (r.path as NSString).lastPathComponent)]]" },
                UIAction(title: Kit.phone ? tr("Показать в «Файлах»") : tr("Показать в Finder"), image: UIImage(systemName: "arrow.up.forward.app")) { [weak self] _ in self?.store.files(.reveal(path: r.path)) },
            ].compactMap(\.self)),
            isNote ? UIMenu(options: .displayInline, children: Commands.lockMenu(r.path, store.isOpen(r.path), short: true)) : nil,
            UIAction(title: tr("Убрать в корзину"), image: UIImage(systemName: "trash"), attributes: .destructive) { _ in Commands.trash(r.path) },
        ].compactMap(\.self))
    }

    private func pin(_ path: String) {
        let p = store.prefs
        if let i = p.local.pinned.firstIndex(of: path) { p.local.pinned.remove(at: i) } else { p.local.pinned.append(path) }
        store.tell(.list)
    }

    func tableView(_ t: UITableView, trailingSwipeActionsConfigurationForRowAt i: IndexPath) -> UISwipeActionsConfiguration? {
        let path = rows[i.row].path
        if Store.isBase(path) { return nil }
        let trash = UIContextualAction(style: .destructive, title: nil) { _, _, done in
            Commands.trash(path)
            done(true)
        }
        trash.image = UIImage(systemName: "trash")
        let move = UIContextualAction(style: .normal, title: nil) { _, _, done in
            Commands.chooseFolder(for: path)
            done(true)
        }
        move.image = UIImage(systemName: "folder")
        move.backgroundColor = store.style.dim
        return UISwipeActionsConfiguration(actions: [trash, move])
    }

    func tableView(_ t: UITableView, leadingSwipeActionsConfigurationForRowAt i: IndexPath) -> UISwipeActionsConfiguration? {
        let path = rows[i.row].path
        let pin = UIContextualAction(style: .normal, title: nil) { [weak self] _, _, done in
            self?.pin(path)
            done(true)
        }
        pin.image = UIImage(systemName: store.prefs.local.pinned.contains(path) ? "pin.slash" : "pin")
        pin.backgroundColor = store.style.accent
        return UISwipeActionsConfiguration(actions: [pin])
    }
}

final class NoteCell: RowCell {
    private let start = Kit.label(.rowSmall, .label)
    private let pin = UIImageView()
    private let lock = UIImageView()
    private let line = UIView()
    private var shown = ("", "")

    override init(style: CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        title.face = { .rowBold }
        pin.contentMode = .center
        lock.contentMode = .center
        line.isHidden = !Kit.phone
        for v in [start, pin, lock, line] as [UIView] { contentView.addSubview(v) }
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ name: String, _ date: String, _ text: String, pinned: Bool, lock open: Bool?) {
        title.text = name
        title.textColor = style.text
        pin.isHidden = !pinned
        if pinned { pin.image = Kit.symbol("pin.fill", Kit.smallIcon) }
        pin.tintColor = style.faint
        lock.isHidden = open == nil
        if let open { lock.image = Kit.symbol(open ? "lock.open.fill" : "lock.fill", Kit.smallIcon) }
        lock.tintColor = style.faint
        setNeedsLayout()
        line.backgroundColor = style.line
        // The date a little darker than the text after it.
        let s = NSMutableAttributedString(string: date, attributes: [.foregroundColor: style.dim])
        if !text.isEmpty { s.append(NSAttributedString(string: (date.isEmpty ? "" : "  ") + text, attributes: [.foregroundColor: style.dim.withAlphaComponent(0.75)])) }
        start.attributedText = s
        accessibilityLabel = open == nil ? "\(name), \(date)" : "\(name), \(text), \(date)"
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = contentView.bounds, big = Kit.phone, x: CGFloat = 16, w = b.width - 2 * x, mark = Kit.sized(12)
        title.frame = CGRect(x: x, y: Kit.sized(big ? 10 : 7), width: w - (pin.isHidden ? 0 : mark + 4) - (lock.isHidden ? 0 : mark + 4), height: Kit.sized(big ? 22 : 18))
        pin.frame = CGRect(x: b.width - x - mark, y: title.frame.minY, width: mark, height: title.frame.height)
        lock.frame = pin.frame.offsetBy(dx: pin.isHidden ? 0 : -mark - 4, dy: 0)
        start.frame = CGRect(x: x, y: Kit.sized(big ? 33 : 26), width: w, height: Kit.sized(big ? 20 : 17))
        line.frame = CGRect(x: x, y: b.height - 0.5, width: b.width - x, height: 0.5)
    }
}

extension ListViewController {
    /// The note after this one in the list, or before it.
    func neighbour(of path: String) -> String? {
        let notes = rows.filter { Store.isNote($0.path) }
        guard let i = notes.firstIndex(where: { $0.path == path }), notes.count > 1 else { return nil }
        return notes[i + 1 < notes.count ? i + 1 : i - 1].path
    }

    func reveal(_ path: String) {
        guard let i = rows.firstIndex(where: { $0.path == path }) else { return }
        table.scrollToRow(at: IndexPath(row: i, section: 0), at: .middle, animated: false)
    }
}
