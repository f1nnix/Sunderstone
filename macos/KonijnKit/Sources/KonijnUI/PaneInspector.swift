#if os(macOS)
// The window's inspector (its right sidebar): the panes agents write into
// `.konijn/panes` folders (konijn-app panes.rs), one section each, in the
// core's order (`WindowSnapshot.panes`: the vault's, and the folders' the
// window's note is in). The split view's inspector item holds it; the
// window shows it, and its toolbar toggle, only while it has panes.
//
// A section is a header (the pane's symbol and title, a pin when pinned, a
// menu and the disclosure chevron) over the pane's composed document in
// the note's own editor (`EditorController(embedded:)`: Live Preview, the
// same type and colours), as tall as its text. Embeds, the parts that come
// from notes, have a rule in the leading margin: hovering it names the
// note, a click opens it there (`konijn://open?path=&line=`); one that
// points nowhere reads "not found". A header dragged moves its pane
// (`PaneInput.move`, as Move Up/Down in its menu).
//
// Agent runs are transient panes, first and read-only: no pin, menu or
// drag; while one runs, a spinner and Cancel; its × stops it, or once it
// ended, dismisses it. A run started from the window shows the inspector.
//
// Editing (konijn-ffi `PaneInput`): a click on a checkbox goes at once as
// exact edits of the shown version; typing is handed over as the whole
// text 600 ms after it stops (and before anything that may show another
// note, and on quit). When the pane's version moves: the same text is only
// recorded; with nothing unsent the core's text replaces ours (an edit it
// turned down comes back that way); with something unsent ours goes over,
// with the version it comes from, and the core merges.

import AppKit
import KonijnRust
import KonijnCore
import KonijnEditor

@MainActor
final class PaneInspectorViewController: NSViewController {
    unowned let store: AppStore
    let windowID: UInt64
    let scroll = NSScrollView()
    private let stack = NSStackView()
    /// The sections shown, in order.
    private(set) var sections: [PaneSection] = []

    init(store: AppStore, window: UInt64) {
        self.store = store
        windowID = window
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = true
        let document = InspectorDocumentView()
        document.inspector = self
        document.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scroll.documentView = document
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -12),
        ])
        scroll.setAccessibilityLabel("Panes")
        view = scroll
    }

    /// The window's panes (`ids`, in order), from the vault's (`items`).
    func update(_ ids: [UInt64], items: [UInt64: PaneItem]) {
        _ = view
        let shown = ids.filter { items[$0] != nil }
        var byID: [UInt64: PaneSection] = [:]
        for s in sections { byID[s.paneID] = s }
        var next: [PaneSection] = []
        for id in shown {
            let s = byID.removeValue(forKey: id) ?? makeSection(items[id]!)
            next.append(s)
        }
        // Gone: hand over what was typed (the core drops it if the pane went).
        for s in byID.values {
            s.flush()
            s.removeFromParent()
            s.view.removeFromSuperview()
        }
        if next.map(\.paneID) != sections.map(\.paneID) {
            for v in stack.arrangedSubviews { stack.removeArrangedSubview(v) }
            for s in next {
                stack.addArrangedSubview(s.view)
                if s.widthConstraint == nil {
                    s.widthConstraint = s.view.widthAnchor.constraint(equalTo: stack.widthAnchor)
                    s.widthConstraint?.isActive = true
                }
            }
        }
        sections = next
        for (i, s) in next.enumerated() {
            s.isFirst = i == 0
            s.apply(items[s.paneID]!)
        }
    }

    private func makeSection(_ item: PaneItem) -> PaneSection {
        let s = PaneSection(store: store, window: windowID, item: item)
        s.inspector = self
        addChild(s)
        return s
    }

    func section(_ id: UInt64) -> PaneSection? { sections.first { $0.paneID == id } }

    /// The section titled `title` (scripts).
    func section(titled title: String) -> PaneSection? { sections.first { $0.item.title == title } }

    /// Hand every pane's typing over.
    func flush() {
        for s in sections { s.flush() }
    }

    func settingsChanged(_ s: KonijnCore.Settings) {
        for section in sections { section.editor.settings = s }
    }

    func restyleAll() {
        for s in sections { s.editor.restyleAll() }
    }

    /// Whether `responder` is one of the panes' text views.
    func owns(_ responder: NSResponder?) -> Bool {
        sections.contains { $0.editor.textView === responder }
    }

    /// Where a pane dragged to `y` (in `view`) drops: before section
    /// `index` (the count: after the last), and the y of the line between.
    /// Runs' panes stay first: nothing drops above them.
    func dropPlace(at y: CGFloat, in view: NSView) -> (index: Int, lineY: CGFloat) {
        for (i, s) in sections.enumerated() where !s.item.transient {
            let f = s.view.convert(s.view.bounds, to: view)
            if y < f.midY { return (i, f.minY + 4) }
        }
        let last = sections.last.map { $0.view.convert($0.view.bounds, to: view).maxY } ?? 0
        return (sections.count, last)
    }

    /// Pane `id` dropped before section `index`: moved there by the core
    /// (next to a pinned pane it is pinned, next to another unpinned).
    func drop(_ id: UInt64, at index: Int) -> Bool {
        guard let from = sections.firstIndex(where: { $0.paneID == id }), !sections[from].item.transient,
              index != from, index != from + 1, index >= sections.prefix(while: { $0.item.transient }).count else { return false }
        if index < sections.count {
            store.send(.pane(pane: id, input: .move(target: sections[index].paneID, after: false)))
        } else if let last = sections.last {
            store.send(.pane(pane: id, input: .move(target: last.paneID, after: true)))
        }
        return true
    }

    /// The pane shown before / after `id` in this window, among those that
    /// move (not runs' panes).
    func neighbour(of id: UInt64, after: Bool) -> PaneSection? {
        guard let i = sections.firstIndex(where: { $0.paneID == id }) else { return nil }
        let j = after ? i + 1 : i - 1
        guard sections.indices.contains(j), !sections[j].item.transient else { return nil }
        return sections[j]
    }
}

