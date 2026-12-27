// The folders on the left, as they are on the disk, and the tags.

import SunderstoneBlockEditor
import SunderstoneBlocks
import SunderstoneRust
import UIKit

final class FoldersViewController: UIViewController, StoreObserver, UITableViewDataSource, UITableViewDelegate, UITableViewDragDelegate, UITableViewDropDelegate {
    enum Row: Hashable {
        case all
        case folder(Folder)
        case tags
        case tag(String, Int)

        var source: Source? {
            switch self {
            case .all: .folder("")
            case .folder(let f): .folder(f.path)
            case .tags: nil
            case .tag(let t, _): .tag(t)
            }
        }
    }

    private let store = Store.shared!
    private let table = RowTable()
    private let foot = UIView()
    private lazy var settings = IconButton("gearshape", tr("Настройки")) { Commands.run("app.settings") }
    private lazy var add = IconButton("folder.badge.plus", tr("Новая папка")) { [weak self] in self?.newFolder() }
    private let status = Kit.label(.rowSmall, .label)
    private var rows: [Row] = []
    private var tags: [TagCount] = []
    private var total = 0
    private var tagTask: Task<Void, Never>?
    /// A folder just made, to be named when it appears.
    private var naming: Set<String>?
    var compact = false
    var onPick: () -> Void = {}

    override func viewDidLoad() {
        super.viewDidLoad()
        table.dataSource = self
        table.delegate = self
        table.dragDelegate = self
        table.dropDelegate = self
        table.dragInteractionEnabled = true
        table.register(FolderCell.self, forCellReuseIdentifier: "f")
        table.rowHeight = Self.rowHeight
        table.step = { [weak self] in self?.step($0) }
        table.enter = { [weak self] in self?.onPick() }
        table.side = { [weak self] in self?.side($0) }
        table.delete = { [weak self] in
            guard let self, case .folder(let p) = store.prefs.local.source, !p.isEmpty else { return }
            trash(p)
        }
        view.addSubview(table)
        view.addSubview(foot)
        for v in [settings, add, status] { foot.addSubview(v) }
        store.observe(self)
        storeChanged([.files, .look])
        if Kit.phone {
            title = store.root.map { ($0 as NSString).lastPathComponent }
            navigationItem.rightBarButtonItem = UIBarButtonItem(title: tr("Настройки"), image: UIImage(systemName: "gearshape"), primaryAction: UIAction { _ in Commands.run("app.settings") })
            foot.isHidden = true
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let b = view.bounds
        if Kit.phone {
            table.frame = b
            return
        }
        foot.frame = CGRect(x: 0, y: b.height - 34, width: b.width, height: 34)
        table.frame = CGRect(x: 0, y: Kit.bar + 8, width: b.width, height: b.height - Kit.bar - 8 - 34)
        settings.frame.origin = CGPoint(x: 6, y: 4)
        add.frame.origin = CGPoint(x: 36, y: 4)
        status.frame = CGRect(x: 72, y: 4, width: b.width - 84, height: 26)
    }

    private static var rowHeight: CGFloat { Kit.touched(Kit.phone ? 46 : 28) }

    // MARK: State

    func storeChanged(_ what: Store.Change) {
        if what.contains(.look) {
            view.backgroundColor = Kit.phone ? store.style.host : .clear
            settings.colors(store.style)
            add.colors(store.style)
            status.textColor = store.style.faint
            table.redraw(rows: Self.rowHeight)
        }
        if what.contains(.notices) {
            let n = store.vault.missing
            status.text = n > 0 ? tr("Из iCloud: ещё \(n)") : ""
        }
        if what.contains(.vault), Kit.phone { title = store.root.map { ($0 as NSString).lastPathComponent } }
        if !what.isDisjoint(with: [.files, .vault]) {
            reload()
            readTags()
        }
        if what.contains(.list) { reload() }
    }

    private func readTags() {
        tagTask?.cancel()
        let core = store.core
        tagTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let new = await Task.detached(priority: .utility) { core.tags() }.value
            guard let self, !Task.isCancelled, new != tags else { return }
            tags = new
            reload()
        }
    }

    private func isOpen(_ f: Folder) -> Bool {
        if store.prefs.local.opened.contains(f.path) { return true }
        // The first level is open until closed.
        return false
    }

