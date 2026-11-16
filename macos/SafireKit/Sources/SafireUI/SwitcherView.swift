// The floating search panel shared by Quick Open (⌘O), the Command Palette
// (⌘P) and plugins' pick / prompt (docs/spec-app.md §2.7).

public import AppKit
import SafireCore

@MainActor
public final class SwitcherView: NSView, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    public struct Choice {
        public var title: String
        public var detail: String?
        public init(title: String, detail: String?) {
            self.title = title
            self.detail = detail
        }
    }

    public enum Kind {
        case notes
        case commands
        /// A plugin's list: the answer is the chosen index (nil: dismissed).
        case pick(items: [Choice], placeholder: String, selected: Int, answer: (Int?) -> Void)
        /// A plugin's question: the answer is the text (nil: dismissed).
        case prompt(title: String?, value: String, placeholder: String, answer: (String?) -> Void)

        func sameKind(as other: Kind) -> Bool {
            switch (self, other) {
            case (.notes, .notes), (.commands, .commands): true
            default: false
            }
        }
    }

    struct Row {
        var title: String
        var detail: String?
        var detailRight: Bool
        var run: () -> Void
        var index: Int
    }

    let kind: Kind
    weak var workspace: MainWindowController?
    let panel = NSVisualEffectView()
    let field = NSTextField()
    let table = NSTableView()
    let scroll = NSScrollView()
    var rows: [Row] = []
    var answered = false
    var onClose: (() -> Void)?
    var heightConstraint: NSLayoutConstraint!
    var typed = false

    init(kind: Kind, workspace: MainWindowController?) {
        self.kind = kind
        self.workspace = workspace
        super.init(frame: .zero)
        panel.material = .popover
        panel.state = .active
        panel.wantsLayer = true
        panel.layer?.cornerRadius = 12
        panel.layer?.borderWidth = 0.5
        panel.layer?.borderColor = NSColor.separatorColor.cgColor
        panel.shadow = NSShadow()
        panel.layer?.shadowOpacity = 0.25
        panel.layer?.shadowRadius = 24
        panel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(panel)

        var title: String?
        switch kind {
        case .notes: field.placeholderString = "Find a note…"
        case .commands: field.placeholderString = "Type a command…"
        case let .pick(_, placeholder, _, _): field.placeholderString = placeholder
        case let .prompt(t, value, placeholder, _):
            title = t
            field.stringValue = value
            field.placeholderString = placeholder
        }
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 20)
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: .init("row"))
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.rowHeight = 28
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clickRow)
        table.refusesFirstResponder = true
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 10, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        if let title {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            stack.addArrangedSubview(label)
        }
        stack.addArrangedSubview(field)
        let isPrompt: Bool = { if case .prompt = kind { true } else { false } }()
        if !isPrompt { stack.addArrangedSubview(scroll) }
        panel.addSubview(stack)
        heightConstraint = scroll.heightAnchor.constraint(equalToConstant: 28 * 10.5)
        NSLayoutConstraint.activate([
            panel.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 40),
            panel.centerXAnchor.constraint(equalTo: centerXAnchor),
            panel.widthAnchor.constraint(lessThanOrEqualToConstant: 560),
            panel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
            panel.widthAnchor.constraint(equalToConstant: 560).withPriority(.defaultHigh),
            stack.topAnchor.constraint(equalTo: panel.topAnchor),
            stack.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            field.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
        ])
        if !isPrompt {
            NSLayoutConstraint.activate([heightConstraint, scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28)])
        }
        refresh()
        if case let .pick(_, _, selected, _) = kind, selected < rows.count {
            select(selected)
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func focus() {
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    /// Clicks outside the panel close it.
    public override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if !panel.frame.contains(p) { onClose?() }
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return panel.frame.contains(local) ? super.hitTest(point) : self
    }

    /// Dismissed without an answer.
    func cancel() {
        guard !answered else { return }
        answered = true
        switch kind {
        case let .pick(_, _, _, answer): answer(nil)
        case let .prompt(_, _, _, answer): answer(nil)
        default: break
        }
    }

    // MARK: Rows

    func refresh() {
        let q = field.stringValue
        switch kind {
        case .notes:
            guard let index = workspace?.index else { rows = []; break }
            rows = index.search(q, limit: 12).enumerated().map { i, n in
                let folder = (n.rel as NSString).deletingLastPathComponent
                return Row(title: n.stem, detail: folder.isEmpty ? nil : folder, detailRight: false, run: { [weak self] in self?.workspace?.open(n.url) }, index: i)
            }
            if rows.isEmpty, index.notes.isEmpty, q.isEmpty {
                rows = [Row(title: "No notes yet", detail: nil, detailRight: false, run: {}, index: -1)]
            }
        case .commands:
            let registry = CommandRegistry.shared
            let entries = registry.paletteEntries()
            let recent = registry.recent
            var scored: [(Int, Int, CommandRegistry.PaletteEntry)] = []
            for (order, e) in entries.enumerated() {
                let boost = recent.firstIndex(of: e.id).map { 1000 - 10 * $0 } ?? 0
                if q.isEmpty {
                    scored.append((boost, order, e))
                } else if let s = [fuzzyScore(q, e.name).map { $0 + 10 }, fuzzyScore(q, e.title)].compactMap({ $0 }).max() {
                    scored.append((s + boost / 20, order, e))
                }
            }
            scored.sort { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 < $1.1 }
            rows = scored.enumerated().map { i, t in
                let e = t.2
                return Row(title: e.title, detail: e.shortcut, detailRight: true, run: { [weak self] in
                    self?.workspace?.content.showPlanner(false)
                    CommandRegistry.shared.run(e.id, source: .palette)
                }, index: i)
            }
        case let .pick(items, _, _, answer):
            var list = Array(items.enumerated())
            if typed, !q.isEmpty {
                list = list.compactMap { i, c -> (Int, Choice, Int)? in
                    let s = [fuzzyScore(q, c.title).map { $0 + 10 }, c.detail.flatMap { fuzzyScore(q, $0) }].compactMap { $0 }.max()
                    return s.map { (i, c, $0) }
                }.sorted { $0.2 > $1.2 }.map { ($0.0, $0.1) }
            }
            rows = list.map { i, c in
                Row(title: c.title, detail: c.detail, detailRight: true, run: { [weak self] in
                    self?.answered = true
                    answer(i)
                }, index: i)
            }
        case .prompt:
            rows = []
        }
        table.reloadData()
        let available = max((superview?.bounds.height ?? 600) - 90 - 52 - 24, 0)
        heightConstraint.constant = min(max(available, 28 * 2.5), 28 * 10.5)
        if !rows.isEmpty { select(0) }
    }

    func select(_ row: Int) {
        guard row >= 0, row < rows.count else { return }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    func confirm() {
        if case let .prompt(_, _, _, answer) = kind {
            answered = true
            answer(field.stringValue)
            onClose?()
            return
        }
        let row = table.selectedRow
        if row >= 0, row < rows.count, rows[row].index >= 0 {
            let r = rows[row]
            if case .pick = kind {
                // Answer before closing, which answers nil otherwise.
                r.run()
                onClose?()
            } else {
                // Focus returns to the note first; then the command runs there.
                onClose?()
                r.run()
            }
            return
        }
        if case .notes = kind, !field.stringValue.isEmpty {
            let q = field.stringValue
            onClose?()
            workspace?.openLink(q)
        }
    }

    @objc func clickRow() {
        let row = table.clickedRow
        guard row >= 0 else { return }
        select(row)
        confirm()
    }

    public func controlTextDidChange(_ obj: Notification) {
        typed = true
        refresh()
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            select(min(table.selectedRow + 1, rows.count - 1))
            return true
        case #selector(NSResponder.moveUp(_:)):
            select(max(table.selectedRow - 1, 0))
            return true
        case #selector(NSResponder.insertNewline(_:)):
            confirm()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onClose?()
            return true
        default:
            return false
        }
    }

    public func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let r = rows[row]
        let cell = NSTableCellView()
        let title = NSTextField(labelWithString: r.title)
        title.font = .systemFont(ofSize: 13)
        title.lineBreakMode = .byTruncatingTail
        let detail = NSTextField(labelWithString: r.detail ?? "")
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingHead
        let stack = NSStackView(views: r.detailRight ? [title, NSView(), detail] : [title, detail])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        cell.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        cell.textField = title
        return cell
    }
}

extension NSLayoutConstraint {
    func withPriority(_ p: NSLayoutConstraint.Priority) -> NSLayoutConstraint {
        priority = p
        return self
    }
}
