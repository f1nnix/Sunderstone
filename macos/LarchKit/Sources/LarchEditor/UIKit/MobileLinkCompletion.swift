#if os(iOS)
// Wiki-link completion on iOS (docs/spec-editor.md §6.3): typing after `[[`
// lists up to 8 notes under the line (above it when the keyboard is in the
// way); a tap, or ↩ / ⇥ on a hardware keyboard, accepts; ↑ ↓ choose; ⎋, or
// the caret leaving the link, closes.

import UIKit

@MainActor
final class MobileLinkCompletion: NSObject, UITableViewDataSource, UITableViewDelegate {
    weak var editor: MobileEditorController?
    private(set) var items: [String] = []
    private(set) var selected = 0
    /// Where the query starts (just after `[[`).
    private(set) var start: Int?
    let container = UIVisualEffectView(effect: UIGlassEffect())
    let table = UITableView(frame: .zero, style: .plain)
    static let rowHeight: CGFloat = 44
    static let visibleRows = 5

    init(editor: MobileEditorController) {
        self.editor = editor
        super.init()
        container.isHidden = true
        container.cornerConfiguration = .uniformCorners(radius: 18)
        container.clipsToBounds = true
        table.dataSource = self
        table.delegate = self
        table.rowHeight = Self.rowHeight
        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.showsVerticalScrollIndicator = false
        table.register(UITableViewCell.self, forCellReuseIdentifier: "note")
        table.accessibilityLabel = "Notes"
        table.frame = container.contentView.bounds
        table.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.contentView.addSubview(table)
    }

    var isOpen: Bool { !container.isHidden }

    /// After an edit: open or refresh. `open` is false for caret moves,
    /// which only keep an open list in step or close it.
    func update(open: Bool) {
        guard let editor, let (s, q) = editor.model.linkQuery else { return close() }
        if !open, !isOpen { return }
        if !open, start != s { return close() }
        let list = editor.completions?(q) ?? []
        guard !list.isEmpty else { return close() }
        selected = start == s ? min(selected, list.count - 1) : 0
        start = s
        items = list
        table.reloadData()
        showSelection()
        place()
    }

    /// Under the caret's line, or above it when the room below is short; the
    /// names line up with the typed one.
    func place() {
        guard let editor, let tv = editor.textView, let host = container.superview,
              let range = tv.selectedTextRange else { return }
        let caret = tv.convert(tv.caretRect(for: range.end), to: host)
        let rows = CGFloat(min(items.count, Self.visibleRows))
        let height = rows * Self.rowHeight + 12
        let bounds = host.bounds.inset(by: host.safeAreaInsets)
        let width = min(max(bounds.width - 16, 200), 360)
        var y = caret.maxY + 6
        if y + height > bounds.maxY - 8, caret.minY - 6 - height >= bounds.minY + 8 { y = caret.minY - 6 - height }
        let x = min(max(caret.minX - 16, bounds.minX + 8), bounds.maxX - width - 8)
        container.frame = CGRect(x: x, y: y, width: width, height: height)
        table.contentInset = UIEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
        if container.isHidden {
            container.isHidden = false
            host.bringSubviewToFront(container)
            UIAccessibility.post(notification: .layoutChanged, argument: table)
        }
    }

    func close() {
        start = nil
        guard !items.isEmpty || isOpen else { return }
        items = []
        table.reloadData()
        container.isHidden = true
    }

    /// A hardware key while the list shows; false if it isn't one of ours.
    func handle(_ key: String) -> Bool {
        guard isOpen else { return false }
        switch key {
        case "up": move(-1)
        case "down": move(1)
        case "enter", "tab": accept(selected)
        case "escape": close()
        default: return false
        }
        return true
    }

    func move(_ d: Int) {
        guard !items.isEmpty else { return }
        selected = (selected + d + items.count) % items.count
        showSelection()
    }

    func showSelection() {
        guard selected < items.count else { return }
        table.selectRow(at: IndexPath(row: selected, section: 0), animated: false, scrollPosition: .none)
        table.scrollToRow(at: IndexPath(row: selected, section: 0), at: .none, animated: false)
    }

    func accept(_ row: Int) {
        guard let editor, let start, row < items.count, editor.model.linkQuery != nil else { return close() }
        let name = items[row]
        close()
        editor.perform(editor.model.acceptLink(name, start: start))
    }

    // MARK: Table

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { items.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "note", for: indexPath)
        var content = UIListContentConfiguration.cell()
        content.text = indexPath.row < items.count ? items[indexPath.row] : ""
        content.textProperties.lineBreakMode = .byTruncatingMiddle
        content.textProperties.numberOfLines = 1
        content.image = UIImage(systemName: "doc.text")
        content.imageProperties.tintColor = .secondaryLabel
        cell.contentConfiguration = content
        cell.backgroundColor = .clear
        var selection = UIBackgroundConfiguration.listCell()
        selection.cornerRadius = 12
        selection.backgroundInsets = NSDirectionalEdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6)
        cell.backgroundConfiguration = selection
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        accept(indexPath.row)
    }
}
#endif
