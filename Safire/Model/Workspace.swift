import AppKit
import Observation

enum SidebarKind: String, CaseIterable, Identifiable, Codable {
    case files, search, bookmarks, tags, outline, backlinks, outgoing, properties, allProperties, localGraph, recent

    var id: String { rawValue }
    var title: String {
        switch self {
        case .files: return "Files"
        case .search: return "Search"
        case .bookmarks: return "Bookmarks"
        case .tags: return "Tags"
        case .outline: return "Outline"
        case .backlinks: return "Backlinks"
        case .outgoing: return "Outgoing links"
        case .properties: return "File properties"
        case .allProperties: return "All properties"
        case .localGraph: return "Local graph"
        case .recent: return "Recent files"
        }
    }
    var icon: String {
        switch self {
        case .files: return "folder"
        case .search: return "magnifyingglass"
        case .bookmarks: return "bookmark"
        case .tags: return "tag"
        case .outline: return "list.bullet.indent"
        case .backlinks: return "arrow.uturn.backward"
        case .outgoing: return "arrow.up.right"
        case .properties: return "info.circle"
        case .allProperties: return "list.bullet.rectangle"
        case .localGraph: return "point.3.connected.trianglepath.dotted"
        case .recent: return "clock"
        }
    }
}

enum TabContent: Equatable {
    case empty
    case note(URL)
    case file(URL)
    case graph

    var url: URL? {
        switch self {
        case .note(let u), .file(let u): return u
        default: return nil
        }
    }
}

@Observable
final class Tab: Identifiable {
    let id = UUID()
    var content: TabContent = .empty
    var mode: EditorMode = AppSettings.shared.defaultMode
    var editor: EditorController?
    var pinned = false
    @ObservationIgnored var back: [TabContent] = []
    @ObservationIgnored var forward: [TabContent] = []
    var canGoBack = false
    var canGoForward = false

    var title: String {
        switch content {
        case .empty: return "New tab"
        case .graph: return "Graph view"
        case .note(let u): return u.deletingPathExtension().lastPathComponent
        case .file(let u): return u.lastPathComponent
        }
    }

    var icon: String {
        switch content {
        case .empty: return "doc"
        case .graph: return "point.3.connected.trianglepath.dotted"
        case .note: return "doc.text"
        case .file(let u): return Vault.symbol(for: u)
        }
    }
}

@Observable
final class Pane: Identifiable {
    let id = UUID()
    var tabs: [Tab] = []
    var activeTabID: UUID?

    var activeTab: Tab? { tabs.first { $0.id == activeTabID } ?? tabs.first }
}

struct Bookmark: Codable, Identifiable, Hashable {
    var id = UUID()
    var path: String          // vault-relative path; empty for searches
    var title: String?
    var search: String?
    var subpath: String?
}

@Observable
final class Workspace: EditorNavigator {
    let vault: Vault
    var panes: [Pane] = []
    var activePaneID: UUID?

    var leftViews: [SidebarKind] = [.files, .search, .bookmarks]
    var leftSelection: SidebarKind = .files
    var rightViews: [SidebarKind] = [.backlinks, .outgoing, .tags, .outline, .properties, .localGraph]
    var rightSelection: SidebarKind = .backlinks
    var rightVisible = true

    var recent: [URL] = []
    var bookmarks: [Bookmark] = []
    @ObservationIgnored var closedTabs: [TabContent] = []

    // Search state shared between the search view and tag clicks.
    var searchQuery = ""
    var searchFocus = 0
    // Bumped (debounced) when the active document changes so views can refresh.
    var editRevision = 0
    var selectionRevision = 0
    var renamingURL: URL?
    var lastNoteURL: URL?
    var revealInExplorer: URL?

    @ObservationIgnored private var editWork: DispatchWorkItem?
    @ObservationIgnored private var observedDoc: NoteDocument?
    @ObservationIgnored private let observerID = UUID()

    init(vault: Vault) {
        self.vault = vault
        let p = Pane()
        panes = [p]
        activePaneID = p.id
        loadState()
        if p.tabs.isEmpty { newTab(in: p) }
    }

    var activePane: Pane { panes.first { $0.id == activePaneID } ?? panes[0] }
    var activeTab: Tab? { activePane.activeTab }
    var activeEditor: EditorController? { activeTab?.editor }
    var activeNoteURL: URL? { if case .note(let u) = activeTab?.content { return u }; return nil }

    // MARK: Persistence

    private var stateKey: String { "workspace:\(vault.root.path)" }

