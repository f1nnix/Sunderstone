#if os(macOS)
// Quick Open (⌘O), the Command Palette (⌘P) and Daily Note…: the core's
// switcher, in a floating panel over the window — a search field and a
// list. The core filters and ranks; the panel sends what is typed, ↑ ↓,
// Return (⌘↩: in a new tab), a click and Escape, and shows its rows.
// (Minimal for now: a plain native panel.)

import AppKit
import KonijnRust

@MainActor
final class SwitcherPanel: NSPanel, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    unowned let store: AppStore
    let field = NSSearchField()
    let table = NSTableView()
    let scroll = NSScrollView()
    let emptyLabel = NSTextField(labelWithString: "")
    private var rows: [SwitcherRow] = []
    private var kind: SwitcherKind?
    private var listHeight: NSLayoutConstraint!
    private var dismissing = false

    static let width: CGFloat = 560
    static let maxRows = 10

    init(store: AppStore) {
        self.store = store
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 60),
                   styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = false
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = true
        becomesKeyOnlyIfNeeded = false
        delegate = self

        let background = NSVisualEffectView()
        background.material = .menu
        background.state = .active
        background.blendingMode = .behindWindow
        contentView = background

        field.font = .preferredFont(forTextStyle: .title3)
        field.controlSize = .large
        field.delegate = self
        field.sendsSearchStringImmediately = true
        field.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: .init("row"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .inset
        table.rowSizeStyle = .large
        table.backgroundColor = .clear
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        table.refusesFirstResponder = true
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        background.addSubview(field)
        background.addSubview(scroll)
        background.addSubview(emptyLabel)
        listHeight = scroll.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            field.topAnchor.constraint(equalTo: background.topAnchor, constant: 14),
            field.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 14),
            field.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -14),
            scroll.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 4),
            scroll.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -4),
            scroll.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -8),
            listHeight,
            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            background.widthAnchor.constraint(equalToConstant: Self.width),
        ])
    }

    override var canBecomeKey: Bool { true }

    // MARK: - From the core

    func update(_ s: SwitcherSnapshot, rows: [SwitcherRow], parent: NSWindow?) {
        let opened = kind == nil || kind != s.kind
        kind = s.kind
        field.placeholderString = s.placeholder
        field.setAccessibilityLabel(s.placeholder)
        if opened || (field.currentEditor() == nil && field.stringValue != s.query) {
            field.stringValue = s.query
        }
        self.rows = rows
        table.reloadData()
        let rowHeight = table.rowHeight + table.intercellSpacing.height
        let shown = s.empty != nil ? 2 : min(rows.count, Self.maxRows)
        listHeight.constant = CGFloat(max(shown, 0)) * rowHeight + (shown > 0 ? 4 : 0)
        emptyLabel.stringValue = s.empty ?? ""
        emptyLabel.isHidden = s.empty == nil
        if let sel = s.selected.map(Int.init), sel < rows.count {
            table.selectRowIndexes(IndexSet(integer: sel), byExtendingSelection: false)
            table.scrollRowToVisible(sel)
        } else {
            table.deselectAll(nil)
        }
        layoutIfNeeded()
        if !isVisible, let parent {
            present(over: parent)
        } else if let parent {
            place(over: parent)
        }
    }

    private func present(over parent: NSWindow) {
        dismissing = false
        place(over: parent)
        parent.addChildWindow(self, ordered: .above)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        store.updateFocus()
    }

    /// Centred over the window's content, a little below its top.
    private func place(over parent: NSWindow) {
        let size = contentView?.fittingSize ?? frame.size
        let p = parent.frame
        let top = p.maxY - (parent.frame.height - parent.contentLayoutRect.height) - 60
        setFrame(NSRect(x: p.midX - size.width / 2, y: top - size.height, width: size.width, height: size.height), display: true)
    }

    /// The core closed it.
    func dismiss() {
        dismissing = true
        parent?.removeChildWindow(self)
        orderOut(nil)
    }

    // MARK: - Input

    func controlTextDidChange(_ obj: Notification) {
        store.send(.switcher(input: .query(query: field.stringValue)))
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)):
            store.send(.switcher(input: .move(delta: -1)))
        case #selector(NSResponder.moveDown(_:)):
            store.send(.switcher(input: .move(delta: 1)))
        case #selector(NSResponder.insertNewline(_:)):
            confirm(newWindow: NSApp.currentEvent?.modifierFlags.contains(.command) == true)
        case #selector(NSResponder.cancelOperation(_:)):
            requestClose()
        default:
            return false
        }
        return true
    }

    private func confirm(newWindow: Bool) {
        if kind == .notes || kind == .days { store.flushEditors() }
        store.send(.switcher(input: .confirm(newWindow: newWindow)))
    }

    @objc func clicked() {
        let row = table.clickedRow
        guard row >= 0 else { return }
        if kind == .notes || kind == .days { store.flushEditors() }
        let newWindow = NSApp.currentEvent?.modifierFlags.contains(.command) == true
        store.send(.switcher(input: .choose(index: UInt32(row), newWindow: newWindow)))
    }

    func requestClose() {
        guard !dismissing else { return }
        store.send(.switcher(input: .close))
    }

    /// A click elsewhere closes it, as Spotlight does.
    func windowDidResignKey(_ notification: Notification) {
        if isVisible, !dismissing { requestClose() }
    }

    override func cancelOperation(_ sender: Any?) { requestClose() }

    // MARK: - Rows

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("switcher")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? SwitcherCell ?? SwitcherCell(id)
        cell.show(rows[row])
        return cell
    }
}

/// A row: the title, its quiet category after it, the detail at the end.
@MainActor
final class SwitcherCell: NSTableCellView {
    let title = NSTextField(labelWithString: "")
    let subtitle = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")

    init(_ id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        textField = title
        title.lineBreakMode = .byTruncatingTail
        subtitle.textColor = .secondaryLabelColor
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingHead
        detail.alignment = .right
        title.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [title, subtitle, NSView(), detail])
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ r: SwitcherRow) {
        title.stringValue = r.title
        subtitle.stringValue = r.subtitle ?? ""
        subtitle.isHidden = r.subtitle == nil
        detail.stringValue = r.detail ?? ""
        detail.isHidden = r.detail == nil
        setAccessibilityLabel([r.title, r.subtitle, r.detail].compactMap { $0 }.joined(separator: ", "))
    }
}
#endif
