// One line to go anywhere: notes by name, by text, commands, folders to move
// to, templates.

import SunderstoneBlockEditor
import SunderstoneBlocks
import SunderstoneRust
import UIKit

final class Palette: UIView, UITextFieldDelegate, UITableViewDataSource, UITableViewDelegate {
    enum Mode: Equatable {
        case notes, commands, text, folders(String), templates
        var hint: String {
            switch self {
            case .notes: tr("Название заметки, > для команд")
            case .commands: tr("Команда")
            case .text: tr("Искать во всех заметках")
            case .folders: tr("Куда переместить")
            case .templates: tr("Шаблон")
            }
        }
    }

    struct Item {
        var title: String
        var marks: [NSRange] = []
        var detail = ""
        /// A line of the text under the name.
        var below: String?
        var belowMarks: [NSRange] = []
        var icon: String
        var run: @MainActor (_ newTab: Bool) -> Void
    }

    private let store = Store.shared!
    private var mode: Mode
    private let field: Field
    private let icon = UIImageView()
    private let line = UIView()
    private let table = UITableView(frame: .zero, style: .plain)
    private let box = UIView()
    private let none = Kit.label(.row, .label)
    private var items: [Item] = []
    private var picked = 0
    private var asked = 0
    private static let queue = DispatchQueue(label: "com.sunderstone.search", qos: .userInteractive)
    var onClose: () -> Void = {}
    /// The lowest place free of the keyboard.
    var bottom: CGFloat = 0 { didSet { setNeedsLayout() } }

    init(_ mode: Mode) {
        self.mode = mode
        field = Field(mode.hint, plain: true)
        super.init(frame: .zero)
        let s = store.style
        backgroundColor = .clear
        box.backgroundColor = s.floating
        box.layer.round(Corner.palette)
        box.layer.borderWidth = 0.5
        box.layer.borderColor = s.line.resolvedColor(with: Store.shared.look == .unspecified ? .current : UITraitCollection(userInterfaceStyle: Store.shared.look)).cgColor
        box.layer.shadowOpacity = 0.25
        box.layer.shadowRadius = 30
        box.layer.shadowOffset = CGSize(width: 0, height: 12)
        addSubview(box)
        field.colors(s)
        field.delegate = self
        field.returnKeyType = .go
        field.clearButtonMode = Kit.phone ? .whileEditing : .never
        field.addTarget(self, action: #selector(typed), for: .editingChanged)
        field.onEscape = { [weak self] in self?.close() }
        field.onArrow = { [weak self] in self?.move($0) }
        icon.image = Kit.symbol(mode == .commands ? "command" : "magnifyingglass", Kit.sized(Kit.phone ? 17 : 14))
        icon.tintColor = s.dim
        icon.contentMode = .center
        line.backgroundColor = s.line
        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.dataSource = self
        table.delegate = self
        table.focusEffect = nil
        table.allowsFocus = false
        table.contentInsetAdjustmentBehavior = .never
        table.contentInset = UIEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
        table.register(PaletteCell.self, forCellReuseIdentifier: "p")
        none.textColor = s.faint
        none.textAlignment = .center
        for v in [field, icon, line, table, none] as [UIView] { box.addSubview(v) }
        search()
    }

    required init?(coder: NSCoder) { fatalError() }

    func appear() {
        field.becomeFirstResponder()
        layoutIfNeeded()
        box.alpha = 0
        box.transform = CGAffineTransform(translationX: 0, y: -6).scaledBy(x: 0.985, y: 0.985)
        Kit.fade(Motion.appear) {
            self.box.alpha = 1
            self.box.transform = .identity
        }
    }

    func close() {
        onClose()
        Kit.fade { self.box.alpha = 0 } done: { self.removeFromSuperview() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let t = touches.first, !box.frame.contains(t.location(in: self)) { close() }
    }

    // MARK: Layout

    private var rowHeight: CGFloat { Kit.touched((mode == .text ? 48 : 32) + (Kit.phone ? 12 : 0)) }

    override func layoutSubviews() {
        super.layoutSubviews()
        let phone = Kit.phone, b = bounds, w = phone ? b.width - 16 : min(600, b.width - 40), head = Kit.touched(phone ? 50 : 46), lead = Kit.sized(24)
        let y = phone ? safeAreaInsets.top + 6 : max(24, (b.height * 0.14).rounded())
        let room = b.height - y - max(bottom, 24) - 8
        let want = items.isEmpty ? (none.text?.isEmpty == false ? 60 : 0) : CGFloat(items.count) * rowHeight + 12
        let h = head + min(want, min(room - head, phone ? 1000 : 400))
        box.frame = CGRect(x: (b.width - w) / 2, y: y, width: w, height: h)
        icon.frame = CGRect(x: 12, y: 0, width: lead, height: head)
        field.frame = CGRect(x: lead + 20, y: 0, width: w - lead - 32, height: head)
        line.frame = CGRect(x: 0, y: head - 1, width: w, height: 1)
        line.isHidden = h <= head
        table.frame = CGRect(x: 0, y: head, width: w, height: max(0, h - head))
        none.frame = CGRect(x: 12, y: head, width: w - 24, height: 58)
    }

    // MARK: Looking

    @objc private func typed() { search() }

    /// `>` before the text asks for commands.
    private var query: (Mode, String) {
        let t = field.text ?? ""
        if mode == .notes, t.hasPrefix(">") { return (.commands, String(t.dropFirst()).trimmingCharacters(in: .whitespaces)) }
        return (mode, t.trimmingCharacters(in: .whitespaces))
    }

    private func search() {
        let (mode, q) = query
        asked += 1
        let n = asked
        switch mode {
        case .commands: show(commands(q), tr("Нет такой команды"))
        case .folders(let path): show(folders(q, path), tr("Нет такой папки"))
        case .templates: show(templates(q), tr("В папке «\(Commands.templatesFolder)» нет шаблонов"))
        case .notes, .text:
            let core = store.core, full = mode == .text
            guard !q.isEmpty || !full else { return show([], "") }
            Self.queue.async { [weak self] in
                let hits = core.searchNotes(query: q, folder: nil, fullText: full, limit: full ? 60 : 40)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.asked == n else { return }
                        self.show(self.notes(hits, q, full: full), full ? tr("Ничего не найдено") : "")
                    }
                }
            }
        }
    }

