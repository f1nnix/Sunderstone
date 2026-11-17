#if os(macOS)
// The main window: the vault's sidebar and the note (or the planner), and
// everything that happens to the vault (docs/spec-app.md §2).

public import AppKit
public import LarchCore
public import LarchEditor
import LarchMarkdown
import LarchSync
import LarchDataview
import LarchPlugins

@MainActor
public final class MainWindowController: NSWindowController, NSWindowDelegate, AppActions, EditorControllerDelegate, NSToolbarDelegate, NSMenuItemValidation {
    public let split = WorkspaceSplitViewController()
    lazy var backdrop = BackdropViewController(split)
    public let sidebar = SidebarViewController()
    public let content = ContentViewController()
    public var editor: EditorController { content.editor }

    public private(set) var vault: Vault?
    public private(set) var index: VaultIndex?
    var watcher: (any VaultMonitor)?
    var pollTimer: Timer?
    var tick = 0
    var rescanRunning = false
    var rescanQueued = false
    var noteMissing = false
    var state = AppState.load()

    // History (Back / Forward), in memory only.
    var history: [URL] = []
    var historyIndex = -1
    var navigating = false

    public var onVaultChanged: ((Vault?) -> Void)?

    public init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 780),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Larch"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.minSize = NSSize(width: 520, height: 360)
        // Scripted runs leave the user's window and sidebar sizes alone.
        if !SupportFolder.ephemeral { window.setFrameAutosaveName("LarchMain") }
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.delegate = self

        // The Rust app's layout (docs/spec-app.md §2.1): the sidebar sits on
        // the window's backdrop and the note is a card beside it. A plain
        // split item, not a system sidebar (whose own glass panel can't be
        // turned off); it still collapses, resizes and animates natively.
        let sidebarItem = NSSplitViewItem(viewController: sidebar)
        sidebarItem.minimumThickness = 180
        sidebarItem.maximumThickness = 460
        sidebarItem.canCollapse = true
        sidebarItem.holdingPriority = NSLayoutConstraint.Priority(260)
        sidebarItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        sidebarItem.isCollapsed = !state.sidebarVisible
        let contentItem = NSSplitViewItem(viewController: content)
        contentItem.minimumThickness = 320
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(contentItem)
        window.contentViewController = backdrop
        window.setContentSize(NSSize(width: 1180, height: 780))
        if window.frameAutosaveName.isEmpty || !window.setFrameUsingName("LarchMain") { window.center() }
        // 250 pt the first time; afterwards the user's width.
        let autosave = "LarchSplit"
        let saved = !SupportFolder.ephemeral && UserDefaults.standard.object(forKey: "NSSplitView Subview Frames \(autosave)") != nil
        if !SupportFolder.ephemeral { split.splitView.autosaveName = autosave }
        if !saved {
            split.splitView.layoutSubtreeIfNeeded()
            split.splitView.setPosition(250, ofDividerAt: 0)
        }

        let toolbar = NSToolbar(identifier: "LarchMain")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified

        AppServices.shared.onSettingsChanged.append { [weak self] new, old in
            if new.vaultColors != old.vaultColors { self?.applyVaultColor() }
        }
        sidebar.onOpen = { [weak self] url in self?.open(url) }
        sidebar.workspace = self
        editor.delegate = self
        content.workspace = self
        NotificationCenter.default.addObserver(self, selector: #selector(sidebarCollapsedChanged), name: NSSplitView.didResizeSubviewsNotification, object: split.splitView)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: - Toolbar

    static let sidebarItemID = NSToolbarItem.Identifier("md.larch.sidebar")

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.sidebarItemID, .flexibleSpace]
    }

    /// The sidebar button stays beside the traffic lights, also while the
    /// sidebar slides under it, so a second click undoes the first.
    public func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard id == Self.sidebarItemID else { return NSToolbarItem(itemIdentifier: id) }
        let item = NSToolbarItem(itemIdentifier: id)
        item.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: "Sidebar")
        item.label = "Sidebar"
        item.paletteLabel = "Sidebar"
        item.isBordered = true
        item.action = #selector(toggleVaultSidebar(_:))
        item.target = self
        item.toolTip = sidebarShown ? "Hide Sidebar" : "Show Sidebar"
        return item
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.sidebarItemID, .flexibleSpace]
    }

    /// The open vault's colour on the sidebar's glass (Settings ▸ Appearance).
    func applyVaultColor() {
        let path = vault?.root.path(percentEncoded: false)
        backdrop.setTint(VaultColor.of(path, in: AppServices.shared.settings).color)
    }

    var sidebarShown: Bool { !(split.splitViewItems.first?.isCollapsed ?? true) }

    /// View ▸ Show / Hide Sidebar (⌘\, ⌃⌘S) and the sidebar button: the
    /// split view's own collapse animation.
    @objc public func toggleVaultSidebar(_ sender: Any?) {
        guard let item = split.splitViewItems.first else { return }
        item.animator().isCollapsed = !item.isCollapsed
    }

    @objc func sidebarCollapsedChanged() {
        AppServices.shared.pluginsStateChanged()
        let visible = !(split.splitViewItems.first?.isCollapsed ?? false)
        window?.toolbar?.items.first { $0.itemIdentifier == Self.sidebarItemID }?.toolTip = visible ? "Hide Sidebar" : "Show Sidebar"
        if state.sidebarVisible != visible {
            state.sidebarVisible = visible
            state.save()
        }
    }

    // MARK: - Vault

    /// Open the vault at `url` (and `note`, or the last / first note).
    public func openVault(_ url: URL, note: URL? = nil) {
        guard let (v, idx) = try? Vault.open(url) else { return }
        editor.saveNow()
        history = []
        historyIndex = -1
        vault = v
        install(idx)
        window?.title = v.name
        var s = Settings.load()
        if s.vault != v.root.path(percentEncoded: false) {
            s.vault = v.root.path(percentEncoded: false)
            s.save()
        }
        AppServices.shared.settings.vault = s.vault
        AppServices.shared.taskIndex = TaskIndex()
        AppServices.shared.configureSync()
        PlannerController.attach(to: self)
        DataviewService.shared.setVault(v.root)
        AppServices.shared.plugins?.setVault(v.root)
        startWatching()
        startPolling()
        applyVaultColor()
        sidebar.show(v.tree)
        content.updateEmptyState(hasVault: true, hasNote: false)
        onVaultChanged?(v)
        let lastPath = state.lastNote(for: v.root).map { URL(filePath: $0) }
        let target = note ?? lastPath.flatMap { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) ? $0 : nil } ?? v.firstNote
        if let target {
            open(target)
            // Once, when the vault opens, the tree shows where the note is.
            sidebar.reveal(target)
        } else {
            closeNote()
        }
    }

    func install(_ idx: VaultIndex) {
        var i = idx
        i.attachmentLocation = AppServices.shared.settings.attachmentLocation
        i.attachmentsFolder = AppServices.shared.settings.attachmentsFolder
        index = i
        editor.resolver = i
        PlannerController.of(self)?.notesChanged()
    }

    // MARK: - Opening notes

    public func open(_ url: URL, caret: Int? = nil, record: Bool = true) {
        guard (try? Disk.readNote(url)) != nil else { return }
        content.showPlanner(false)
        if editor.url != url || caret != nil {
            editor.open(url, caret: caret)
        }
        noteMissing = false
        content.updateEmptyState(hasVault: vault != nil, hasNote: true)
        window?.makeFirstResponder(editor.textView)
        sidebar.setActive(url)
        if record && !navigating { recordHistory(url) }
        if let v = vault {
            state.setLastNote(url, for: v.root)
            state.save()
        }
        refreshMenus()
        AppServices.shared.noteOpened(url)
        AppServices.shared.pluginsStateChanged()
    }

    func closeNote() {
        editor.open(nil)
        sidebar.setActive(nil)
        content.updateEmptyState(hasVault: vault != nil, hasNote: false)
        refreshMenus()
    }

    func recordHistory(_ url: URL) {
        if historyIndex >= 0, historyIndex < history.count, history[historyIndex] == url { return }
        history = Array(history.prefix(historyIndex + 1))
        history.append(url)
        historyIndex = history.count - 1
    }

    /// Open a wiki link or a Markdown link target: a note, an attachment in
    /// its default app, or a new note.
    public func openLink(_ target: String) {
        var t = target
        if let hash = t.firstIndex(of: "#") { t = String(t[..<hash]) }
        t = t.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, let vault, let index else { return }
        if let url = index.resolveNote(t) { return open(url) }
        if !t.lowercased().hasSuffix(".md"), let file = index.resolveFile(t) {
            NSWorkspace.shared.open(file)
            return
        }
        var name = t
        if name.lowercased().hasSuffix(".md") { name.removeLast(3) }
        let url = vault.root.appending(path: name + ".md")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            try? Data().write(to: url)
        }
        rescanNow()
        open(url)
    }

    // MARK: - Keeping up with disk

    func startWatching() {
        watcher = nil
        guard let root = vault?.root else { return }
        watcher = VaultMonitors.start(root: root) { [weak self] signals in self?.onSignals(signals) }
        if watcher == nil { NSLog("larch: can't watch %@; relying on polling", root.path(percentEncoded: false)) }
    }

    func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(timeInterval: 1, target: self, selector: #selector(poll), userInfo: nil, repeats: true)
    }

    /// Every second: the open note's stamp; every ten, a rescan.
    @objc func poll() {
        tick += 1
        syncOpenNote()
        if tick % 10 == 0 || watcher == nil { requestRescan() }
    }

    func onSignals(_ signals: [VaultSignal]) {
        let structure = signals.contains { $0 == .resync || $0 == .changed(structure: true) }
        if signals.contains(.resync), watcher != nil { startWatching() }
        syncOpenNote()
        if structure { requestRescan() }
        AppServices.shared.vaultChanged()
    }

    func syncOpenNote() {
        guard editor.url != nil else { return }
        if editor.syncWithDisk() == .missing, !noteMissing {
            noteMissing = true
            requestRescan()
        }
    }

    /// A background rescan, coalesced (one running plus one queued).
    func requestRescan() {
        guard let root = vault?.root else { return }
        if rescanRunning {
            rescanQueued = true
            return
        }
        rescanRunning = true
        Task.detached(priority: .utility) {
            let result = Result { try Vault.scan(root) }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.rescanRunning = false
                if self.vault?.root == root { self.finishRescan(result) }
                if self.rescanQueued {
                    self.rescanQueued = false
                    self.requestRescan()
                }
            }
        }
    }

    func rescanNow() {
        guard let root = vault?.root else { return }
        finishRescan(Result { try Vault.scan(root) })
    }

    func finishRescan(_ result: Result<([VaultNode], VaultIndex), any Error>) {
        switch result {
        case let .success((tree, idx)):
            let wasMissing = vault?.tree.isEmpty == true && watcher == nil
            vault?.tree = tree
            install(idx)
            sidebar.show(tree)
            if wasMissing { startWatching() }
            if noteMissing { resolveMissingNote(idx) }
        case .failure:
            // The root went missing.
            if let root = vault?.root, !FileManager.default.fileExists(atPath: root.path(percentEncoded: false)) {
                vault?.tree = []
                sidebar.show([])
                watcher = nil
                if editor.url != nil {
                    noteMissing = true
                    resolveMissingNote(VaultIndex(root: root))
                }
            }
        }
    }

    /// The open note is gone from its path: follow it if it moved, else it
    /// was deleted.
    func resolveMissingNote(_ idx: VaultIndex) {
        guard let url = editor.url else { return }
        if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            noteMissing = false
            editor.syncWithDisk()
            return
        }
        var found: URL?
        if let id = editor.sync?.fileID, let moved = idx.byID[id] { found = moved }
        if found == nil, let base = editor.sync?.base {
            let same = idx.notes.filter { $0.url.lastPathComponent == url.lastPathComponent }.filter { (try? Disk.readNote($0.url).text) == base }
            if same.count == 1 { found = same[0].url }
        }
        noteMissing = false
        if let found {
            editor.followMove(to: found)
            remapHistory(from: url, to: found)
            sidebar.setActive(found)
            if let v = vault { state.setLastNote(found, for: v.root); state.save() }
            editor.syncWithDisk()
        } else if editor.isDirty {
            editor.sync?.markDeleted()
        } else {
            closeNote()
        }
    }

    func remapHistory(from old: URL, to new: URL) {
        let o = old.standardizedFileURL.path(percentEncoded: false)
        let n = new.standardizedFileURL.path(percentEncoded: false)
        history = history.map { u in
            let p = u.standardizedFileURL.path(percentEncoded: false)
            if p == o { return new }
            if p.hasPrefix(o.hasSuffix("/") ? o : o + "/") { return URL(filePath: n + p.dropFirst(o.count)) }
            return u
        }
    }

    // MARK: - Files

    func newNoteFolder() -> URL? {
        guard let vault else { return nil }
        if AppServices.shared.settings.newNoteLocation == "current", let url = editor.url {
            return url.deletingLastPathComponent()
        }
        return vault.root
    }

    public func createNote(in dir: URL?) {
        guard let vault, let dir = dir ?? newNoteFolder() else { return }
        guard let url = try? vault.createNote(in: dir, base: "Untitled") else { return }
        rescanNow()
        open(url)
        editor.focusTitle()
        editor.titleField.currentEditor()?.selectAll(nil)
    }

    public func createFolder(in dir: URL?) {
        guard let vault else { return }
        guard let url = try? vault.createFolder(in: dir ?? vault.root) else { return }
        rescanNow()
        sidebar.beginRename(url)
    }

    /// Rename a note or folder; returns the new URL, or nil (with a notice).
    @discardableResult
    public func rename(_ url: URL, to name: String) -> URL? {
        guard let vault, let index else { return nil }
        if let open = editor.url, open == url || open.path(percentEncoded: false).hasPrefix(url.path(percentEncoded: false) + "/") {
            editor.saveNow()
        }
        let isFile = !url.hasDirectoryPath && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
        let oldStem = url.deletingPathExtension().lastPathComponent
        let target: URL
        do {
            target = try vault.rename(url, to: name)
        } catch Vault.RenameError.exists {
            notice("A file with that name already exists")
            return nil
        } catch {
            notice("Couldn’t rename: \(error.localizedDescription)")
            return nil
        }
        if isFile {
            let newStem = target.deletingPathExtension().lastPathComponent
            if newStem != oldStem { _ = vault.updateLinks(index, from: oldStem, to: newStem) }
        }
        rescanNow()
        if let open = editor.url {
            let o = url.path(percentEncoded: false)
            let p = open.path(percentEncoded: false)
            if p == o {
                editor.followMove(to: target)
                sidebar.setActive(target)
            } else if p.hasPrefix(o + "/") {
                let moved = URL(filePath: target.path(percentEncoded: false) + p.dropFirst(o.count))
                editor.followMove(to: moved)
                sidebar.setActive(moved)
            }
            editor.syncWithDisk()
        }
        remapHistory(from: url, to: target)
        return target
    }

    /// Move a note or folder (plugins' `vault.rename`): parent folders are
    /// made; links follow a renamed note when asked.
    public func move(_ from: URL, to: URL, updateLinks: Bool) throws {
        guard let vault, let index else { throw MoveError("no vault is open") }
        let fm = FileManager.default
        guard fm.fileExists(atPath: from.path(percentEncoded: false)) else { throw MoveError("no such file") }
        let caseOnly = from.path(percentEncoded: false).lowercased() == to.path(percentEncoded: false).lowercased()
        if fm.fileExists(atPath: to.path(percentEncoded: false)), !caseOnly { throw MoveError("a file with that name already exists") }
        if let open = editor.url, open == from || open.path(percentEncoded: false).hasPrefix(from.path(percentEncoded: false) + "/") {
            editor.saveNow()
        }
        try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: from, to: to)
        let isFile = !((try? to.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false)
        let oldStem = from.deletingPathExtension().lastPathComponent, newStem = to.deletingPathExtension().lastPathComponent
        if updateLinks, isFile, oldStem != newStem { _ = vault.updateLinks(index, from: oldStem, to: newStem) }
        rescanNow()
        if let open = editor.url {
            let o = from.path(percentEncoded: false), p = open.path(percentEncoded: false)
            if p == o {
                editor.followMove(to: to)
                sidebar.setActive(to)
            } else if p.hasPrefix(o + "/") {
                let moved = URL(filePath: to.path(percentEncoded: false) + p.dropFirst(o.count))
                editor.followMove(to: moved)
                sidebar.setActive(moved)
            }
            editor.syncWithDisk()
        }
        remapHistory(from: from, to: to)
    }

    public func trash(_ url: URL) {
        guard let vault else { return }
        let p = url.path(percentEncoded: false)
        let affectsOpen = editor.url.map { $0.path(percentEncoded: false) == p || $0.path(percentEncoded: false).hasPrefix(p + "/") } ?? false
        if affectsOpen { editor.saveNow() }
        do {
            try vault.trash(url)
        } catch {
            notice("Couldn’t move to the Trash: \(error.localizedDescription)")
            return
        }
        history.removeAll { $0.path(percentEncoded: false) == p || $0.path(percentEncoded: false).hasPrefix(p + "/") }
        historyIndex = history.count - 1
        rescanNow()
        if affectsOpen {
            if let last = history.last {
                navigating = true
                open(last, record: false)
                navigating = false
            } else if let first = self.vault?.firstNote {
                open(first)
            } else {
                closeNote()
            }
        }
    }

    // MARK: - Notices

    public func notice(_ text: String, symbol: String? = nil, timeout: TimeInterval = 4) {
        content.notice(text, symbol: symbol, timeout: timeout)
    }

    // MARK: - Menus

    func refreshMenus() {
        AppServices.shared.refreshMenus()
    }

    // MARK: - Actions

    @objc public func newNote(_ sender: Any?) { createNote(in: nil) }
    @objc public func newFolder(_ sender: Any?) { createFolder(in: nil) }
    @objc public func openNote(_ sender: Any?) { content.showSwitcher(.notes) }
    @objc public func showCommandPalette(_ sender: Any?) { content.showSwitcher(.commands) }

    @objc public func openFolder(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open Vault"
        guard let window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated { self?.openVault(url) }
        }
    }

    @objc public func saveNote(_ sender: Any?) { editor.saveNow() }

    @objc public func renameNote(_ sender: Any?) {
        guard editor.url != nil else { return }
        content.showPlanner(false)
        editor.focusTitle()
        editor.titleField.currentEditor()?.selectAll(nil)
    }

    @objc public func toggleChecklistNote(_ sender: Any?) {
        editor.toggleChecklistNote()
        refreshMenus()
    }

    @objc public func revealInFinder(_ sender: Any?) {
        guard let url = editor.url else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc public func revealInSidebar(_ sender: Any?) {
        guard let url = editor.url else { return }
        if let item = split.splitViewItems.first, item.isCollapsed { item.animator().isCollapsed = false }
        sidebar.reveal(url)
        window?.makeFirstResponder(sidebar.outline)
    }

    @objc public func moveNoteToTrash(_ sender: Any?) {
        guard let url = editor.url else { return }
        trash(url)
    }

    @objc public func togglePlanner(_ sender: Any?) {
        guard vault != nil else { return }
        content.showPlanner(!content.isShowingPlanner)
    }

    @objc public func toggleReadingView(_ sender: Any?) {
        editor.setMode(editor.mode == .reading ? .editing : .reading)
        refreshMenus()
    }

    @objc public func actualSize(_ sender: Any?) { AppServices.shared.setTextScale(1) }

    @objc public func zoomIn(_ sender: Any?) {
        let s = AppServices.shared.settings.textScale
        if let next = textScaleSteps.first(where: { $0 > s + 0.001 }) { AppServices.shared.setTextScale(next) }
    }

    @objc public func zoomOut(_ sender: Any?) {
        let s = AppServices.shared.settings.textScale
        if let prev = textScaleSteps.last(where: { $0 < s - 0.001 }) { AppServices.shared.setTextScale(prev) }
    }

    @objc public func goBack(_ sender: Any?) { step(-1) }
    @objc public func goForward(_ sender: Any?) { step(1) }

    func step(_ d: Int) {
        var i = historyIndex + d
        while i >= 0, i < history.count {
            if FileManager.default.fileExists(atPath: history[i].path(percentEncoded: false)) {
                historyIndex = i
                navigating = true
                open(history[i], record: false)
                navigating = false
                return
            }
            i += d
        }
    }

    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleVaultSidebar(_:)):
            item.title = sidebarShown ? "Hide Sidebar" : "Show Sidebar"
            return true
        case #selector(goBack(_:)):
            return (0..<max(historyIndex, 0)).contains { FileManager.default.fileExists(atPath: history[$0].path(percentEncoded: false)) }
        case #selector(goForward(_:)):
            return historyIndex + 1 < history.count
        case #selector(toggleReadingView(_:)):
            item.state = editor.mode == .reading ? .on : .off
            return editor.url != nil
        case #selector(toggleChecklistNote(_:)):
            item.state = editor.isChecklist ? .on : .off
            return editor.url != nil
        case #selector(renameNote(_:)), #selector(revealInFinder(_:)), #selector(revealInSidebar(_:)), #selector(moveNoteToTrash(_:)), #selector(saveNote(_:)):
            return editor.url != nil
        case #selector(newNote(_:)), #selector(newFolder(_:)), #selector(openNote(_:)), #selector(togglePlanner(_:)):
            if item.action == #selector(togglePlanner(_:)) { item.state = content.isShowingPlanner ? .on : .off }
            return vault != nil
        default:
            return true
        }
    }

    // MARK: - Window

    public func windowDidBecomeKey(_ notification: Notification) {
        syncOpenNote()
        requestRescan()
        AppServices.shared.windowFocused()
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        editor.saveNow()
        NSApp.terminate(nil)
        return false
    }

    // MARK: - EditorControllerDelegate

    public func editor(_ editor: EditorController, open link: LinkTarget.Kind) {
        switch link {
        case let .note(target): openLink(target)
        case let .url(s): if let u = URL(string: s) { NSWorkspace.shared.open(u) }
        }
    }

    public func editor(_ editor: EditorController, rename url: URL, to name: String) -> URL? {
        rename(url, to: name)
    }

    public func editorDidEdit(_ editor: EditorController) {
        AppServices.shared.pluginsStateChanged()
    }

    public func editorSelectionChanged(_ editor: EditorController) {
        AppServices.shared.pluginsStateChanged()
    }

    public func editorDidSave(_ editor: EditorController) {
        AppServices.shared.noteSaved(editor.url)
    }

    public func editorDidDiscard(_ editor: EditorController) {
        closeNote()
    }

    public func editor(_ editor: EditorController, openFile url: URL) {
        rescanNow()
        open(url)
    }

    public func editorDidToggleTaskElsewhere(_ editor: EditorController) {
        AppServices.shared.vaultChanged()
    }
}

extension EditorController {
    /// The note is marked `checklist: true` (see the planner).
    public var isChecklist: Bool {
        url != nil && parseProperties(noteText).isTrue("checklist")
    }

    /// File ▸ Mark as Checklist: add or remove `checklist: true`, in Reading
    /// view too, without moving the view.
    public func toggleChecklistNote() {
        guard url != nil else { return }
        let text = noteText
        let next = isChecklist ? removeProperty(text, key: "checklist") : setProperty(text, key: "checklist", value: "true")
        applyAnywhere(next)
    }
}

struct MoveError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}
#endif