    private func reload() {
        total = store.tree.reduce(0) { $0 + $1.count }
        let core = store.core
        if store.root != nil { total = core.notesIn(folder: "", nested: true, order: .name).count }
        var new: [Row] = [.all]
        func add(_ list: [Folder]) {
            for f in list {
                new.append(.folder(f))
                if isOpen(f) { add(f.children) }
            }
        }
        add(store.tree)
        if !tags.isEmpty {
            new.append(.tags)
            if store.prefs.local.tagsOpen { new += tags.map { .tag($0.name, Int($0.count)) } }
        }
        // A new folder gets its name at once.
        if let before = naming {
            let made = Self.paths(store.tree).subtracting(before)
            if let path = made.first {
                naming = nil
                if let up = path.lastIndex(of: "/") { open(String(path[..<up])) }
                rows = new
                table.reloadData()
                DispatchQueue.main.async { self.rename(path) }
                return
            }
        }
        guard new != rows else { return mark() }
        let change = new.map(\.key).difference(from: rows.map(\.key))
        let small = !rows.isEmpty && change.count < 400 && view.window != nil
        rows = new
        guard small, !change.isEmpty else {
            if change.isEmpty { mark() } else { table.reloadData() }
            return
        }
        var gone: [IndexPath] = [], come: [IndexPath] = []
        for c in change {
            switch c {
            case .remove(let i, _, _): gone.append(IndexPath(row: i, section: 0))
            case .insert(let i, _, _): come.append(IndexPath(row: i, section: 0))
            }
        }
        Kit.move {
            self.table.performBatchUpdates {
                self.table.deleteRows(at: gone, with: .fade)
                self.table.insertRows(at: come, with: .fade)
            }
        }
        mark()
    }

    private static func paths(_ list: [Folder]) -> Set<String> { list.reduce(into: []) { $0.insert($1.path); $0.formUnion(paths($1.children)) } }

    private func open(_ path: String) {
        var p = path
        while !p.isEmpty {
            store.prefs.local.opened.insert(p)
            guard let up = p.lastIndex(of: "/") else { break }
            p = String(p[..<up])
        }
    }

    /// The rows on screen follow the state without being made anew.
    private func mark() {
        for case let c as FolderCell in table.visibleCells {
            if let i = table.indexPath(for: c), rows.indices.contains(i.row) { fill(c, rows[i.row]) }
        }
    }

    private func fill(_ c: FolderCell, _ r: Row) {
        c.recolor()
        c.isPicked = r.source == store.prefs.local.source && !Kit.phone
        c.toggle = { [weak self] in self?.toggle(r) }
        c.color = color(r)
        switch r {
        case .all: c.set(tr("Все заметки"), "tray.full", total, depth: 0, open: nil)
        case .folder(let f): c.set(f.name, "folder", f.count, depth: f.depth, open: f.children.isEmpty ? nil : isOpen(f))
        case .tags: c.set(tr("Теги"), "tag", nil, depth: 0, open: store.prefs.local.tagsOpen)
        case .tag(let t, let n): c.set(t, "number", n, depth: 1, open: nil)
        }
    }

    /// For the app's own checks.
    var shownColors: [UIColor] { rows.compactMap(color) }

    /// Folders inside one have its colour.
    private func color(_ r: Row) -> UIColor? {
        let s = store.style
        switch r {
        case .all: return s.color(.indigo) == nil ? nil : s.accent
        case .folder(let f):
            let top = f.path.prefix { $0 != "/" }
            return store.tree.firstIndex { $0.path == top }.flatMap(s.folder)
        case .tags, .tag: return s.color(.pink)
        }
    }

    private func toggle(_ r: Row) {
        switch r {
        case .folder(let f): if store.prefs.local.opened.remove(f.path) == nil { store.prefs.local.opened.insert(f.path) }
        case .tags: store.prefs.local.tagsOpen.toggle()
        default: return
        }
        reload()
    }

    private func pick(_ i: Int) {
        guard rows.indices.contains(i) else { return }
        guard let s = rows[i].source else { return toggle(rows[i]) }
        if s != store.prefs.local.source {
            store.prefs.local.source = s
            store.tell(.list)
        }
        table.scrollToRow(at: IndexPath(row: i, section: 0), at: .none, animated: false)
    }

    private func step(_ by: Int) {
        let now = rows.firstIndex { $0.source == store.prefs.local.source } ?? 0
        var i = now + by
        while rows.indices.contains(i), rows[i].source == nil { i += by }
        pick(i)
    }

    /// ← closes a folder or goes to the one above, → opens it.
    private func side(_ by: Int) {
        guard case .folder(let p) = store.prefs.local.source, let f = Folder.find(p, in: store.tree) else { return }
        if by > 0 {
            if !isOpen(f), !f.children.isEmpty { toggle(.folder(f)) } else { onPick() }
        } else if isOpen(f), !f.children.isEmpty {
            toggle(.folder(f))
        } else if let up = p.lastIndex(of: "/"), let i = rows.firstIndex(where: { $0.source == .folder(String(p[..<up])) }) {
            pick(i)
        }
    }

    func focus() { table.becomeFirstResponder() }
    var isFocused: Bool { table.isFirstResponder }

    // MARK: Commands