    private struct SavedState: Codable {
        var tabs: [[String]]
        var active: [Int]
        var left: [SidebarKind]
        var right: [SidebarKind]
        var leftSel: SidebarKind
        var rightSel: SidebarKind
        var recent: [String]
        var bookmarks: [Bookmark]
        var rightVisible: Bool?
    }

    func saveState() {
        let tabs = panes.map { p in p.tabs.compactMap { t -> String? in
            switch t.content {
            case .note(let u), .file(let u): return vault.relativePath(u)
            case .graph: return ":graph"
            case .empty: return nil
            }
        } }
        let active = panes.map { p in p.tabs.firstIndex { $0.id == p.activeTabID } ?? 0 }
        let s = SavedState(tabs: tabs, active: active, left: leftViews, right: rightViews, leftSel: leftSelection, rightSel: rightSelection,
                           recent: recent.map { vault.relativePath($0) }, bookmarks: bookmarks, rightVisible: rightVisible)
        if let data = try? JSONEncoder().encode(s) { UserDefaults.standard.set(data, forKey: stateKey) }
    }

    private func loadState() {
        guard let data = UserDefaults.standard.data(forKey: stateKey), let s = try? JSONDecoder().decode(SavedState.self, from: data) else { return }
        leftViews = s.left
        rightViews = s.right
        leftSelection = s.leftSel
        rightSelection = s.rightSel
        rightVisible = s.rightVisible ?? true
        bookmarks = s.bookmarks
        recent = s.recent.map { vault.root.appendingPathComponent($0).standardizedFileURL }.filter { FileManager.default.fileExists(atPath: $0.path) }
        var newPanes: [Pane] = []
        for (i, paths) in s.tabs.enumerated() {
            let p = Pane()
            for path in paths {
                let t = Tab()
                if path == ":graph" { t.content = .graph } else {
                    let u = vault.root.appendingPathComponent(path).standardizedFileURL
                    guard FileManager.default.fileExists(atPath: u.path) else { continue }
                    t.content = u.pathExtension.lowercased() == "md" ? .note(u) : .file(u)
                }
                p.tabs.append(t)
            }
            if p.tabs.isEmpty { continue }
            let ai = i < s.active.count ? min(s.active[i], p.tabs.count - 1) : 0
            p.activeTabID = p.tabs[ai].id
            newPanes.append(p)
        }
        if !newPanes.isEmpty {
            panes = newPanes
            activePaneID = newPanes[0].id
            for p in panes { if let t = p.activeTab { attachEditor(t) } }
            observeActiveDocument()
        }
    }

    // MARK: Tabs

    @discardableResult
    func newTab(in pane: Pane? = nil, content: TabContent = .empty) -> Tab {
        let p = pane ?? activePane
        let t = Tab()
        let idx = p.tabs.firstIndex { $0.id == p.activeTabID }.map { $0 + 1 } ?? p.tabs.count
        p.tabs.insert(t, at: idx)
        p.activeTabID = t.id
        activePaneID = p.id
        if content != .empty { setContent(t, content, pushHistory: false) }
        observeActiveDocument()
        return t
    }

    func activate(_ tab: Tab, in pane: Pane) {
        pane.activeTabID = tab.id
        activePaneID = pane.id
        if tab.editor == nil { attachEditor(tab) }
        observeActiveDocument()
        focusEditor(tab)
        bumpEdit()
    }

    func close(_ tab: Tab, in pane: Pane) {
        guard let idx = pane.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        if tab.content != .empty { closedTabs.append(tab.content) }
        detachEditor(tab)
        pane.tabs.remove(at: idx)
        if pane.tabs.isEmpty {
            if panes.count > 1 {
                panes.removeAll { $0.id == pane.id }
                activePaneID = panes[0].id
            } else {
                newTab(in: pane)
            }
        } else if pane.activeTabID == tab.id {
            let next = pane.tabs[min(idx, pane.tabs.count - 1)]
            pane.activeTabID = next.id
            if next.editor == nil { attachEditor(next) }
        }
        observeActiveDocument()
        saveState()
    }

    func closeActiveTab() {
        if let t = activeTab { close(t, in: activePane) }
    }

    func closeOthers(_ tab: Tab, in pane: Pane) {
        for t in pane.tabs where t.id != tab.id && !t.pinned { close(t, in: pane) }
    }

    func reopenClosedTab() {
        guard let c = closedTabs.popLast() else { return }
        newTab(content: c)
    }

    func selectTab(index: Int) {
        let p = activePane
        guard !p.tabs.isEmpty else { return }
        let i = index < 0 ? p.tabs.count - 1 : min(index, p.tabs.count - 1)
        activate(p.tabs[i], in: p)
    }

