#if os(macOS)
// The vault's folders and notes in a source list (docs/spec-app.md §3.2).
//
// The tree is the user's: a click only selects (a folder or a note), a
// double click or Return opens a note or toggles a folder. Opening a note
// elsewhere selects its row only when the row is already visible — the tree
// never expands or scrolls by itself; File ▸ Reveal in Sidebar does that.

public import AppKit
public import KonijnCore
import KonijnDesign

/// An outline item (NSOutlineView needs reference identity).
final class SidebarItem: NSObject {
    let url: URL
    let name: String
    let isFolder: Bool
    let fileID: FileID
    var children: [SidebarItem]

    init(_ node: VaultNode) {
        url = node.url
        name = node.name
        isFolder = node.isFolder
        fileID = node.fileID
        children = node.children.map(SidebarItem.init)
    }

    var key: String { url.standardizedFileURL.path(percentEncoded: false).trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
}

@MainActor
public final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
    let outline = SidebarOutlineView()
    var roots: [SidebarItem] = []
    /// Expanded folders, by path; kept across rescans and followed through
    /// renames by file identity.
    var expanded: Set<String> = []
    var expandedIDs: [FileID: String] = [:]
    /// The open note (not necessarily the selection).
    var active: URL?
    var renaming: URL?
    /// Open a note (in a new tab: with ⌘, or Open in New Tab).
    var onOpen: ((URL, Bool) -> Void)?
    weak var workspace: MainWindowController?

