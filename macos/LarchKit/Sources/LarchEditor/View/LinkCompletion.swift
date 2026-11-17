#if os(macOS)
// Wiki-link completion (docs/spec-editor.md §6.3): typing after `[[` lists
// up to 8 notes under the caret; ↑/↓ choose, ↩ or ⇥ accept, ⎋ closes.

public import AppKit

@MainActor
final class LinkCompletion: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    weak var textView: EditorTextView?
    var items: [String] = []
    var selected = 0
    /// Where the query starts (just after `[[`).
    var start: Int?
    let panel: NSPanel
    let table = NSTableView()
    var provider: ((String) -> [String])?

    /// A menu's metrics.
    enum Metrics {
        static let cornerRadius: CGFloat = 10
        static let inset: CGFloat = 5
        static let rowHeight: CGFloat = 22
        static let minWidth: CGFloat = 200
        static let maxWidth: CGFloat = 360
    }

    init(textView: EditorTextView) {
        self.textView = textView
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Metrics.minWidth, height: 100),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        panel.isFloatingPanel = true
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.setAccessibilityRole(.list)
        let effect = NSVisualEffectView()
        effect.material = .menu
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = Metrics.cornerRadius
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        let column = NSTableColumn(identifier: .init("note"))
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.rowHeight = Metrics.rowHeight
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        table.refusesFirstResponder = true
        table.setAccessibilityLabel("Notes")
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: effect.topAnchor, constant: Metrics.inset),
            scroll.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -Metrics.inset),
            scroll.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: Metrics.inset),
            scroll.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -Metrics.inset),
        ])
        panel.contentView = effect
    }

    var isOpen: Bool { panel.isVisible }

    /// `[[` before the caret on its line, and the query after it.
    func query() -> (start: Int, text: String)? {
        guard let tv = textView, let m = tv.model else { return nil }
        let r = tv.selectedRange()
        guard r.length == 0 else { return nil }
        let lr = m.lineRange(m.lineOf(r.location))
        let before = m.slice(lr.lowerBound..<r.location) as NSString
        let open = before.range(of: "[[", options: .backwards)
        guard open.location != NSNotFound else { return nil }
        let q = before.substring(from: open.location + 2)
        guard !q.contains("]]"), !q.contains("|"), !q.contains("#") else { return nil }
        return (lr.lowerBound + open.location + 2, q)
    }

    /// After an edit: open or refresh. `open` is false for caret moves,
    /// which only keep an open list in step or close it.
    func update(open: Bool) {
        guard let (s, q) = query() else { return close() }
        if !open, !isOpen { return }
        if !open, start != s { return close() }
        let list = provider?(q) ?? []
        guard !list.isEmpty else { return close() }
        selected = start == s ? min(selected, list.count - 1) : 0
        start = s
        items = list
        table.reloadData()
        table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
        place()
    }

    func place() {
        guard let tv = textView, let window = tv.window else { return }
        let height = CGFloat(items.count) * Metrics.rowHeight + 2 * Metrics.inset
        let font = NSFont.menuFont(ofSize: 0)
        let widest = items.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        let width = min(max(ceil(widest) + 2 * (Metrics.inset + 10), Metrics.minWidth), Metrics.maxWidth)
        var caret = tv.firstRect(forCharacterRange: tv.selectedRange(), actualRange: nil)
        if caret.isEmpty, caret.origin == .zero { caret = window.convertToScreen(tv.convert(tv.bounds, to: nil)) }
        // The text in the rows lines up with the typed name.
        var origin = NSPoint(x: caret.minX - Metrics.inset - 10, y: caret.minY - 4 - height)
        if let screen = window.screen ?? NSScreen.main {
            if origin.y < screen.visibleFrame.minY + 8 { origin.y = caret.maxY + 4 }
            origin.x = min(origin.x, screen.visibleFrame.maxX - width - 8)
        }
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
        if !panel.isVisible {
            window.addChildWindow(panel, ordered: .above)
            panel.orderFront(nil)
        }
    }

    func close() {
        start = nil
        items = []
        guard panel.isVisible else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    /// The editor's keys while the list is open.
    func handles(_ selector: Selector) -> Bool {
        guard isOpen else { return false }
        switch selector {
        case #selector(NSResponder.moveUp(_:)):
            move(-1)
        case #selector(NSResponder.moveDown(_:)):
            move(1)
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)):
            accept(selected)
        case #selector(NSResponder.cancelOperation(_:)):
            close()
        default:
            return false
        }
        return true
    }

    func move(_ d: Int) {
        guard !items.isEmpty else { return }
        selected = (selected + d + items.count) % items.count
        table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
        table.scrollRowToVisible(selected)
    }

    @objc func clicked() {
        let row = table.clickedRow
        if row >= 0 { accept(row) }
    }

    /// The name replaces the text up to the first `]]`, `|` or `#`, keeping
    /// an alias or heading and the closing brackets.
    func accept(_ row: Int) {
        guard let tv = textView, let m = tv.model, let start, row < items.count, let (_, _) = query() else { return close() }
        let word = items[row]
        close()
        let lineEnd = m.lineRange(m.lineOf(start)).upperBound
        let rest = m.slice(start..<lineEnd) as NSString
        var stop: (Int, String)?
        for token in ["]]", "|", "#"] {
            let f = rest.range(of: token)
            if f.location != NSNotFound, stop.map({ f.location < $0.0 }) ?? true { stop = (f.location, token) }
        }
        let end = start + (stop?.0 ?? rest.length)
        let insert = stop == nil ? word + "]]" : word
        let caret: Int
        switch stop?.1 {
        case "|", "#": caret = start + word.utf16.count
        default: caret = start + word.utf16.count + 2
        }
        tv.perform(.edit([TextEdit(start..<end, insert)], selection: .caret(caret), kind: .other))
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        MenuSelectionRowView(radius: Metrics.cornerRadius - Metrics.inset)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = NSTableCellView()
        let text = NSTextField(labelWithString: items[row])
        text.font = .menuFont(ofSize: 0)
        text.lineBreakMode = .byTruncatingMiddle
        text.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(text)
        cell.textField = text
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if table.selectedRow >= 0 { selected = table.selectedRow }
    }
}

/// A selected row as menus draw it: a rounded accent shape with white text,
/// emphasized even though the keyboard stays in the text (or search field).
public final class MenuSelectionRowView: NSTableRowView {
    let radius: CGFloat

    public init(radius: CGFloat) {
        self.radius = radius
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    public override var isEmphasized: Bool {
        get { true }
        set {}
    }

    public override func drawSelection(in dirtyRect: NSRect) {
        NSColor.selectedContentBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
}
#endif