    func cycleTab(_ delta: Int) {
        let p = activePane
        guard let i = p.tabs.firstIndex(where: { $0.id == p.activeTabID }), !p.tabs.isEmpty else { return }
        let n = (i + delta + p.tabs.count) % p.tabs.count
        activate(p.tabs[n], in: p)
    }

    func splitRight(_ tab: Tab? = nil) {
        let source = tab ?? activeTab
        let p = Pane()
        let t = Tab()
        p.tabs = [t]
        p.activeTabID = t.id
        if let idx = panes.firstIndex(where: { $0.id == activePaneID }) { panes.insert(p, at: idx + 1) } else { panes.append(p) }
        activePaneID = p.id
        if let c = source?.content { setContent(t, c, pushHistory: false) }
        observeActiveDocument()
    }

    // MARK: Opening content

    private func attachEditor(_ tab: Tab) {
        guard case .note(let url) = tab.content else { tab.editor = nil; return }
        if let e = tab.editor, e.document.url == url { return }
        let doc = vault.document(for: url)
        let e = EditorController(document: doc, mode: tab.mode)
        e.navigator = self
        tab.editor = e
    }

    private func detachEditor(_ tab: Tab) {
        guard let e = tab.editor else { return }
        let url = e.document.url
        tab.editor = nil
        e.document.save()
        if let url, !panes.contains(where: { $0.tabs.contains { $0.editor?.document.url == url } }) {
            DispatchQueue.main.async { self.vault.closeDocument(url) }
        }
    }

    private func setContent(_ tab: Tab, _ content: TabContent, pushHistory: Bool) {
        if pushHistory, tab.content != .empty, tab.content != content {
            tab.back.append(tab.content)
            tab.forward.removeAll()
        }
        detachEditor(tab)
        tab.content = content
        tab.canGoBack = !tab.back.isEmpty
        tab.canGoForward = !tab.forward.isEmpty
        if let u = content.url {
            recent.removeAll { $0 == u }
            recent.insert(u, at: 0)
            if recent.count > 30 { recent.removeLast() }
        }
        attachEditor(tab)
        if tab.id == activeTab?.id { observeActiveDocument() }
        bumpEdit()
        saveState()
    }

    /// Opens a file. `newTab` opens a new tab; pinned tabs always open links in a new tab.
    func open(_ url: URL, newTab: Bool = false, subpath: String? = nil, select: NSRange? = nil) {
        let u = url.standardizedFileURL
        let content: TabContent = u.pathExtension.lowercased() == "md" ? .note(u) : .file(u)
        var tab: Tab
        if newTab || (activeTab?.pinned ?? false) {
            tab = self.newTab()
            setContent(tab, content, pushHistory: false)
        } else if let t = activeTab {
            tab = t
            if t.content != content { setContent(t, content, pushHistory: true) }
        } else {
            tab = self.newTab()
            setContent(tab, content, pushHistory: false)
        }
        observeActiveDocument()
        DispatchQueue.main.async {
            if let sub = subpath, !sub.isEmpty { tab.editor?.scrollTo(subpath: sub) }
            if let r = select { tab.editor?.reveal(range: r) }
            self.focusEditor(tab)
        }
    }

    func openGraph() {
        if let t = panes.flatMap({ $0.tabs }).first(where: { $0.content == .graph }), let p = panes.first(where: { $0.tabs.contains { $0.id == t.id } }) {
            activate(t, in: p)
            return
        }
        let t = newTab()
        setContent(t, .graph, pushHistory: false)
    }

    func goBack() {
        guard let t = activeTab, let prev = t.back.popLast() else { return }
        t.forward.append(t.content)
        detachEditor(t)
        t.content = prev
        t.canGoBack = !t.back.isEmpty
        t.canGoForward = true
        attachEditor(t)
        observeActiveDocument()
        bumpEdit()
    }

    func goForward() {
        guard let t = activeTab, let next = t.forward.popLast() else { return }
        t.back.append(t.content)
        detachEditor(t)
        t.content = next
        t.canGoBack = true
        t.canGoForward = !t.forward.isEmpty
        attachEditor(t)
        observeActiveDocument()
        bumpEdit()
    }

    func setMode(_ mode: EditorMode, for tab: Tab? = nil) {
        guard let t = tab ?? activeTab else { return }
        t.mode = mode
        t.editor?.mode = mode
    }

    func toggleReading() {
        guard let t = activeTab else { return }
        setMode(t.mode == .reading ? (AppSettings.shared.defaultEditingMode == "source" ? .source : .live) : .reading, for: t)
    }

    func toggleSourceMode() {
        guard let t = activeTab else { return }
        setMode(t.mode == .source ? .live : .source, for: t)
    }

