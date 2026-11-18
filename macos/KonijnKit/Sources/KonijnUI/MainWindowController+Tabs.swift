#if os(macOS)
// The window's tabs (docs/spec-app.md §2.1): the notes open in it, one
// editor each, made when a tab is first shown and kept, so going back to a
// tab is instant and finds it as it was (place, selection, undo, history).
// A note is open in one tab at most: opening it again shows its tab.
//
// Opening a note puts it in the chosen tab; ⌘ (a ⌘-double-click in the
// sidebar, ⌘↩ in it or in Open Note…) or Open in New Tab opens a new one
// beside it. The tabs are kept per vault, for the next launch.

public import AppKit
public import KonijnCore
public import KonijnEditor

/// A tab: its editor once shown, before that the note it will open.
@MainActor
final class NoteTab {
    var editor: EditorController?
    /// The note, while there is no editor yet (a tab from the last launch).
    var pending: URL?
    /// Back / Forward, per tab.
    var history = NoteHistory()

    init(editor: EditorController) { self.editor = editor }
    init(pending: URL) { self.pending = pending }

    var url: URL? { editor?.url ?? pending }
    var name: String { url?.deletingPathExtension().lastPathComponent ?? "Untitled" }
}

extension MainWindowController {
    // MARK: Finding

    static func samePath(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.path(percentEncoded: false) == b.standardizedFileURL.path(percentEncoded: false)
    }

    func tabIndex(of url: URL) -> Int? {
        tabs.firstIndex { $0.url.map { Self.samePath($0, url) } ?? false }
    }

    /// The editor showing `url`, in any tab.
    public func editor(for url: URL) -> EditorController? {
        tabIndex(of: url).flatMap { tabs[$0].editor }
    }

    /// Every tab's editor (settings, the vault's index, saving).
    var editors: [EditorController] { tabs.compactMap(\.editor) }

    /// Tabs whose note is `url` or under it (a folder).
    func tabs(under url: URL) -> [Int] {
        let p = url.standardizedFileURL.path(percentEncoded: false)
        return tabs.indices.filter { i in
            guard let u = tabs[i].url?.standardizedFileURL.path(percentEncoded: false) else { return false }
            return u == p || u.hasPrefix(p + "/")
        }
    }

    // MARK: Editors

    /// A tab's editor, as the first one is set up.
    func makeEditor() -> EditorController {
        let e = EditorController()
        e.delegate = self
        content.adopt(e)
        e.settings = AppServices.shared.settings
        e.resolver = index
        return e
    }

    func editorOf(_ tab: NoteTab) -> EditorController {
        if let e = tab.editor { return e }
        let e = makeEditor()
        tab.editor = e
        if let url = tab.pending {
            tab.pending = nil
            e.open(url)
        }
        return e
    }

    public func setEditorSettings(_ settings: KonijnCore.Settings) {
        for e in editors { e.settings = settings }
    }

    public func saveAll() {
        for e in editors { e.saveNow() }
    }