extension NSPasteboard.PasteboardType {
    /// A pane's header dragged within an inspector (its id).
    static let konijnPane = NSPasteboard.PasteboardType("app.konijn.pane")
}

/// The inspector's scrolled content, from the top. Panes dragged by their
/// headers drop between the others: a line shows where.
@MainActor
final class InspectorDocumentView: NSView {
    weak var inspector: PaneInspectorViewController?
    private let insertion = NSBox()
    private var dropIndex: Int?

    override init(frame: NSRect) {
        super.init(frame: frame)
        insertion.boxType = .custom
        insertion.borderWidth = 0
        insertion.cornerRadius = 1
        insertion.fillColor = .controlAccentColor
        insertion.isHidden = true
        addSubview(insertion)
        registerForDraggedTypes([.konijnPane])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    private func dragged(_ info: any NSDraggingInfo) -> UInt64? {
        guard info.draggingSource is PaneHeaderView else { return nil }
        return info.draggingPasteboard.string(forType: .konijnPane).flatMap { UInt64($0) }
    }

    override func draggingEntered(_ info: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(info) }

    override func draggingUpdated(_ info: any NSDraggingInfo) -> NSDragOperation {
        guard dragged(info) != nil, let inspector else { return [] }
        let y = convert(info.draggingLocation, from: nil).y
        let (index, lineY) = inspector.dropPlace(at: y, in: self)
        dropIndex = index
        insertion.frame = NSRect(x: PaneHeaderView.inset, y: lineY - 1, width: bounds.width - 2 * PaneHeaderView.inset, height: 2)
        insertion.isHidden = false
        return .move
    }

    override func draggingExited(_ info: (any NSDraggingInfo)?) {
        insertion.isHidden = true
        dropIndex = nil
    }

    override func draggingEnded(_ info: any NSDraggingInfo) {
        insertion.isHidden = true
    }

    override func performDragOperation(_ info: any NSDraggingInfo) -> Bool {
        insertion.isHidden = true
        guard let id = dragged(info), let index = dropIndex, let inspector else { return false }
        dropIndex = nil
        return inspector.drop(id, at: index)
    }
}

// MARK: - A pane

@MainActor
final class PaneSection: NSViewController, EditorControllerDelegate, NSMenuDelegate {
    unowned let store: AppStore
    let windowID: UInt64
    let paneID: UInt64
    private(set) var item: PaneItem
    weak var inspector: PaneInspectorViewController?
    let editor = EditorController(embedded: true)
    let header = PaneHeaderView()
    private let separator = NSBox()
    private var bodyHeight: NSLayoutConstraint!
    private var expandedBottom: NSLayoutConstraint!
    private var collapsedBottom: NSLayoutConstraint!
    private var separatorTop: NSLayoutConstraint!
    /// The document version the editor's text derives from (0: none yet).
    private(set) var shownVersion: UInt64 = 0
    /// The embeds where the text has them now (moved along with typing
    /// until the core's next version).
    private(set) var embeds: [Embed] = []
    private var marks: [EmbedMarkView] = []
    /// Set while the core's text goes in (embeds don't move with it).
    private var replacing = false
    private var heightScheduled = false
    var widthConstraint: NSLayoutConstraint?
    /// Collapsed as last asked, until the core agrees.
    private var pendingCollapsed: Bool?