    func focusEditor(_ tab: Tab? = nil) {
        guard let e = (tab ?? activeTab)?.editor, let tv = e.textView else { return }
        DispatchQueue.main.async { tv.window?.makeFirstResponder(tv) }
    }

    // MARK: Notes

    func createNote(in folder: URL? = nil, name: String = "Untitled", content: String = "", newTab: Bool = false) {
        let f = folder ?? vault.folderForNewNote(current: activeNoteURL)
        if let u = vault.createNote(in: f, name: name, content: content) {
            open(u, newTab: newTab)
            renamingURL = nil
        }
    }

    func openDailyNote() {
        let s = AppSettings.shared
        let f = DateFormatter()
        f.dateFormat = s.dailyNoteFormat.isEmpty ? "yyyy-MM-dd" : s.dailyNoteFormat
        let name = f.string(from: Date())
        let folder = s.dailyNoteFolder.isEmpty ? vault.root : vault.root.appendingPathComponent(s.dailyNoteFolder)
        let url = folder.appendingPathComponent(name + ".md")
        if FileManager.default.fileExists(atPath: url.path) {
            open(url)
            return
        }
        var content = ""
        if !s.dailyNoteTemplate.isEmpty, let tURL = vault.resolve(link: s.dailyNoteTemplate, from: nil), let t = vault.text(of: tURL) {
            content = Templates.apply(t, title: (name as NSString).lastPathComponent)
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? content.write(to: url, atomically: true, encoding: .utf8)
        vault.rescan(full: false)
        open(url)
    }

    func rename(_ url: URL, to name: String) {
        guard let nu = vault.rename(url, to: name) else { return }
        for p in panes {
            for t in p.tabs {
                if t.content == .note(url.standardizedFileURL) { t.content = .note(nu) }
                if t.content == .file(url.standardizedFileURL) { t.content = .file(nu) }
                t.back = t.back.map { $0 == .note(url.standardizedFileURL) ? .note(nu) : $0 }
            }
        }
        recent = recent.map { $0 == url.standardizedFileURL ? nu : $0 }
        for t in panes.flatMap({ $0.tabs }) where t.editor?.document.url == nu { t.editor?.textView?.inlineTitle = t.editor?.document.title }
        bookmarks = bookmarks.map { b in
            var b = b
            if b.path == vault.relativePath(url) { b.path = vault.relativePath(nu) }
            return b
        }
        saveState()
    }

    func delete(_ url: URL) {
        let u = url.standardizedFileURL
        for p in panes {
            for t in p.tabs where t.content.url.map({ $0 == u || $0.path.hasPrefix(u.path + "/") }) ?? false {
                detachEditor(t)
                t.content = .empty
            }
        }
        vault.delete(u)
        recent.removeAll { $0 == u }
        saveState()
    }

    // MARK: Bookmarks

    func isBookmarked(_ url: URL) -> Bool { bookmarks.contains { $0.path == vault.relativePath(url) && $0.search == nil } }

    func toggleBookmark(_ url: URL) {
        let rel = vault.relativePath(url)
        if let i = bookmarks.firstIndex(where: { $0.path == rel && $0.search == nil }) { bookmarks.remove(at: i) } else { bookmarks.append(Bookmark(path: rel)) }
        saveState()
    }

    func bookmarkSearch(_ q: String) {
        guard !q.isEmpty else { return }
        bookmarks.append(Bookmark(path: "", title: q, search: q))
        saveState()
    }

    // MARK: Sidebars

    func show(_ kind: SidebarKind) {
        if leftViews.contains(kind) {
            leftSelection = kind
            NotificationCenter.default.post(name: .safireShowLeftSidebar, object: nil)
        } else {
            if !rightViews.contains(kind) { rightViews.append(kind) }
            rightSelection = kind
            rightVisible = true
        }
        saveState()
    }

    func move(_ kind: SidebarKind, toLeft: Bool) {
        leftViews.removeAll { $0 == kind }
        rightViews.removeAll { $0 == kind }
        if toLeft { leftViews.append(kind); leftSelection = kind } else { rightViews.append(kind); rightSelection = kind }
        if leftViews.isEmpty { leftViews = [.files] }
        if !leftViews.contains(leftSelection) { leftSelection = leftViews[0] }
        if !rightViews.isEmpty && !rightViews.contains(rightSelection) { rightSelection = rightViews[0] }
        saveState()
    }

    func remove(_ kind: SidebarKind) {
        leftViews.removeAll { $0 == kind }
        rightViews.removeAll { $0 == kind }
        if leftViews.isEmpty { leftViews = [.files] }
        if !leftViews.contains(leftSelection) { leftSelection = leftViews[0] }
        if let f = rightViews.first, !rightViews.contains(rightSelection) { rightSelection = f }
        saveState()
    }

    func searchFor(_ q: String) {
        searchQuery = q
        searchFocus += 1
        show(.search)
    }

    // MARK: Change tracking

    private func observeActiveDocument() {
        if let u = activeNoteURL, u != lastNoteURL { lastNoteURL = u }
        let doc = activeEditor?.document
        if doc !== observedDoc {
            observedDoc?.onTextChange[observerID] = nil
            observedDoc = doc
            doc?.onTextChange[observerID] = { [weak self] in self?.bumpEditDebounced() }
        }
        bumpEdit()
    }

    private func bumpEditDebounced() {
        editWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.editRevision += 1 }
        editWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
    }