    private func show(_ list: [Item], _ nothing: String) {
        items = list
        none.text = list.isEmpty ? nothing : ""
        picked = 0
        table.rowHeight = rowHeight
        table.reloadData()
        table.contentOffset = CGPoint(x: 0, y: -6)
        setNeedsLayout()
        layoutIfNeeded()
    }

    private func notes(_ hits: [NoteHit], _ q: String, full: Bool) -> [Item] {
        func ranges(_ m: [TextMark]) -> [NSRange] { m.map { NSRange(location: Int($0.start), length: Int($0.length)) } }
        var list = hits.map { h in
            Item(title: h.name, marks: ranges(h.nameMarks), detail: h.folder ?? "", below: full ? h.snippet ?? "" : nil, belowMarks: ranges(h.snippetMarks), icon: "doc.text") { [store] newTab in
                store.open(h.path, newTab: newTab, at: h.line.map { .line(Int($0) - 1) })
                Commands.main?.note.focus(on: h.path)
                Commands.main?.showNote()
            }
        }
        if !full {
            let low = q.lowercased()
            list += store.bases.compactMap { p in
                let name = ((p as NSString).lastPathComponent as NSString).deletingPathExtension
                guard !low.isEmpty, name.lowercased().contains(low) else { return nil }
                return Item(title: name, detail: (p as NSString).deletingLastPathComponent, icon: "tablecells") { [store] _ in store.openFile(p) }
            }
        }
        if !full, !q.isEmpty, !hits.contains(where: { $0.name.lowercased() == q.lowercased() }) {
            list.append(Item(title: tr("Создать «\(q)»"), icon: "plus") { [store] newTab in
                store.openLink(q, newTab: newTab)
                Commands.main?.note.focus(on: nil)
                Commands.main?.showNote()
            })
        }
        return list
    }

    private func commands(_ q: String) -> [Item] {
        let words = q.lowercased().replacing("ё", with: "е").split(separator: " ")
        var found: [(Int, Item)] = []
        for c in Commands.all where c.enabled() && c.id != "go.commands" {
            let t = c.title.lowercased().replacing("ё", with: "е")
            guard words.allSatisfy({ t.contains($0) || c.id.contains($0) }) else { continue }
            let first = words.first.map { t.hasPrefix($0) ? 0 : t.contains(" " + $0) ? 1 : 2 } ?? 0
            found.append((first, Item(title: c.title, detail: Commands.key(c)?.shown ?? "", icon: c.icon) { _ in c.run() }))
        }
        return found.enumerated().sorted { ($0.element.0, $0.offset) < ($1.element.0, $1.offset) }.map(\.element.1)
    }