    public override func loadView() {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        // The window's backdrop shows through (MainWindowController); the
        // first row sits 4 pt under the 44 pt title strip, as in the Rust app.
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: SidebarMetrics.top, left: 0, bottom: SidebarMetrics.bottom, right: 0)
        let column = NSTableColumn(identifier: .init("name"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.backgroundColor = .clear
        outline.rowSizeStyle = .default
        outline.indentationPerLevel = SidebarMetrics.indent
        outline.floatsGroupRows = false
        outline.autoresizesOutlineColumn = true
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(doubleClicked)
        outline.onOpenSelection = { [weak self] newTab in self?.openSelection(inNewTab: newTab) }
        outline.allowsEmptySelection = true
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        scroll.documentView = outline
        view = scroll
    }

    // MARK: Data

    public func show(_ tree: [VaultNode]) {
        // Follow expanded folders that moved (same file identity, new path).
        var nextExpanded = expanded
        let items = tree.map(SidebarItem.init)
        func walk(_ list: [SidebarItem]) {
            for i in list where i.isFolder {
                if let old = expandedIDs[i.fileID], old != i.key, expanded.contains(old) {
                    nextExpanded.remove(old)
                    nextExpanded.insert(i.key)
                }
                walk(i.children)
            }
        }
        walk(items)
        expanded = nextExpanded
        // Keep the user's selection through the reload (and a rename or move:
        // by file identity), and where the list was scrolled.
        let selectedID = selectedItem?.fileID
        let scroll = outline.enclosingScrollView?.contentView.bounds.origin
        roots = items
        outline.reloadData()
        restoreExpansion(roots)
        if let selectedID, let item = item(withID: selectedID), select(item) {
        } else if let active, let item = item(for: active) {
            select(item)
        }
        if let scroll, let clip = outline.enclosingScrollView?.contentView {
            clip.scroll(to: scroll)
            outline.enclosingScrollView?.reflectScrolledClipView(clip)
        }
        rememberIDs()
    }

    func rememberIDs() {
        expandedIDs = [:]
        func walk(_ list: [SidebarItem]) {
            for i in list where i.isFolder {
                expandedIDs[i.fileID] = i.key
                walk(i.children)
            }
        }
        walk(roots)
    }

    func restoreExpansion(_ list: [SidebarItem]) {
        for i in list where i.isFolder && expanded.contains(i.key) {
            outline.expandItem(i)
            restoreExpansion(i.children)
        }
    }

    func item(for url: URL) -> SidebarItem? {
        let key = url.standardizedFileURL.path(percentEncoded: false).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        func find(_ list: [SidebarItem]) -> SidebarItem? {
            for i in list {
                if i.key == key { return i }
                if i.isFolder, key.hasPrefix(i.key + "/"), let f = find(i.children) { return f }
            }
            return nil
        }
        return find(roots)
    }

    func item(withID id: FileID) -> SidebarItem? {
        func find(_ list: [SidebarItem]) -> SidebarItem? {
            for i in list {
                if i.fileID == id { return i }
                if i.isFolder, let f = find(i.children) { return f }
            }
            return nil
        }
        return find(roots)
    }

    var selectedItem: SidebarItem? {
        let row = outline.selectedRow
        return row >= 0 ? outline.item(atRow: row) as? SidebarItem : nil
    }

    /// Select `item` if its row is visible (its folders are open); no scrolling.
    @discardableResult
    func select(_ item: SidebarItem) -> Bool {
        let row = outline.row(forItem: item)
        guard row >= 0 else { return false }
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        return true
    }

    /// The open note changed. Its row is selected if it is visible; otherwise
    /// a selected note (which would look open) is deselected, a selected
    /// folder stays. The tree neither expands nor scrolls.
    public func setActive(_ url: URL?) {
        active = url
        if let url, let item = item(for: url), select(item) { return }
        if let s = selectedItem, !s.isFolder { outline.deselectAll(nil) }
    }

    /// Show `url` in the tree: open its folders, select it, scroll it into view.
    public func reveal(_ url: URL) {
        guard let item = item(for: url) else { return }
        var chain: [SidebarItem] = []
        func path(_ list: [SidebarItem]) -> Bool {
            for i in list {
                if i === item { return true }
                if i.isFolder, path(i.children) {
                    chain.insert(i, at: 0)
                    return true
                }
            }
            return false
        }
        _ = path(roots)
        for folder in chain {
            outline.expandItem(folder)
            expanded.insert(folder.key)
        }
        let row = outline.row(forItem: item)
        guard row >= 0 else { return }
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        outline.scrollRowToVisible(row)
    }

    public func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? SidebarItem)?.children.count ?? roots.count
    }

    public func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? SidebarItem)?.children[index] ?? roots[index]
    }

    public func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? SidebarItem)?.isFolder ?? false
    }

    public func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? SidebarItem else { return nil }
        let id = NSUserInterfaceItemIdentifier("cell")
        // Just the name, as in the Rust app: no icons; folders have the
        // outline's own disclosure chevron.
        let cell = outlineView.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? {
            let c = NSTableCellView()
            c.identifier = id
            let text = NSTextField(labelWithString: "")
            text.translatesAutoresizingMaskIntoConstraints = false
            text.lineBreakMode = .byTruncatingTail
            text.delegate = self
            c.addSubview(text)
            c.textField = text
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: c.leadingAnchor),
                text.trailingAnchor.constraint(equalTo: c.trailingAnchor),
                text.centerYAnchor.constraint(equalTo: c.centerYAnchor),
            ])
            return c
        }()
        cell.textField?.stringValue = item.name
        cell.textField?.isEditable = false
        cell.setAccessibilityLabel(item.isFolder ? "\(item.name), folder" : item.name)
        return cell
    }

    public func outlineViewItemDidExpand(_ notification: Notification) {
        if let i = notification.userInfo?["NSObject"] as? SidebarItem { expanded.insert(i.key) }
    }

    public func outlineViewItemDidCollapse(_ notification: Notification) {
        if let i = notification.userInfo?["NSObject"] as? SidebarItem { expanded.remove(i.key) }
    }

    // MARK: Opening

    /// A double click: open a note (⌘: in a new tab), open or close a folder.
    @objc func doubleClicked() {
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) as? SidebarItem else { return }
        open(item, inNewTab: NSApp.currentEvent?.modifierFlags.contains(.command) == true)
    }

    /// Return or ⌘↓ on the selection (⌘↩: in a new tab).
    func openSelection(inNewTab: Bool = false) {
        if let item = selectedItem { open(item, inNewTab: inNewTab) }
    }

    func open(_ item: SidebarItem, inNewTab: Bool = false) {
        if item.isFolder {
            if outline.isItemExpanded(item) { outline.collapseItem(item) } else { outline.expandItem(item) }
        } else {
            onOpen?(item.url, inNewTab)
        }
    }

    // MARK: Context menu

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outline.clickedRow
        let item = row >= 0 ? outline.item(atRow: row) as? SidebarItem : nil
        let dir = item.map { $0.isFolder ? $0.url : $0.url.deletingLastPathComponent() }
        func add(_ title: String, _ symbol: String, _ action: @escaping () -> Void) {
            let mi = NSMenuItem(title: title, action: #selector(runMenuAction(_:)), keyEquivalent: "")
            mi.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            mi.target = self
            mi.representedObject = MenuAction(action)
            menu.addItem(mi)
        }
        add("New Note", "square.and.pencil") { [weak self] in self?.workspace?.createNote(in: dir ?? self?.workspace?.vault?.root) }
        add("New Folder", "folder.badge.plus") { [weak self] in self?.workspace?.createFolder(in: dir ?? self?.workspace?.vault?.root) }
        guard let item else { return }
        menu.addItem(.separator())
        if !item.isFolder {
            add("Open in New Tab", "plus.square.on.square") { [weak self] in self?.onOpen?(item.url, true) }
            menu.addItem(.separator())
        }
        add("Rename", "pencil") { [weak self] in self?.beginRename(item.url) }
        add("Reveal in Finder", "finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
        menu.addItem(.separator())
        add("Move to Trash", "trash") { [weak self] in self?.workspace?.trash(item.url) }
    }

    @objc func runMenuAction(_ sender: NSMenuItem) {
        (sender.representedObject as? MenuAction)?.run()
    }

    // MARK: Inline rename

    public func beginRename(_ url: URL) {
        reveal(url)
        guard let item = item(for: url) else { return }
        let row = outline.row(forItem: item)
        guard row >= 0, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView, let field = cell.textField else { return }
        renaming = url
        field.isEditable = true
        view.window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    public func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, let url = renaming else { return }
        renaming = nil
        field.isEditable = false
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, name != url.deletingPathExtension().lastPathComponent {
            if workspace?.rename(url, to: name) == nil { field.stringValue = url.deletingPathExtension().lastPathComponent }
        } else {
            field.stringValue = url.hasDirectoryPath ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        }
    }
}

