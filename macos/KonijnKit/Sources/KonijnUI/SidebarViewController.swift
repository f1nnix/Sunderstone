#if os(macOS)
// The vault's folders and notes in a source list, the standard sidebar of
// the window's split view, drawn from the core's tree and rows
// (docs/spec-app.md §3.2).
//
// The tree is the user's: a click only selects (a folder or a note), a
// double click or Return opens a note or toggles a folder. The core keeps
// what is expanded and selected (every window's sidebar shows the same);
// a click, a chevron or a rename here goes to the core, which answers with
// new rows.

public import AppKit
import KonijnRust

/// An outline item (NSOutlineView needs reference identity).
final class SidebarNode: NSObject {
    let path: String
    let name: String
    let isFolder: Bool
    var children: [SidebarNode] = []

    init(_ n: TreeNode) {
        path = n.path
        name = n.name
        isFolder = n.folder
    }

    /// The folder a new note or folder made from this row goes in.
    var folderPath: String {
        isFolder ? path : (path.split(separator: "/").dropLast().joined(separator: "/"))
    }
}

@MainActor
public final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
    unowned let store: AppStore
    let outline = SidebarOutlineView()
    private(set) var roots: [SidebarNode] = []
    private var byPath: [String: SidebarNode] = [:]
    /// Set while the outline is made to match the core (its own
    /// notifications are not the user's then).
    private var applying = false
    /// The row whose name is being edited.
    private var renaming: String?

    init(store: AppStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    public override func loadView() {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let column = NSTableColumn(identifier: .init("name"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        // The sidebar's own material shows through.
        outline.backgroundColor = .clear
        outline.rowSizeStyle = .default
        outline.floatsGroupRows = false
        outline.autoresizesOutlineColumn = true
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(doubleClicked)
        outline.onOpenSelection = { [weak self] newWindow in self?.openSelection(newWindow: newWindow) }
        outline.allowsEmptySelection = true
        outline.setAccessibilityLabel("Notes")
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        scroll.documentView = outline
        view = scroll
        rebuild()
        applyRows()
    }

    // MARK: - From the core

    /// The core's tree or rows moved.
    func update(treeMoved: Bool, rowsMoved: Bool) {
        guard isViewLoaded else { return }
        if treeMoved { rebuild() }
        if treeMoved || rowsMoved { applyRows() }
    }

    /// The items, from the core's flat depth-first tree.
    private func rebuild() {
        var roots: [SidebarNode] = []
        var byPath: [String: SidebarNode] = [:]
        var stack: [(node: SidebarNode, depth: UInt32)] = []
        for t in store.tree {
            let n = SidebarNode(t)
            byPath[n.path] = n
            while let last = stack.last, last.depth >= t.depth { stack.removeLast() }
            if let parent = stack.last { parent.node.children.append(n) } else { roots.append(n) }
            if t.folder { stack.append((n, t.depth)) }
        }
        let scroll = outline.enclosingScrollView?.contentView.bounds.origin
        applying = true
        self.roots = roots
        self.byPath = byPath
        outline.reloadData()
        applying = false
        if let scroll, let clip = outline.enclosingScrollView?.contentView {
            clip.scroll(to: scroll)
            outline.enclosingScrollView?.reflectScrolledClipView(clip)
        }
    }

    /// Expanded folders, the selection and a rename, as the core's rows say.
    private func applyRows() {
        let rows = store.rows
        let expanded = Set(rows.lazy.filter { $0.folder && $0.expanded }.map(\.path))
        applying = true
        defer { applying = false }
        func walk(_ list: [SidebarNode]) {
            for n in list where n.isFolder {
                let want = expanded.contains(n.path)
                if want != outline.isItemExpanded(n) {
                    if want { outline.expandItem(n) } else { outline.collapseItem(n) }
                }
                if want { walk(n.children) }
            }
        }
        walk(roots)
        let selected = rows.first(where: \.selected).flatMap { byPath[$0.path] }
        let row = selected.map { outline.row(forItem: $0) } ?? -1
        if row >= 0 {
            if outline.selectedRow != row { outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        } else if outline.selectedRow >= 0 {
            outline.deselectAll(nil)
        }
        if let r = rows.first(where: \.renaming) {
            if renaming != r.path { beginEditing(r.path) }
        } else if let path = renaming {
            renaming = nil
            endEditing(path)
        }
    }

    /// Reveal in Sidebar: the core opened the folders and selected the row;
    /// scroll it into view.
    func reveal(_ path: String) {
        guard let n = byPath[path] else { return }
        let row = outline.row(forItem: n)
        if row >= 0 { outline.scrollRowToVisible(row) }
    }

    var selectedNode: SidebarNode? {
        let row = outline.selectedRow
        return row >= 0 ? outline.item(atRow: row) as? SidebarNode : nil
    }

    // MARK: - Data source and delegate

    public func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? SidebarNode)?.children.count ?? roots.count
    }

    public func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? SidebarNode)?.children[index] ?? roots[index]
    }

    public func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? SidebarNode)?.isFolder ?? false
    }

    public func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? SidebarNode else { return nil }
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = outlineView.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? {
            let c = NSTableCellView()
            c.identifier = id
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            image.setContentHuggingPriority(.required, for: .horizontal)
            image.setContentCompressionResistancePriority(.required, for: .horizontal)
            let text = NSTextField(labelWithString: "")
            text.translatesAutoresizingMaskIntoConstraints = false
            text.lineBreakMode = .byTruncatingTail
            text.setContentHuggingPriority(.defaultLow, for: .horizontal)
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            text.delegate = self
            c.addSubview(image)
            c.addSubview(text)
            c.imageView = image
            c.textField = text
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: c.leadingAnchor),
                image.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6),
                text.trailingAnchor.constraint(equalTo: c.trailingAnchor),
                text.centerYAnchor.constraint(equalTo: c.centerYAnchor),
            ])
            return c
        }()
        cell.imageView?.image = NSImage(systemSymbolName: item.isFolder ? "folder" : "doc.text", accessibilityDescription: nil)
        cell.textField?.stringValue = item.name
        cell.textField?.isEditable = false
        cell.setAccessibilityLabel(item.isFolder ? "\(item.name), folder" : item.name)
        return cell
    }

    public func outlineViewItemDidExpand(_ notification: Notification) {
        guard !applying, let n = notification.userInfo?["NSObject"] as? SidebarNode else { return }
        store.send(.sidebar(input: .setExpanded(path: n.path, expanded: true)))
    }

    public func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !applying, let n = notification.userInfo?["NSObject"] as? SidebarNode else { return }
        store.send(.sidebar(input: .setExpanded(path: n.path, expanded: false)))
    }

    public func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !applying else { return }
        store.send(.sidebar(input: .select(path: selectedNode?.path)))
    }

    // MARK: - Opening

    /// A double click: open a note (⌘: in a new tab), open or close a folder.
    @objc func doubleClicked() {
        let row = outline.clickedRow
        guard row >= 0, let n = outline.item(atRow: row) as? SidebarNode else { return }
        open(n, newWindow: NSApp.currentEvent?.modifierFlags.contains(.command) == true)
    }

    /// Return or ⌘↓ on the selection (⌘↩: in a new tab).
    func openSelection(newWindow: Bool) {
        if let n = selectedNode { open(n, newWindow: newWindow) }
    }

    func open(_ n: SidebarNode, newWindow: Bool) {
        if !n.isFolder { store.flushEditors() }
        store.send(.sidebar(input: .open(path: n.path, newWindow: newWindow)))
    }

    // MARK: - Context menu

    public func menuNeedsUpdate(_ menu: NSMenu) {
        fillMenu(menu, row: outline.clickedRow)
    }

    /// The context menu of row `row` (-1: the empty area).
    func fillMenu(_ menu: NSMenu, row: Int) {
        menu.removeAllItems()
        let n = row >= 0 ? outline.item(atRow: row) as? SidebarNode : nil
        let folder = n?.folderPath
        func add(_ title: String, _ symbol: String, _ input: @escaping () -> Input?) {
            let item = ActionMenuItem(title, symbol: symbol) { [weak self] in
                guard let self, let i = input() else { return }
                self.store.flushEditors()
                self.store.send(i)
            }
            menu.addItem(item)
        }
        // Finder's order: opening first, making new items, then the item's
        // own (Rename, Reveal in Finder), Move to Trash last on its own.
        if let n, !n.isFolder {
            add("Open in New Tab", "plus.square.on.square") { .sidebar(input: .open(path: n.path, newWindow: true)) }
            if (n.path as NSString).pathExtension.lowercased() == "md" {
                // Beside every note, in the inspector (a pane that is the note).
                add("Add to Panes", "rectangle.stack.badge.plus") { .files(input: .addToPanes(path: n.path)) }
            }
            menu.addItem(.separator())
        }
        add("New Note", "square.and.pencil") { .files(input: .newNote(folder: folder)) }
        add("New Folder", "folder.badge.plus") { .files(input: .newFolder(folder: folder)) }
        if let n, n.isFolder {
            // Search Notes in it: only its notes (by name; Tab: in the text).
            add("Search in Folder…", "magnifyingglass") { .switcher(input: .openSearch(folder: n.path, fullText: false)) }
        }
        // Agents in a folder, or (the empty area) in the vault.
        if n == nil || n?.isFolder == true {
            addAgentItems(menu, folder: folder ?? "")
        }
        guard let n else { return }
        menu.addItem(.separator())
        add("Rename", "pencil") { .sidebar(input: .beginRename(path: n.path)) }
        add("Reveal in Finder", "finder") { .files(input: .reveal(path: n.path)) }
        menu.addItem(.separator())
        add("Move to Trash", "trash") { .files(input: .trash(path: n.path)) }
    }

    /// Ask Agent Here…, Run Skill ▸ (the skills an agent in `folder` gets:
    /// its own and those above it; ⌥ edits one), Run Script ▸ (when it has
    /// scripts) and New Skill…, for `folder` (`""`: the vault).
    func addAgentItems(_ menu: NSMenu, folder: String) {
        guard store.commandsByID["agent.ask"]?.enabled == true else { return }
        let send = { [weak self] (input: Input) in
            guard let self else { return }
            self.store.flushEditors()
            self.store.send(input)
        }
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(folder.isEmpty ? "Ask Agent in Vault…" : "Ask Agent Here…", symbol: "sparkles") {
            send(.switcher(input: .openAgent(panel: .ask, folder: folder)))
        })
        let skills = store.core.folderAgentContext(folder: folder)?.skills ?? []
        let sub = NSMenu()
        for k in skills {
            let run = ActionMenuItem(k.name) {
                send(.agent(input: .start(folder: folder, skill: k.name, prompt: nil, note: nil)))
            }
            run.toolTip = k.description.isEmpty ? nil : k.description
            sub.addItem(run)
            let edit = ActionMenuItem("Edit “\(k.name)”") { [weak self] in
                guard let self, let w = self.store.activeWindow?.id ?? self.store.snapshot.activeWindow else { return }
                send(.window(window: w, input: .open(path: k.path, newWindow: false)))
            }
            edit.isAlternate = true
            edit.keyEquivalentModifierMask = .option
            sub.addItem(edit)
        }
        if !skills.isEmpty { sub.addItem(.separator()) }
        sub.addItem(ActionMenuItem("Choose a Skill…", symbol: "list.bullet") {
            send(.switcher(input: .openAgent(panel: .runSkill, folder: folder)))
        })
        let runSkill = NSMenuItem(title: "Run Skill", action: nil, keyEquivalent: "")
        runSkill.image = NSImage(systemSymbolName: "play.circle", accessibilityDescription: nil)
        runSkill.submenu = sub
        menu.addItem(runSkill)
        addScriptItems(menu, folder: folder, send: send)
        menu.addItem(ActionMenuItem("New Skill…", symbol: "plus.circle") {
            send(.switcher(input: .openAgent(panel: .newSkill, folder: folder)))
        })
    }

    /// Run Script ▸: the scripts `folder` can run (its `.konijn/scripts`
    /// and those above it; the description as the tooltip; ⌥ reveals the
    /// file in the Finder), only when there are some. They run for
    /// `folder`, in it.
    func addScriptItems(_ menu: NSMenu, folder: String, send: @escaping (Input) -> Void) {
        let scripts = store.core.folderScripts(folder: folder)
        guard !scripts.isEmpty else { return }
        let sub = NSMenu()
        for s in scripts {
            let run = ActionMenuItem(s.name) { send(.script(input: .run(name: s.name, folder: folder))) }
            run.toolTip = s.description.isEmpty ? nil : s.description
            sub.addItem(run)
            let reveal = ActionMenuItem("Reveal “\(s.name)” in Finder") { send(.files(input: .reveal(path: s.path))) }
            reveal.isAlternate = true
            reveal.keyEquivalentModifierMask = .option
            sub.addItem(reveal)
        }
        let runScript = NSMenuItem(title: "Run Script", action: nil, keyEquivalent: "")
        runScript.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)
        runScript.submenu = sub
        menu.addItem(runScript)
    }

    // MARK: - Inline rename

    private func cell(_ path: String) -> NSTableCellView? {
        guard let n = byPath[path] else { return nil }
        let row = outline.row(forItem: n)
        guard row >= 0 else { return nil }
        outline.scrollRowToVisible(row)
        return outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView
    }

    private func beginEditing(_ path: String) {
        guard let field = cell(path)?.textField else { return }
        renaming = path
        field.isEditable = true
        view.window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    private func endEditing(_ path: String) {
        guard let field = cell(path)?.textField else { return }
        if field.currentEditor() != nil { view.window?.makeFirstResponder(outline) }
        field.isEditable = false
        field.stringValue = byPath[path]?.name ?? field.stringValue
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard let path = renaming, let field = control as? NSTextField else { return false }
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)):
            renaming = nil
            field.stringValue = byPath[path]?.name ?? ""
            field.isEditable = false
            view.window?.makeFirstResponder(outline)
            store.send(.sidebar(input: .cancelRename))
            return true
        default:
            return false
        }
    }

    /// Return, Tab or a click elsewhere: the name as typed.
    public func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, let path = renaming else { return }
        renaming = nil
        field.isEditable = false
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        store.send(.sidebar(input: .commitRename(path: path, name: name)))
        if view.window?.firstResponder == nil || view.window?.firstResponder === view.window { view.window?.makeFirstResponder(outline) }
    }
}

/// An AppKit menu item that runs a closure.
@MainActor
final class ActionMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(_ title: String, symbol: String? = nil, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func fire() { handler() }
}

/// The outline: Return / Enter and ⌘↓ open the selection, as in Finder
/// (⌘↩: in a new tab).
final class SidebarOutlineView: NSOutlineView {
    var onOpenSelection: ((Bool) -> Void)?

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
