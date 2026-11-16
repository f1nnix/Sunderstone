// The floating search panel shared by Quick Open (⌘O), the Command Palette
// (⌘P) and plugins' pick / prompt (docs/spec-app.md §2.7).

public import AppKit
import SafireCore
import SafireEditor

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
        /// Quiet text right after the title (a command's menu).
        var subtitle: String? = nil
        /// Quiet text at the trailing edge (a shortcut, a folder).
        var detail: String?
        var symbol: String? = nil
        var run: () -> Void
        var index: Int
    }

    /// Metrics: the system's own where it has them (menus, Spotlight).
    enum Metrics {
        static let width: CGFloat = 600
        static let cornerRadius: CGFloat = 18
        static let fieldHeight: CGFloat = 52
        static let inset: CGFloat = 8
        static let rowHeight: CGFloat = 28
        /// Concentric with the panel's corner.
        static let selectionRadius: CGFloat = cornerRadius - inset
        static let maxRows = 10
    }

    let kind: Kind
    weak var workspace: MainWindowController?
    let panel = NSGlassEffectView()
    let field = NSTextField()
    let table = NSTableView()
    let scroll = NSScrollView()
    let divider = NSBox()
    var rows: [Row] = []
    var answered = false
    var onClose: (() -> Void)?
    var listHeight: NSLayoutConstraint!
    var typed = false
    /// What had focus when the switcher opened: the palette offers the
    /// commands that work there.
    weak var origin: NSResponder?

    init(kind: Kind, workspace: MainWindowController?) {
        self.kind = kind
        self.workspace = workspace
        origin = workspace?.window?.firstResponder
        super.init(frame: .zero)
        panel.cornerRadius = Metrics.cornerRadius
        panel.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        panel.setFittingContent(content)
        addSubview(panel)

        var title: String?
        switch kind {
        case .notes: field.placeholderString = "Search Notes"
        case .commands: field.placeholderString = "Search Commands"
        case let .pick(_, placeholder, _, _): field.placeholderString = placeholder
        case let .prompt(t, value, placeholder, _):
            title = t
            field.stringValue = value
            field.placeholderString = placeholder
        }
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .preferredFont(forTextStyle: .title2)
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.delegate = self
        field.setAccessibilityLabel(field.placeholderString)

        let isPrompt: Bool = { if case .prompt = kind { true } else { false } }()
        let glyph = NSImageView(image: NSImage(systemSymbolName: isPrompt ? "character.cursor.ibeam" : "magnifyingglass",
                                               accessibilityDescription: nil) ?? NSImage())
        glyph.symbolConfiguration = .init(textStyle: .title2, scale: .medium)
        glyph.contentTintColor = .secondaryLabelColor

        let column = NSTableColumn(identifier: .init("row"))
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.rowHeight = Metrics.rowHeight
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .regular
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clickRow)
        table.refusesFirstResponder = true
        table.setAccessibilityLabel(kind.listLabel)
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: Metrics.inset, left: 0, bottom: Metrics.inset, right: 0)
        divider.boxType = .separator

        // Field row: glyph, field; a prompt's question sits above it.
        let fieldRow = NSStackView(views: [glyph, field])
        fieldRow.orientation = .horizontal
        fieldRow.spacing = 8
        fieldRow.alignment = .centerY
        let top = NSStackView(views: [fieldRow])
        top.orientation = .vertical
        top.alignment = .leading
        top.spacing = 2
        if let title {
            let label = NSTextField(labelWithString: title)
            label.font = .preferredFont(forTextStyle: .subheadline)
            label.textColor = .secondaryLabelColor
            top.insertArrangedSubview(label, at: 0)
        }
        for v in [top, divider, scroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        listHeight = scroll.heightAnchor.constraint(equalToConstant: 0)
        let pad: CGFloat = 16
        NSLayoutConstraint.activate([
            panel.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 40),
            panel.centerXAnchor.constraint(equalTo: centerXAnchor),
            panel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 20),
            panel.widthAnchor.constraint(equalToConstant: Metrics.width).withPriority(.defaultHigh),

            top.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: pad),
            top.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -pad),
            top.topAnchor.constraint(equalTo: content.topAnchor, constant: title == nil ? 0 : 10),
            fieldRow.heightAnchor.constraint(equalToConstant: title == nil ? Metrics.fieldHeight : Metrics.fieldHeight - 14),
            fieldRow.widthAnchor.constraint(equalTo: top.widthAnchor),

            divider.topAnchor.constraint(equalTo: top.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: content.trailingAnchor),

            scroll.topAnchor.constraint(equalTo: divider.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Metrics.inset),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Metrics.inset),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            listHeight,
        ])
        if isPrompt {
            scroll.isHidden = true
            divider.isHidden = true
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
                return Row(title: n.stem, detail: folder.isEmpty ? nil : folder, symbol: "doc.text",
                           run: { [weak self] in self?.workspace?.open(n.url) }, index: i)
            }
            if rows.isEmpty, index.notes.isEmpty, q.isEmpty {
                rows = [Row(title: "No Notes", detail: nil, run: {}, index: -1)]
            }
        case .commands:
            let registry = CommandRegistry.shared
            // The palette doesn't offer itself.
            let entries = registry.paletteEntries(from: origin).filter { $0.id != "file.command-palette" }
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
                return Row(title: e.name, subtitle: e.category, detail: e.shortcut, run: { [weak self] in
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
                Row(title: c.title, detail: c.detail, run: { [weak self] in
                    self?.answered = true
                    answer(i)
                }, index: i)
            }
        case .prompt:
            rows = []
        }
        table.reloadData()
        updateHeight()
        if !rows.isEmpty { select(0) }
    }

    /// The list is as tall as its rows (up to ten, and the window), and
    /// gone with the divider when there are none.
    func updateHeight() {
        if case .prompt = kind { return }
        let available = (superview?.bounds.height ?? 800) - 40 - Metrics.fieldHeight - 60
        let fit = max(Int(available / Metrics.rowHeight), 3)
        let shown = min(rows.count, Metrics.maxRows, fit)
        listHeight.constant = shown == 0 ? 0 : CGFloat(shown) * Metrics.rowHeight + 2 * Metrics.inset
        divider.isHidden = shown == 0
        scroll.isHidden = shown == 0
    }

    public override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        updateHeight()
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

    public func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        MenuSelectionRowView(radius: Metrics.selectionRadius)
    }

    public func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        rows[row].index >= 0
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let r = rows[row]
        let cell = NSTableCellView()
        let body = NSFont.preferredFont(forTextStyle: .body)
        let title = NSTextField(labelWithString: r.title)
        title.font = body
        title.lineBreakMode = .byTruncatingTail
        title.textColor = r.index >= 0 ? .labelColor : .secondaryLabelColor
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var views: [NSView] = []
        if let symbol = r.symbol, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            let icon = NSImageView(image: image)
            icon.symbolConfiguration = .init(textStyle: .body, scale: .medium)
            icon.setContentHuggingPriority(.required, for: .horizontal)
            cell.imageView = icon
            views.append(icon)
        }
        views.append(title)
        if let subtitle = r.subtitle {
            let label = NSTextField(labelWithString: subtitle)
            label.font = body
            label.textColor = .secondaryLabelColor
            label.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
            views.append(label)
        }
        views.append(NSView())
        if let detail = r.detail {
            let label = NSTextField(labelWithString: detail)
            label.font = body
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingHead
            label.setContentCompressionResistancePriority(.defaultLow - 2, for: .horizontal)
            views.append(label)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        cell.textField = title
        cell.setAccessibilityLabel([r.title, r.subtitle, r.detail].compactMap { $0 }.joined(separator: ", "))
        return cell
    }
}

extension SwitcherView.Kind {
    var listLabel: String {
        switch self {
        case .notes: "Notes"
        case .commands: "Commands"
        case .pick, .prompt: "Choices"
        }
    }
}

extension NSLayoutConstraint {
    func withPriority(_ p: NSLayoutConstraint.Priority) -> NSLayoutConstraint {
        priority = p
        return self
    }
}