final class MenuAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
}

/// The Rust app's row geometry (docs/spec-app.md §3.2), in points: rows
/// keep 10 at the left, a level indents 13, the chevron takes 14 and the
/// name starts 1.5 after it. The selection pill is the system's own (a
/// source list draws it itself, at its own insets).
enum SidebarMetrics {
    static let left: CGFloat = 10
    static let right: CGFloat = 4
    static let padding: CGFloat = 2
    static let indent: CGFloat = 13
    static let chevron: CGFloat = 14
    static let gap: CGFloat = 1.5
    /// The first row's top, level with the card's, under the title strip
    /// (less the 10 a source list adds above its first row).
    static let top: CGFloat = CardMetrics.titleStrip - 10
    static let bottom: CGFloat = 10
}

/// The outline: Return / Enter and ⌘↓ open the selection, as in Finder
/// (⌘↩: in a new tab).
final class SidebarOutlineView: NSOutlineView {
    var onOpenSelection: ((Bool) -> Void)?

    /// Where a row's chevron starts: inside the pill, one indent per level.
    private func chevronX(_ row: Int) -> CGFloat {
        SidebarMetrics.left + SidebarMetrics.padding + CGFloat(max(level(forRow: row), 0)) * SidebarMetrics.indent
    }

    override func frameOfOutlineCell(atRow row: Int) -> NSRect {
        let frame = super.frameOfOutlineCell(atRow: row)
        guard !frame.isEmpty else { return frame }
        let r = rect(ofRow: row)
        return NSRect(x: chevronX(row), y: r.minY, width: SidebarMetrics.chevron, height: r.height)
    }

    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        let r = rect(ofRow: row)
        let x = chevronX(row) + SidebarMetrics.chevron + SidebarMetrics.gap
        let right = r.maxX - SidebarMetrics.right - SidebarMetrics.padding
        return NSRect(x: x, y: r.minY, width: max(right - x, 0), height: r.height)
    }

    /// A click in an inactive window selects at once, as in Finder's sidebar.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function])
        switch (event.keyCode, mods) {
        case (36, []), (76, []), (125, [.command]):
            onOpenSelection?(false)
        case (36, [.command]), (76, [.command]):
            onOpenSelection?(true)
        default:
            super.keyDown(with: event)
        }
    }
}
#endif