    private func folders(_ q: String, _ path: String) -> [Item] {
        var list: [String] = [""]
        func add(_ f: [Folder]) { for x in f { list.append(x.path); add(x.children) } }
        add(store.tree)
        let here = path.lastIndex(of: "/").map { String(path[..<$0]) } ?? "", low = q.lowercased()
        return list.filter { $0 != here && (low.isEmpty || ($0.isEmpty ? tr("В самый верх") : $0).lowercased().contains(low)) }.map { f in
            let up = f.lastIndex(of: "/").map { String(f[..<$0]) } ?? ""
            return Item(title: f.isEmpty ? tr("В самый верх") : (f as NSString).lastPathComponent, detail: up, icon: f.isEmpty ? "tray" : "folder") { _ in Commands.move(path, into: f) }
        }
    }

    private func templates(_ q: String) -> [Item] {
        let low = q.lowercased()
        return store.core.notesIn(folder: Commands.templatesFolder, nested: true, order: .name).filter { low.isEmpty || $0.name.lowercased().contains(low) }.map { r in
            Item(title: r.name, icon: "doc.badge.plus") { _ in Commands.insertTemplate(r.path) }
        }
    }

    // MARK: Picking

    private func move(_ by: Int) {
        guard !items.isEmpty else { return }
        let old = picked
        picked = (picked + by + items.count) % items.count
        for i in [old, picked] { (table.cellForRow(at: IndexPath(row: i, section: 0)) as? PaletteCell)?.isPicked = i == picked }
        table.scrollToRow(at: IndexPath(row: picked, section: 0), at: .none, animated: false)
    }

    private func run(_ i: Int) {
        guard items.indices.contains(i) else { return }
        let item = items[i], newTab = Keys.held.contains(.command)
        close()
        item.run(newTab)
    }

    func textFieldShouldReturn(_ f: UITextField) -> Bool {
        run(picked)
        return false
    }

    func tableView(_ t: UITableView, numberOfRowsInSection s: Int) -> Int { items.count }
    func tableView(_ t: UITableView, cellForRowAt i: IndexPath) -> UITableViewCell {
        let c = t.dequeueReusableCell(withIdentifier: "p", for: i) as! PaletteCell
        // It was another row a moment ago; that isn't to be seen.
        UIView.performWithoutAnimation {
            c.isPicked = i.row == picked
            c.recolor()
            c.set(items[i.row])
        }
        return c
    }
    func tableView(_ t: UITableView, didSelectRowAt i: IndexPath) { run(i.row) }
}

final class PaletteCell: RowCell {
    private let icon = UIImageView()
    private let detail = Kit.label(.rowSmall, .label)
    private let below = Kit.label(.rowSmall, .label)

    override init(style: CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        icon.contentMode = .center
        detail.textAlignment = .right
        detail.lineBreakMode = .byTruncatingHead
        for v in [icon, detail, below] as [UIView] { contentView.addSubview(v) }
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ i: Palette.Item) {
        func marked(_ s: String, _ m: [NSRange], _ font: UIFont, _ color: UIColor, _ lit: UIColor) -> NSAttributedString {
            let a = NSMutableAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
            for r in m where NSMaxRange(r) <= a.length { a.addAttributes([.font: UIFont.systemFont(ofSize: font.pointSize, weight: .semibold), .foregroundColor: lit], range: r) }
            return a
        }
        title.attributedText = marked(i.title, i.marks, .row, style.text, style.text)
        detail.text = i.detail
        detail.textColor = detailColor
        below.isHidden = i.below == nil
        if let b = i.below { below.attributedText = marked(b, i.belowMarks, .rowSmall, style.dim, style.text) }
        icon.image = Kit.symbol(i.icon, Kit.rowIcon)
        icon.tintColor = style.dim
        accessibilityLabel = i.title
        setNeedsLayout()
    }

    override var lit: UIColor { style.picked }
    private var detailColor: UIColor { isPicked ? style.dim : style.faint }

    override var isPicked: Bool {
        didSet { if isPicked != oldValue, detail.text?.isEmpty == false { Kit.fade(Motion.shade, detail) { self.detail.textColor = self.detailColor } } }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = contentView.bounds, two = !below.isHidden, h: CGFloat = two ? Kit.sized(22) : b.height, lead = Kit.sized(24), x = lead + 20
        icon.frame = CGRect(x: 12, y: two ? 4 : 0, width: lead, height: h)
        let w = min(detail.intrinsicContentSize.width, (b.width - 60) * 0.45)
        detail.frame = CGRect(x: b.width - w - 16, y: two ? 4 : 0, width: w, height: h)
        title.frame = CGRect(x: x, y: two ? 4 : 0, width: max(20, detail.frame.minX - x - 10), height: h)
        below.frame = CGRect(x: x, y: h + 2, width: b.width - x - 16, height: b.height - h - 6)
    }
}