    func bumpEdit() { editRevision += 1 }

    // MARK: EditorNavigator

    func editor(_ c: EditorController, openLink target: String, newTab: Bool) {
        var path = target
        var sub: String?
        if let hash = target.firstIndex(of: "#") {
            path = String(target[..<hash])
            sub = String(target[target.index(after: hash)...])
        }
        if let bar = path.firstIndex(of: "|") { path = String(path[..<bar]) }
        var url = vault.resolve(link: path, from: c.document.url)
        if url == nil { url = vault.createNote(forLink: path, from: c.document.url) }
        guard let u = url else { return }
        if let tab = tabFor(c) {
            if let p = paneFor(tab) { activePaneID = p.id; p.activeTabID = tab.id }
        }
        open(u, newTab: newTab, subpath: sub)
    }

    func editor(_ c: EditorController, openURL url: URL) {
        NSWorkspace.shared.open(url)
    }

    func editor(_ c: EditorController, renameNoteTo name: String) {
        guard let url = c.document.url else { return }
        rename(url, to: name)
    }

    func editor(_ c: EditorController, searchTag tag: String) {
        searchFor("tag:#" + tag)
    }

    func editorDidChangeSelection(_ c: EditorController) {
        if c === activeEditor { selectionRevision += 1 }
    }

    func editorDidBecomeActive(_ c: EditorController) {
        guard let tab = tabFor(c), let p = paneFor(tab) else { return }
        if activePaneID != p.id || p.activeTabID != tab.id {
            activePaneID = p.id
            p.activeTabID = tab.id
            observeActiveDocument()
        }
    }

    private func tabFor(_ c: EditorController) -> Tab? { panes.flatMap { $0.tabs }.first { $0.editor === c } }
    private func paneFor(_ t: Tab) -> Pane? { panes.first { $0.tabs.contains { $0.id == t.id } } }
}

extension Notification.Name {
    static let safireShowLeftSidebar = Notification.Name("SafireShowLeftSidebar")
    static let safireToggleQuickSwitcher = Notification.Name("SafireToggleQuickSwitcher")
}

enum Templates {
    static func apply(_ text: String, title: String) -> String {
        let s = AppSettings.shared
        var out = text
        let df = DateFormatter()
        df.dateFormat = s.templateDateFormat
        let tf = DateFormatter()
        tf.dateFormat = s.templateTimeFormat
        let now = Date()
        // {{date:FORMAT}} / {{time:FORMAT}}
        if let re = try? NSRegularExpression(pattern: "\\{\\{(date|time):([^}]+)\\}\\}") {
            let ns = out as NSString
            var result = out
            for m in re.matches(in: out, range: NSRange(location: 0, length: ns.length)).reversed() {
                let fmt = Templates.momentToICU(ns.substring(with: m.range(at: 2)))
                let f = DateFormatter()
                f.dateFormat = fmt
                result = (result as NSString).replacingCharacters(in: m.range, with: f.string(from: now))
            }
            out = result
        }
        out = out.replacingOccurrences(of: "{{date}}", with: df.string(from: now))
        out = out.replacingOccurrences(of: "{{time}}", with: tf.string(from: now))
        out = out.replacingOccurrences(of: "{{title}}", with: title)
        return out
    }

    /// Converts common Moment.js tokens to ICU date format tokens.
    static func momentToICU(_ m: String) -> String {
        var s = m
        let map: [(String, String)] = [("YYYY", "yyyy"), ("YY", "yy"), ("DDDD", "DDD"), ("DD", "dd"), ("Do", "d"), ("dddd", "EEEE"), ("ddd", "EEE"), ("A", "a")]
        for (a, b) in map { s = s.replacingOccurrences(of: a, with: b) }
        if !s.contains("dd") && s.contains("D") { s = s.replacingOccurrences(of: "D", with: "d") }
        return s
    }
}