    func newFolder(in parent: String? = nil) {
        guard store.root != nil else { return }
        var at = parent ?? ""
        if parent == nil, case .folder(let p) = store.prefs.local.source { at = p }
        naming = Self.paths(store.tree)
        if !at.isEmpty { open(at) }
        store.files(.newFolder(folder: at))
    }

    private func rename(_ path: String) {
        guard let i = rows.firstIndex(where: { $0.source == .folder(path) }) else { return }
        let at = IndexPath(row: i, section: 0)
        table.scrollToRow(at: at, at: .none, animated: false)
        table.layoutIfNeeded()
        guard let c = table.cellForRow(at: at) as? FolderCell else { return }
        let name = (path as NSString).lastPathComponent
        c.startRenaming(name) { [weak self] new in
            guard let self, let new = new?.trimmingCharacters(in: .whitespaces), !new.isEmpty, new != name else { return }
            let to = path.dropLast(name.count) + new
            store.files(.rename(path: path, name: new))
            store.prefs.moved(path, to: String(to))
            store.tell(.list)
        }
    }

    private func trash(_ path: String) {
        let f = Folder.find(path, in: store.tree), n = f?.count ?? 0
        let a = UIAlertController(title: tr("Убрать папку «\((path as NSString).lastPathComponent)» в корзину?"), message: n == 0 ? nil : tr("Вместе с заметками внутри: \(n)."), preferredStyle: .alert)
        a.addAction(UIAlertAction(title: tr("Отмена"), style: .cancel))
        a.addAction(UIAlertAction(title: tr("В корзину"), style: .destructive) { [weak self] _ in
            guard let self else { return }
            if case .folder(let p) = store.prefs.local.source, p == path || p.hasPrefix(path + "/") { store.prefs.local.source = .folder("") }
            store.files(.trash(path: path))
            store.tell(.list)
        })
        present(a, animated: true)
    }

    // MARK: Table

    func tableView(_ t: UITableView, numberOfRowsInSection s: Int) -> Int { rows.count }

    func tableView(_ t: UITableView, cellForRowAt i: IndexPath) -> UITableViewCell {
        let c = t.dequeueReusableCell(withIdentifier: "f", for: i) as! FolderCell
        fill(c, rows[i.row])
        return c
    }

    func tableView(_ t: UITableView, didSelectRowAt i: IndexPath) {
        t.deselectRow(at: i, animated: false)
        if !Kit.phone { table.becomeFirstResponder() }
        let r = rows[i.row]
        pick(i.row)
        if r.source != nil { onPick() }
    }

    func tableView(_ t: UITableView, contextMenuConfigurationForRowAt i: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        let path: String
        switch rows[i.row] {
        case .all: path = ""
        case .folder(let f): path = f.path
        default: return nil
        }
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            guard let self else { return nil }
            var items: [UIMenuElement] = [
                UIAction(title: tr("Новая заметка"), image: UIImage(systemName: "square.and.pencil")) { [weak self] _ in self?.store.files(.newNote(folder: path)) },
                UIAction(title: tr("Новая папка"), image: UIImage(systemName: "folder.badge.plus")) { [weak self] _ in self?.newFolder(in: path) },
                UIAction(title: tr("С вложенными папками"), image: UIImage(systemName: "list.bullet.indent"), state: store.prefs.isNested(path) ? .on : .off) { [weak self] _ in
                    guard let self else { return }
                    store.prefs.local.nested[path] = !store.prefs.isNested(path)
                    store.tell(.list)
                },
            ]
            let place = UIAction(title: Kit.phone ? tr("Показать в «Файлах»") : tr("Показать в Finder"), image: UIImage(systemName: "arrow.up.forward.app")) { [weak self] _ in self?.store.files(.reveal(path: path)) }
            if path.isEmpty {
                items.append(UIMenu(options: .displayInline, children: [UIAction(title: tr("Открыть другую папку…"), image: UIImage(systemName: "folder")) { _ in Commands.run("file.open-folder") }]))
            } else {
                items.append(UIMenu(options: .displayInline, children: [
                    UIAction(title: tr("Переименовать"), image: UIImage(systemName: "pencil")) { [weak self] _ in DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self?.rename(path) } },
                    place,
                    UIAction(title: tr("Убрать в корзину"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in self?.trash(path) },
                ]))
            }
            return UIMenu(children: items)
        })
    }

    // MARK: Dragging notes and folders into folders

    func tableView(_ t: UITableView, itemsForBeginning session: any UIDragSession, at i: IndexPath) -> [UIDragItem] {
        guard case .folder(let f) = rows[i.row] else { return [] }
        let item = UIDragItem(itemProvider: NSItemProvider())
        item.localObject = f.path
        return [item]
    }

    func tableView(_ t: UITableView, canHandle session: any UIDropSession) -> Bool { session.localDragSession?.items.contains { $0.localObject is String } ?? false }

    private func target(_ i: IndexPath?) -> String? {
        guard let i, rows.indices.contains(i.row) else { return nil }
        switch rows[i.row] {
        case .all: return ""
        case .folder(let f): return f.path
        default: return nil
        }
    }

    func tableView(_ t: UITableView, dropSessionDidUpdate session: any UIDropSession, withDestinationIndexPath i: IndexPath?) -> UITableViewDropProposal {
        let at = t.indexPathForRow(at: session.location(in: t))
        for case let c as FolderCell in t.visibleCells { c.isTarget = at != nil && t.indexPath(for: c) == at && target(at) != nil }
        return UITableViewDropProposal(operation: target(at) == nil ? .cancel : .move, intent: .unspecified)
    }

    func tableView(_ t: UITableView, dropSessionDidExit session: any UIDropSession) { unmark() }
    func tableView(_ t: UITableView, dropSessionDidEnd session: any UIDropSession) {
        unmark()
        // The numbers that changed while the table was busy with the drop.
        mark()
    }
    private func unmark() { for case let c as FolderCell in table.visibleCells { c.isTarget = false } }

    func tableView(_ t: UITableView, performDropWith c: any UITableViewDropCoordinator) {
        unmark()
        guard let to = target(t.indexPathForRow(at: c.session.location(in: t))) else { return }
        for item in c.items { if let from = item.dragItem.localObject as? String { Commands.move(from, into: to) } }
    }
}