    /// The tabs from the last launch are made ready one by one, while
    /// nothing else happens, so the first switch to each is instant too.
    func prepareTabs() {
        guard let tab = tabs.first(where: { $0.editor == nil }) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.tabs.contains(where: { $0 === tab }) else { return }
            _ = self.editorOf(tab)
            self.prepareTabs()
        }
    }

    // MARK: Choosing

    /// Show tab `i`: its editor comes forward, nothing reloads.
    public func selectTab(_ i: Int) {
        guard tabs.indices.contains(i) else { return }
        if i != active || tabs[i].editor !== content.editor {
            editor.saveNow()
            active = i
            let e = editorOf(tabs[i])
            content.activate(e)
            noteMissing = false
            content.updateEmptyState(hasVault: vault != nil, hasNote: e.url != nil)
            // It may have changed on disk while it was hidden.
            syncOpenNote()
        }
        content.showPlanner(false)
        window?.makeFirstResponder(editor.textView)
        sidebar.setActive(editor.url)
        if let v = vault, let url = editor.url { state.setLastNote(url, for: v.root) }
        saveTabs()
        updateBar()
        if let url = editor.url { AppServices.shared.noteOpened(url) }
        AppServices.shared.pluginsStateChanged()
    }

    /// A new tab right of the chosen one, chosen (its note comes next).
    func openNewTab() {
        tabs.insert(NoteTab(editor: makeEditor()), at: active + 1)
        selectTab(active + 1)
    }

    // MARK: Closing

    /// Close tab `i` (the last one closes the window).
    public func closeTab(at i: Int) {
        guard tabs.indices.contains(i) else { return }
        guard tabs.count > 1 else {
            window?.performClose(nil)
            return
        }
        if content.bar.isRenaming { window?.makeFirstResponder(nil) }
        let tab = tabs.remove(at: i)
        tab.editor?.saveNow()
        if i < active {
            active -= 1
        } else if i == active {
            // The tab to its right comes forward (the left one, at the end).
            active = min(i, tabs.count - 1)
            let e = editorOf(tabs[active])
            content.activate(e)
            noteMissing = false
            content.updateEmptyState(hasVault: vault != nil, hasNote: e.url != nil)
            syncOpenNote()
            if !content.isShowingPlanner { window?.makeFirstResponder(e.textView) }
            sidebar.setActive(e.url)
            if let v = vault, let url = e.url { state.setLastNote(url, for: v.root) }
            if let url = e.url { AppServices.shared.noteOpened(url) }
        }
        if let e = tab.editor { content.discard(e) }
        saveTabs()
        updateBar()
        AppServices.shared.pluginsStateChanged()
    }

    func closeOtherTabs(_ keep: Int) {
        guard tabs.indices.contains(keep) else { return }
        let kept = tabs[keep]
        if keep != active { selectTab(keep) }
        for (i, t) in tabs.enumerated().reversed() where t !== kept { closeTab(at: i) }
    }

    /// Back to one tab and no history (another vault opens).
    func resetTabs() {
        if content.bar.isRenaming { window?.makeFirstResponder(nil) }
        let keep = editor
        for t in tabs {
            if let e = t.editor, e !== keep {
                e.saveNow()
                content.discard(e)
            }
        }
        tabs = [NoteTab(editor: keep)]
        active = 0
    }

    // MARK: Following the disk

    /// Tabs follow a rename or move of `from` (a note, or a folder of them)
    /// to `to`.
    func tabsFollow(from: URL, to: URL) {
        let o = from.standardizedFileURL.path(percentEncoded: false)
        for t in tabs {
            t.history.remap(from: from, to: to)
            guard let u = t.url else { continue }
            let p = u.standardizedFileURL.path(percentEncoded: false)
            let moved: URL? = p == o ? to : p.hasPrefix(o + "/") ? URL(filePath: to.path(percentEncoded: false) + p.dropFirst(o.count)) : nil
            guard let moved else { continue }
            if let e = t.editor {
                e.followMove(to: moved)
                e.syncWithDisk()
            } else {
                t.pending = moved
            }
        }
        sidebar.setActive(editor.url)
        if let v = vault, let url = editor.url { state.setLastNote(url, for: v.root) }
        saveTabs()
        updateBar()
    }

    /// Save the tabs' notes that are `url` or under it (before it moves).
    func saveTabs(under url: URL) {
        for i in tabs(under: url) { tabs[i].editor?.saveNow() }
    }

    // MARK: The bar

    /// The bar shows what is open: nothing, the note's name, or the tabs.
    public func updateBar() {
        let bar = content.bar
        if tabs.count > 1 {
            bar.show(.tabs(tabs.map(\.name), active: content.isShowingPlanner ? nil : active))
        } else if content.isShowingPlanner || editor.url == nil {
            bar.show(.empty)
        } else {
            bar.show(.title(tabs[0].name))
        }
    }

    /// The bar's name was edited: rename the open note.
    func renameOpenNote(to name: String) {
        guard let url = editor.url else { return }
        if rename(url, to: name) == nil {
            // It keeps its name: the bar shows it again.
            content.bar.show(.empty)
            updateBar()
        }
    }

    /// What a tab's context menu offers.
    func tabMenu(_ i: Int) -> NSMenu? {
        guard tabs.indices.contains(i) else { return nil }
        let menu = NSMenu()
        func add(_ title: String, _ action: @escaping () -> Void) {
            let item = NSMenuItem(title: title, action: #selector(runTabMenuItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = MenuAction(action)
            menu.addItem(item)
        }
        add("Close Tab") { [weak self] in self?.closeTab(at: i) }
        if tabs.count > 1 { add("Close Other Tabs") { [weak self] in self?.closeOtherTabs(i) } }
        if let url = tabs[i].url {
            menu.addItem(.separator())
            add("Reveal in Sidebar") { [weak self] in
                self?.selectTab(i)
                self?.revealInSidebar(nil)
            }
            add("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        return menu
    }

    /// How far the traffic lights and the sidebar button reach from the
    /// window's left edge.
    func titlebarObstruction() -> CGFloat {
        guard let window, let zoom = window.standardWindowButton(.zoomButton), zoom.window === window,
              !zoom.isHidden, let superview = zoom.superview else { return 0 }
        // The sidebar button sits right of the zoom button.
        return superview.convert(zoom.frame, to: nil).maxX + 52
    }

    @objc func runTabMenuItem(_ sender: NSMenuItem) {
        (sender.representedObject as? MenuAction)?.run()
    }

    // MARK: Keeping

    func saveTabs() {
        guard let v = vault else { return }
        state.setTabs(tabs.compactMap(\.url), for: v.root)
        state.save()
    }

    // MARK: Actions

    @objc public func closeTab(_ sender: Any?) { closeTab(at: active) }

    @objc public func selectNextTab(_ sender: Any?) {
        guard tabs.count > 1 else { return }
        selectTab((active + 1) % tabs.count)
    }

    @objc public func selectPreviousTab(_ sender: Any?) {
        guard tabs.count > 1 else { return }
        selectTab((active + tabs.count - 1) % tabs.count)
    }

    /// ⌘1–⌘8: that tab; ⌘9: the last.
    @objc public func selectTabNumber(_ sender: Any?) {
        guard let n = (sender as? NSMenuItem)?.tag, n > 0 else { return }
        selectTab(n == 9 ? tabs.count - 1 : n - 1)
    }
}
#endif