    struct Embed: Equatable {
        var range: NSRange
        var link: String
        var sourcePath: String?
        var sourceLine: UInt32?
        var title: String
        var missing: Bool
        var readOnly: Bool

        init(_ e: PaneEmbed) {
            range = NSRange(location: Int(e.start), length: Int(e.end) - Int(e.start))
            link = e.link
            sourcePath = e.sourcePath
            sourceLine = e.sourceLine
            title = e.sourceTitle
            missing = e.missing
            readOnly = e.readOnly
        }
    }

    var isFirst = false {
        didSet { separator.isHidden = isFirst }
    }

    var collapsed: Bool { pendingCollapsed ?? item.collapsed }

    init(store: AppStore, window: UInt64, item: PaneItem) {
        self.store = store
        windowID = window
        paneID = item.id
        self.item = item
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        header.translatesAutoresizingMaskIntoConstraints = false
        header.onToggle = { [weak self] in self?.toggleCollapsed() }
        header.paneID = paneID
        header.chevron.target = self
        header.chevron.action = #selector(chevronClicked(_:))
        header.menuButton.target = self
        header.menuButton.action = #selector(showMenu(_:))
        header.cancelButton.target = self
        header.cancelButton.action = #selector(cancelRun)
        header.closeButton.target = self
        header.closeButton.action = #selector(closePane)
        let headerMenu = NSMenu()
        headerMenu.delegate = self
        header.menu = headerMenu

        addChild(editor)
        editor.delegate = self
        let body = editor.view
        body.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(separator)
        root.addSubview(header)
        root.addSubview(body)
        bodyHeight = body.heightAnchor.constraint(equalToConstant: 24)
        expandedBottom = root.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: 8)
        collapsedBottom = root.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: 2)
        separatorTop = separator.topAnchor.constraint(equalTo: root.topAnchor, constant: 4)
        NSLayoutConstraint.activate([
            separatorTop,
            separator.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: PaneHeaderView.inset),
            separator.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -PaneHeaderView.inset),
            header.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 4),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            body.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 2),
            body.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bodyHeight,
        ])
        view = root

        editor.sideMargins = (PaneHeaderView.inset, PaneHeaderView.inset)
        editor.settings = store.editorSettings
        editor.resolver = store.links
        editor.completeLinks = { [unowned store] q in store.core.completeLinks(query: q, limit: 8).map(\.name) }
        editor.mayEdit = { [weak self] r in self?.mayEdit(r) ?? true }
        editor.onHeightChange = { [weak self] in self?.scheduleHeight() }
        editor.textView.contextMenuItems = { [weak self] at in self?.contextItems(at: at) ?? [] }
        editor.textView.setAccessibilityLabel(item.title)
        NotificationCenter.default.addObserver(self, selector: #selector(storageEdited(_:)),
                                               name: NSTextStorage.didProcessEditingNotification, object: editor.textView.textStorage)
        showCollapsed(item.collapsed)
    }

    // MARK: - The core's pane

    func apply(_ p: PaneItem) {
        _ = view
        item = p
        header.show(title: p.title, symbol: p.icon, pinned: p.pinned, run: p.transient ? p.running : nil)
        editor.textView.setAccessibilityLabel(p.title)
        editor.url = URL(filePath: p.absPath)
        editor.readOnly = p.readOnly
        if let pending = pendingCollapsed, pending == p.collapsed { pendingCollapsed = nil }
        showCollapsed(collapsed)
        if p.ready, p.version != shownVersion { versionMoved() }
    }

    private func versionMoved() {
        guard let doc = store.core.paneDocument(pane: paneID) else { return }
        if shownVersion == 0 {
            adopt(doc)
            replacing = true
            editor.load(doc.text, url: URL(filePath: item.absPath), caret: 0)
            replacing = false
            shownVersion = doc.version
        } else if editor.noteText == doc.text {
            shownVersion = doc.version
            adopt(doc)
            editor.markSynced()
        } else if !editor.isDirty {
            adopt(doc)
            replacing = true
            editor.applyAnywhere(doc.text)
            replacing = false
            editor.markSynced()
            shownVersion = doc.version
        } else {
            // Typed meanwhile: ours goes over, from the version it started
            // on; the core merges and answers with a new version.
            store.send(.pane(pane: paneID, input: .textChanged(text: editor.noteText, seen: shownVersion)))
            editor.markSynced()
        }
        scheduleHeight()
    }

    private func adopt(_ doc: PaneDocument) {
        embeds = doc.embeds.map(Embed.init)
        editor.missingEmbeds = Set(embeds.filter(\.missing).map(\.link))
    }

    /// Hand the typing over, if any.
    func flush() {
        guard shownVersion != 0, editor.isDirty else { return }
        store.send(.pane(pane: paneID, input: .textChanged(text: editor.noteText, seen: shownVersion)))
        editor.markSynced()
    }

    // MARK: - Embeds

    /// Typing moves the embeds after it; typing in one grows it.
    @objc private func storageEdited(_ n: Notification) {
        guard !replacing, let ts = n.object as? NSTextStorage, ts.editedMask.contains(.editedCharacters) else { return }
        let r = ts.editedRange, delta = ts.changeInLength
        let start = r.location, newEnd = NSMaxRange(r), oldEnd = newEnd - delta
        func mapStart(_ p: Int) -> Int { p <= start ? p : p >= oldEnd ? p + delta : newEnd }
        func mapEnd(_ p: Int) -> Int { p < start ? p : p >= oldEnd ? p + delta : start }
        embeds = embeds.map { e in
            var e = e
            let s = mapStart(e.range.location), end = max(mapEnd(NSMaxRange(e.range)), s)
            e.range = NSRange(location: s, length: end - s)
            return e
        }
        scheduleHeight()
    }

    /// The user may change `r`: not in a read-only embed, not across an
    /// embed's edge (the core would turn that down).
    private func mayEdit(_ r: NSRange) -> Bool {
        // A read-only pane (a run's, a file that isn't UTF-8): not even its checkboxes.
        if item.readOnly { return false }
        for e in embeds {
            let inside = e.range.location <= r.location && NSMaxRange(r) <= NSMaxRange(e.range)
            let interior = NSRange(location: e.range.location + 1, length: max(e.range.length - 1, 0))
            if r.length > 0, !inside, NSIntersectionRange(r, interior).length > 0 { return false }
            if e.readOnly, inside || NSIntersectionRange(r, e.range).length > 0 { return false }
        }
        return true
    }

    /// The embed holding character `at`.
    func embed(at: Int) -> Embed? {
        embeds.first { $0.range.location <= at && at < NSMaxRange($0.range) }
    }

    /// Open the note an embed comes from, at its line.
    func openSource(_ e: Embed) {
        guard let path = e.sourcePath else { return }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#")
        var url = "konijn://open?path=" + (path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path)
        if let line = e.sourceLine { url += "&line=\(line)" }
        store.flushEditors()
        store.send(.openUrl(url: url))
    }

    private func contextItems(at: Int) -> [NSMenuItem] {
        guard let e = embed(at: at), !e.missing, e.sourcePath != nil else { return [] }
        let item = NSMenuItem(title: "Open “\(e.title)”", action: #selector(openSourceItem(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = e.range.location
        return [item]
    }

    @objc private func openSourceItem(_ sender: NSMenuItem) {
        guard let at = sender.representedObject as? Int, let e = embed(at: at) else { return }
        openSource(e)
    }

    /// The marks beside the embeds that come from notes, where the text
    /// has them now.
    private func layoutMarks() {
        guard let tv = editor.textView, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
        let length = tv.textStorage?.length ?? 0
        let shown = collapsed ? [] : embeds.filter { !$0.missing && $0.sourcePath != nil && $0.range.length > 0 && NSMaxRange($0.range) <= length }
        while marks.count > shown.count { marks.removeLast().removeFromSuperview() }
        while marks.count < shown.count {
            let m = EmbedMarkView()
            m.onClick = { [weak self, weak m] in
                guard let self, let m, let e = self.embeds.first(where: { $0.range.location == m.at }) else { return }
                self.openSource(e)
            }
            tv.addSubview(m)
            marks.append(m)
        }
        let origin = tv.textContainerOrigin
        for (e, m) in zip(shown, marks) {
            let glyphs = lm.glyphRange(forCharacterRange: e.range, actualCharacterRange: nil)
            var top = CGFloat.greatestFiniteMagnitude, bottom: CGFloat = 0
            lm.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, _, _ in
                guard used.height > 0 else { return }
                top = min(top, used.minY)
                bottom = max(bottom, used.maxY)
            }
            _ = tc
            guard bottom > top else {
                m.isHidden = true
                continue
            }
            m.isHidden = false
            m.at = e.range.location
            m.title = e.title
            m.frame = NSRect(x: origin.x - 12, y: top + origin.y + 2, width: 9, height: bottom - top - 4)
        }
    }

    // MARK: - Size

    private func scheduleHeight() {
        guard !heightScheduled else { return }
        heightScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.heightScheduled = false
                self.updateHeight()
            }
        }
    }

    private func updateHeight() {
        let h = editor.fittingHeight
        if abs(bodyHeight.constant - h) > 0.5 { bodyHeight.constant = h }
        layoutMarks()
    }

    // MARK: - Collapsing

    private func showCollapsed(_ c: Bool) {
        header.chevron.state = c ? .off : .on
        header.setAccessibilityExpanded(!c)
        guard editor.view.isHidden != c || !(expandedBottom.isActive || collapsedBottom.isActive) else { return }
        editor.view.isHidden = c
        // One bottom at a time (deactivated first: both at once conflict).
        (c ? expandedBottom : collapsedBottom).isActive = false
        (c ? collapsedBottom : expandedBottom).isActive = true
        if !c { scheduleHeight() } else { layoutMarks() }
    }

    func toggleCollapsed() {
        let c = !collapsed
        if c { flush() }
        if c, let r = view.window?.firstResponder as? NSView, r.isDescendant(of: editor.view) {
            view.window?.makeFirstResponder(nil)
        }
        pendingCollapsed = c
        showCollapsed(c)
        store.send(.pane(pane: paneID, input: .setCollapsed(collapsed: c)))
    }

    @objc private func chevronClicked(_ sender: NSButton) {
        toggleCollapsed()
    }

    // MARK: - The menu

    @objc private func showMenu(_ sender: NSButton) {
        let menu = NSMenu()
        fillMenu(menu)
        popUp(menu)
    }

    /// Under the menu button, its trailing edge at the button's (inside
    /// the inspector).
    func popUp(_ menu: NSMenu) {
        let b = header.menuButton
        _ = menu.popUp(positioning: nil, at: NSPoint(x: b.bounds.maxX - menu.size.width + 6, y: b.bounds.maxY + 4), in: b)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        fillMenu(menu)
    }

    /// Pin, Open as Note, Move Up/Down, Close Pane.
    func fillMenu(_ menu: NSMenu) {
        func add(_ title: String, _ action: Selector, enabled: Bool = true) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: enabled ? action : nil, keyEquivalent: "")
            i.target = self
            i.isEnabled = enabled
            menu.addItem(i)
            return i
        }
        menu.autoenablesItems = false
        if item.references {
            // The notes that link here: no file to pin, move, open or close.
            _ = add("Notes That Link Here", #selector(togglePin), enabled: false)
            return
        }
        if item.transient {
            // A run's pane: no file to pin, move or open.
            _ = add(item.running ? "Cancel Run" : "Close Pane", item.running ? #selector(cancelRun) : #selector(closePane))
            return
        }
        _ = add(item.pinned ? "Unpin" : "Pin", #selector(togglePin))
        _ = add("Open as Note", #selector(openAsNote))
        menu.addItem(.separator())
        _ = add("Move Up", #selector(movePaneUp), enabled: inspector?.neighbour(of: paneID, after: false) != nil)
        _ = add("Move Down", #selector(movePaneDown), enabled: inspector?.neighbour(of: paneID, after: true) != nil)
        menu.addItem(.separator())
        let close = add("Close Pane", #selector(closePane), enabled: !item.pinned)
        close.toolTip = item.pinned ? "Unpin the pane to close it." : "Moves the pane’s file to the Trash."
    }

    @objc func togglePin() {
        store.send(.pane(pane: paneID, input: .pin(pinned: !item.pinned)))
    }

    @objc func openAsNote() {
        flush()
        store.flushEditors()
        let newWindow = NSApp.currentEvent?.modifierFlags.contains(.command) == true
        store.send(.pane(pane: paneID, input: .open(newWindow: newWindow)))
    }

    @objc func movePaneUp() {
        guard let prev = inspector?.neighbour(of: paneID, after: false) else { return }
        store.send(.pane(pane: paneID, input: .move(target: prev.paneID, after: false)))
    }

    @objc func movePaneDown() {
        guard let next = inspector?.neighbour(of: paneID, after: true) else { return }
        store.send(.pane(pane: paneID, input: .move(target: next.paneID, after: true)))
    }

    /// An unpinned pane's file to the Trash; a run's pane: the run
    /// stopped while it runs, else the pane dismissed.
    @objc func closePane() {
        guard !item.pinned else { return NSSound.beep() }
        flush()
        store.send(.pane(pane: paneID, input: .close))
    }

    @objc func cancelRun() {
        store.send(.pane(pane: paneID, input: .cancel))
    }

    // MARK: - EditorControllerDelegate

    func editor(_ editor: EditorController, open link: LinkTarget.Kind) {
        switch link {
        case let .note(target):
            flush()
            store.flushEditors()
            let newWindow = NSApp.currentEvent?.modifierFlags.contains(.command) == true
            store.send(.window(window: windowID, input: .openLink(target: target, newWindow: newWindow)))
        case let .url(s):
            if s.lowercased().hasPrefix("konijn:") {
                flush()
                store.flushEditors()
                store.send(.openUrl(url: s))
            } else if let u = URL(string: s) {
                NSWorkspace.shared.open(u)
            }
        }
    }

    func editorWantsSave(_ editor: EditorController) {
        flush()
    }

    func editorDidEdit(_ editor: EditorController) {}

    func editorSelectionChanged(_ editor: EditorController) {
        if view.window?.isKeyWindow == true { store.updateFocus() }
        // The caret onto the empty last line, or off it.
        scheduleHeight()
    }

    /// No attachments in panes: a pasted file goes in as text.
    func editor(_ editor: EditorController, attach items: [PastedItem]) -> UInt64? { nil }

    /// A checkbox: at once, as exact edits of the version shown.
    func editor(_ editor: EditorController, clicked edits: [TextEdit], clean: Bool) {
        guard shownVersion != 0 else { return }
        if clean {
            let e = edits.map { NoteEdit(start: UInt32($0.range.lowerBound), end: UInt32($0.range.upperBound), text: $0.text) }
            store.send(.pane(pane: paneID, input: .edit(seen: shownVersion, edits: e)))
            editor.markSynced()
        } else {
            flush()
        }
    }
}

// MARK: - The header

/// A pane's header: its symbol, title and pin, the menu, the chevron. A
/// click on it (not on a button) collapses or expands the pane, as the
/// chevron does; dragged, it moves the pane among the others.
@MainActor
final class PaneHeaderView: NSView, NSDraggingSource {
    static let inset: CGFloat = 16
    let icon = NSImageView()
    let title = NSTextField(labelWithString: "")
    let pin = NSImageView()
    let menuButton = NSButton()
    let chevron = NSButton()
    /// A run's pane: under way, its Cancel button; its close button.
    let spinner = NSProgressIndicator()
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    let closeButton = NSButton()
    var onToggle: (() -> Void)?
    var paneID: UInt64 = 0
    /// Dragging moves it (not a run's pane).
    var movable = true
    private var shownSymbol: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        icon.symbolConfiguration = .init(textStyle: .body, scale: .medium)
        icon.contentTintColor = .secondaryLabelColor
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        title.font = .preferredFont(forTextStyle: .headline)
        title.textColor = .labelColor
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        pin.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "Pinned")
        pin.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        pin.contentTintColor = .tertiaryLabelColor
        pin.toolTip = "Pinned"
        pin.setContentHuggingPriority(.required, for: .horizontal)
        pin.setContentCompressionResistancePriority(.required, for: .horizontal)
        menuButton.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "Pane Menu")
        menuButton.isBordered = false
        menuButton.bezelStyle = .accessoryBarAction
        menuButton.imagePosition = .imageOnly
        menuButton.symbolConfiguration = .init(textStyle: .body, scale: .medium)
        menuButton.contentTintColor = .secondaryLabelColor
        menuButton.toolTip = "Pane menu"
        menuButton.setContentHuggingPriority(.required, for: .horizontal)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.setAccessibilityLabel("Running")
        cancelButton.controlSize = .small
        cancelButton.bezelStyle = .push
        cancelButton.toolTip = "Stop the run"
        cancelButton.setContentHuggingPriority(.required, for: .horizontal)
        closeButton.image = NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: "Close")
        closeButton.isBordered = false
        closeButton.bezelStyle = .accessoryBarAction
        closeButton.imagePosition = .imageOnly
        closeButton.symbolConfiguration = .init(textStyle: .body, scale: .medium)
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.setContentHuggingPriority(.required, for: .horizontal)
        for v in [spinner, cancelButton, closeButton] { v.isHidden = true }
        chevron.bezelStyle = .disclosure
        chevron.setButtonType(.onOff)
        chevron.title = ""
        chevron.state = .on
        chevron.setAccessibilityLabel("Show or Hide")
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let stack = NSStackView(views: [icon, spinner, title, pin, spacer, cancelButton, menuButton, closeButton, chevron])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.setCustomSpacing(4, after: title)
        stack.edgeInsets = NSEdgeInsets(top: 0, left: Self.inset, bottom: 0, right: Self.inset - 4)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: 28),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.disclosureTriangle)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// `run`: a run's pane, and whether it runs.
    func show(title t: String, symbol: String?, pinned: Bool, run: Bool?) {
        if title.stringValue != t { title.stringValue = t }
        let name = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil ? $0 : nil } ?? "doc.text"
        if shownSymbol != name {
            shownSymbol = name
            icon.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        }
        pin.isHidden = !pinned
        movable = run == nil
        menuButton.isHidden = run != nil
        closeButton.isHidden = run == nil
        let running = run == true
        cancelButton.isHidden = !running
        closeButton.toolTip = running ? "Stop the run" : "Close"
        // Under way: the spinner in the symbol's place.
        if running, spinner.isHidden {
            icon.isHidden = true
            spinner.isHidden = false
            spinner.startAnimation(nil)
        } else if !running, !spinner.isHidden {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            icon.isHidden = false
        }
        setAccessibilityLabel(pinned ? "\(t), pinned" : running ? "\(t), running" : t)
    }

    /// The title and symbol are labels: their clicks come here. A click
    /// toggles; a drag of a few points moves the pane.
    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 1, let window else { return }
        let start = event.locationInWindow
        while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            if next.type == .leftMouseUp {
                onToggle?()
                return
            }
            let p = next.locationInWindow
            if hypot(p.x - start.x, p.y - start.y) > 4 {
                if movable { beginDrag(event) }
                return
            }
        }
    }

    private func beginDrag(_ event: NSEvent) {
        let item = NSPasteboardItem()
        item.setString(String(paneID), forType: .konijnPane)
        let drag = NSDraggingItem(pasteboardWriter: item)
        let image = NSImage(size: bounds.size)
        if let rep = bitmapImageRepForCachingDisplay(in: bounds) {
            cacheDisplay(in: bounds, to: rep)
            image.addRepresentation(rep)
        }
        drag.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [drag], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    override func accessibilityPerformPress() -> Bool {
        onToggle?()
        return true
    }
}

// MARK: - An embed's mark

/// The rule in the leading margin beside an embed: it names the note the
/// embed shows (tooltip) and opens it there on a click.
@MainActor
final class EmbedMarkView: NSView {
    /// The embed's start in the text (which embed it is).
    var at = 0
    var title = "" {
        didSet {
            toolTip = "From “\(title)” — click to open it"
            setAccessibilityLabel("Open “\(title)”")
        }
    }
    var onClick: (() -> Void)?
    private var hovering = false {
        didSet { if hovering != oldValue { needsDisplay = true } }
    }
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let rule = NSRect(x: bounds.midX - 1, y: bounds.minY, width: 2, height: bounds.height)
        (hovering ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor).setFill()
        NSBezierPath(roundedRect: rule, xRadius: 1, yRadius: 1).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .cursorUpdate], owner: self)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func cursorUpdate(with event: NSEvent) { NSCursor.pointingHand.set() }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }
}
#endif