extension FoldersViewController.Row {
    /// The same row, whatever its count is now.
    var key: String {
        switch self {
        case .all: "a"
        case .folder(let f): "f" + f.path
        case .tags: "t"
        case .tag(let t, _): "#" + t
        }
    }
}

final class FolderCell: RowCell {
    private let icon = UIImageView()
    private let count = Kit.label(Kit.phone ? .rowSmall : .monospacedDigitSystemFont(ofSize: Kit.sized(12), weight: .regular), .label)
    private let arrow = UIButton(type: .custom)
    private var depth = 0
    /// Of the icon; nil: grey, and the accent when picked.
    var color: UIColor?
    var toggle: () -> Void = {}

    override init(style: CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        icon.contentMode = .center
        count.textAlignment = .right
        arrow.accessibilityLabel = tr("Вложенные папки")
        arrow.addAction(UIAction { [weak self] _ in self?.toggle() }, for: .touchUpInside)
        for v in [icon, count, arrow] { contentView.addSubview(v) }
    }

    required init?(coder: NSCoder) { fatalError() }
    override var inset: CGFloat { 0 }

    /// `open`: nil when there's nothing inside.
    func set(_ name: String, _ symbol: String, _ n: Int?, depth: Int, open: Bool?) {
        title.text = name
        title.textColor = depth == 0 || isPicked ? style.text : style.dim
        count.text = n.map(String.init)
        count.textColor = style.faint
        icon.image = Kit.symbol(symbol, Kit.rowIcon)
        icon.tintColor = color ?? (isPicked ? style.accent : style.dim)
        arrow.tintColor = style.faint
        arrow.isHidden = open == nil
        if let open {
            arrow.setImage(Kit.symbol("chevron.right", Kit.smallIcon, .semibold), for: .normal)
            let t = open ? CGAffineTransform(rotationAngle: .pi / 2) : .identity
            if arrow.transform != t { window == nil ? arrow.transform = t : Kit.move { self.arrow.transform = t } }
        }
        accessibilityLabel = name
        if self.depth != depth {
            self.depth = depth
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = contentView.bounds, big = Kit.phone, x = (big ? 16 : 6) + CGFloat(depth) * Kit.sized(16)
        let w = min(count.intrinsicContentSize.width, Kit.sized(60)), room = Kit.sized(big ? 26 : 20)
        count.frame = CGRect(x: b.width - w - (big ? 40 : 10), y: 0, width: w, height: b.height)
        if big {
            icon.frame = CGRect(x: x, y: 0, width: room, height: b.height)
            title.frame = CGRect(x: x + room + 10, y: 8, width: count.frame.minX - x - room - 18, height: b.height - 16)
            arrow.bounds = CGRect(x: 0, y: 0, width: 40, height: 40)
            arrow.center = CGPoint(x: b.width - 20, y: b.midY)
        } else {
            arrow.bounds = CGRect(x: 0, y: 0, width: 16, height: 28)
            arrow.center = CGPoint(x: x + 8, y: b.midY)
            icon.frame = CGRect(x: x + 16, y: 0, width: room, height: b.height)
            title.frame = CGRect(x: x + room + 22, y: 5, width: max(20, count.frame.minX - x - room - 28), height: b.height - 10)
        }
    }
}
