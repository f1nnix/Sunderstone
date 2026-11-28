#if os(macOS)
// One window per core window: the core's windows are native tabs, all in
// one tab group in the core's order (AppStore.syncWindows). A window is the
// system's split view, as AppKit's templates make it: the vault's sidebar
// (a source list) and the note, a unified toolbar over them with the
// sidebar's tracking separator, the content under the toolbar. A note's
// banner is the note item's top accessory, the system's bar under the
// toolbar.
//
// The title is the note's name (the vault's when there is none), the
// subtitle its folder, or a notice while it shows (AppStore.applyNotices).
//
// The agents' panes are the split view's inspector (PaneInspector.swift),
// with the toolbar's inspector toggle at the trailing end: both only while
// the window has panes. Whether it shows is the user's, per vault
// (AppStore.inspectorShown).
//
// Frames: the first window takes the last saved frame; tabs share their
// group's; whichever window the user moves or resizes saves it.

public import AppKit
import KonijnRust
import KonijnEditor

@MainActor
public final class NoteWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    public let id: UInt64
    unowned let store: AppStore
    let split = WindowSplitViewController()
    let sidebar: SidebarViewController
    let content: NoteContentViewController
    let inspector: PaneInspectorViewController
    let inspectorItem: NSSplitViewItem
    /// The inspector shows (as last applied or chosen by the user).
    private var inspectorWanted = false
    /// The inspector was given its width (the first time it showed).
    private var inspectorSized = false
    private var panesApplied = false
    private(set) var snapshot: WindowSnapshot
    /// The rename popover, while it shows.
    var rename: RenamePopover?
    private var navigation: NSToolbarItemGroup?
    private var notice: NoticeItem?
    /// The notice in the subtitle, if any.
    var shownNotice: NoticeItem? { notice }
    private var closingFromCore = false
    private var seenRename: UInt64
    private var seenFocus: UInt64
    private var seenPaneRequest: UInt64
    /// Add to Panes asked for this pane; chosen once the inspector has it.
    private var pendingPane: UInt64?
    /// What this window last told the core about the sidebar, until the
    /// core's snapshot agrees (another update may come first).
    private var pendingVisible: (Bool, Date)?
    private var resizeTimer: Timer?
    private var firstResponderObservation: NSKeyValueObservation?

    static let tabbingIdentifier = "KonijnMain"
    /// The windows' frame in the defaults (AppKit's `NSWindow Frame KonijnMain`).
    static let frameName = "KonijnMain"

    init(store: AppStore, window ws: WindowSnapshot) {
        id = ws.id
        self.store = store
        snapshot = ws
        seenRename = ws.renameRequests
        seenPaneRequest = ws.paneRequests
        // The note's own request (it was shown before the window was made)
        // puts the keyboard in it once it is in.
        seenFocus = 0
        sidebar = SidebarViewController(store: store)
        content = NoteContentViewController(store: store, window: ws.id)
        inspector = PaneInspectorViewController(store: store, window: ws.id)
        inspectorItem = NSSplitViewItem(inspectorWithViewController: inspector)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 780),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = ws.title
        window.minSize = NSSize(width: 520, height: 360)
        window.tabbingMode = .preferred
        window.tabbingIdentifier = Self.tabbingIdentifier
        window.toolbarStyle = .unified
        window.titleVisibility = .visible
        window.isRestorable = false
        super.init(window: window)
        window.delegate = self

        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 180
        sidebarItem.maximumThickness = 460
        sidebarItem.canCollapse = true
        sidebarItem.isCollapsed = !store.snapshot.sidebar.visible
        let contentItem = NSSplitViewItem(viewController: content)
        contentItem.minimumThickness = 320
        inspectorItem.minimumThickness = 260
        inspectorItem.maximumThickness = 440
        inspectorItem.preferredThicknessFraction = 0.25
        inspectorItem.canCollapse = true
        inspectorItem.isCollapsed = true
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(contentItem)
        split.addSplitViewItem(inspectorItem)
        split.hasPanes = { [weak self] in self?.hasPanes ?? false }
        // The note's banner: under the toolbar, over the note's column.
        contentItem.addTopAlignedAccessoryViewController(content.banner)
        // The focused block's path (Focus In), under it.
        contentItem.addTopAlignedAccessoryViewController(content.focusBar)
        window.contentViewController = split

        let toolbar = NSToolbar(identifier: "KonijnMain")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar

        // A tab joins its group's frame (AppKit gives it); the first window
        // takes the size asked for (scripts) or the user's last frame.
        window.setContentSize(store.launch.size ?? NSSize(width: 1180, height: 780))
        if let key = store.activeWindow?.window ?? store.orderedWindows.first?.window {
            window.setFrame(key.frame, display: false)
        } else if store.launch.script == nil, window.setFrameUsingName(Self.frameName) {
            // Where the user left it.
        } else {
            window.center()
        }
        split.splitView.layoutSubtreeIfNeeded()
        if !sidebarItem.isCollapsed {
            split.splitView.setPosition(store.snapshot.sidebar.width, ofDividerAt: 0)
        }
        content.editor.settings = store.editorSettings
        content.editor.resolver = store.links
        content.editor.completeLinks = { [unowned store] q in store.core.completeLinks(query: q, limit: 8).map(\.name) }

        NotificationCenter.default.addObserver(self, selector: #selector(splitResized), name: NSSplitView.didResizeSubviewsNotification, object: split.splitView)
        firstResponderObservation = window.observe(\.firstResponder) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, self.window?.isKeyWindow == true else { return }
                self.store.updateFocus()
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    var sidebarItem: NSSplitViewItem { split.splitViewItems[0] }

    // MARK: - The core's window

    func update(_ ws: WindowSnapshot) {
        let old = snapshot
        snapshot = ws
        guard let window else { return }
        if window.title != ws.title { window.title = ws.title }
        updateSubtitle()
        navigation?.subitems.first?.isEnabled = ws.canGoBack
        navigation?.subitems.last?.isEnabled = ws.canGoForward
        content.apply(ws, old: old)
        applyPanes()
        if ws.focusRequests != seenFocus {
            seenFocus = ws.focusRequests
            focusEditor()
        }
        if ws.renameRequests != seenRename {
            seenRename = ws.renameRequests
            // (Not in a window not shown yet: a background launch.)
            if !store.headless { beginRename() }
        }
    }

    func updateSubtitle() {
        let text: String
        if let notice {
            text = Self.subtitle(notice)
        } else if let folder = snapshot.note?.folder, !folder.isEmpty {
            text = folder.split(separator: "/").joined(separator: " › ")
        } else if snapshot.note != nil {
            text = store.snapshot.vault?.name ?? ""
        } else {
            text = ""
        }
        if window?.subtitle != text { window?.subtitle = text }
    }

    func showNotice(_ n: NoticeItem?) {
        guard n != notice else { return }
        notice = n
        updateSubtitle()
    }

    /// A notice as subtitle text: a subtitle is plain text, so a warning's
    /// or a confirmation's symbol becomes its text glyph; other symbols are
    /// left out.
    static func subtitle(_ n: NoticeItem) -> String {
        guard let symbol = n.symbol else { return n.text }
        if symbol.hasPrefix("exclamationmark") || symbol.hasPrefix("xmark") { return "⚠︎ " + n.text }
        if symbol.hasPrefix("checkmark") { return "✓ " + n.text }
        return n.text
    }

    /// The core closed it (Close Tab, the note was trashed, the app quits).
    func closeFromCore() {
        closingFromCore = true
        rename?.close()
        resizeTimer?.invalidate()
        firstResponderObservation = nil
        NotificationCenter.default.removeObserver(self)
        window?.close()
    }

    // MARK: - Panes (the inspector)

    /// The window shows panes.
    var hasPanes: Bool { !inspector.sections.isEmpty }

    /// The window's panes from the core; the inspector and its toggle
    /// while there are any, shown as the user last chose for the vault.
    func applyPanes() {
        let before = Set(inspector.sections.map(\.paneID))
        inspector.update(snapshot.panes, items: store.panesByID)
        setInspectorToggle(hasPanes)
        // A run just started from this window: its pane shows.
        let started = snapshot.panes.contains { store.panesByID[$0]?.transient == true && !before.contains($0) }
        if started, panesApplied, store.snapshot.activeWindow == id, !store.inspectorShown {
            store.setInspectorShown(true, apply: false)
        }
        panesApplied = true
        // Add to Panes: its pane shows, chosen (once the inspector has it).
        if snapshot.paneRequests != seenPaneRequest {
            seenPaneRequest = snapshot.paneRequests
            pendingPane = snapshot.paneRequest
        }
        if let id = pendingPane, let section = inspector.section(id) {
            pendingPane = nil
            if !store.inspectorShown { store.setInspectorShown(true, apply: false) }
            inspector.select(id, byUser: false)
            // Ask Agent…: the keyboard in the draft's composer, once the
            // inspector is out.
            if (section as? RunSection)?.run?.state == .draft {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.inspector.focusComposer() }
                }
            }
        }
        let want = hasPanes && store.inspectorShown
        inspectorWanted = want
        updateToggleBadge()
        guard inspectorItem.isCollapsed == want else { return }
        let animate = window?.isKeyWindow == true && window?.isVisible == true
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if want, !inspectorSized {
            // The first time: as wide as the others were last made.
            inspectorSized = true
            inspectorItem.isCollapsed = false
            let sv = split.splitView
            sv.layoutSubtreeIfNeeded()
            sv.setPosition(sv.bounds.width - store.inspectorWidth - sv.dividerThickness, ofDividerAt: 1)
        } else if animate {
            inspectorItem.animator().isCollapsed = !want
        } else {
            inspectorItem.isCollapsed = !want
        }
        if !want, let r = window?.firstResponder, inspector.owns(r) { focusEditor() }
    }

    /// The toolbar's inspector toggle (after the inspector's tracking
    /// separator), there or not.
    private func setInspectorToggle(_ shown: Bool) {
        guard let toolbar = window?.toolbar else { return }
        let ids = toolbar.items.map(\.itemIdentifier)
        if shown, !ids.contains(.toggleInspector) {
            for id in [NSToolbarItem.Identifier.inspectorTrackingSeparator, .flexibleSpace, .toggleInspector] {
                toolbar.insertItem(withItemIdentifier: id, at: toolbar.items.count)
            }
        } else if !shown, let i = ids.firstIndex(of: .inspectorTrackingSeparator) {
            for j in (i..<ids.count).reversed() { toolbar.removeItem(at: j) }
        }
    }

    /// An agent at work while the inspector is hidden: a dot on its toggle.
    private func updateToggleBadge() {
        guard let toggle = window?.toolbar?.items.first(where: { $0.itemIdentifier == .toggleInspector }) else { return }
        let dot = store.snapshot.runningRuns > 0 && !inspectorWanted
        if (toggle.badge != nil) != dot { toggle.badge = dot ? ItemBadges.indicator : nil }
    }

    /// The toggle shows the running dot (scripts).
    var inspectorToggleBadged: Bool {
        window?.toolbar?.items.first { $0.itemIdentifier == .toggleInspector }?.badge != nil
    }

    /// The toolbar's toggle shows (scripts).
    var inspectorToggleShown: Bool {
        window?.toolbar?.items.contains { $0.itemIdentifier == .toggleInspector } ?? false
    }

    /// Show or hide the inspector, as its toolbar button does.
    func toggleInspector() {
        split.toggleInspector(nil)
    }

    // MARK: - Focus

    func focusEditor() {
        guard let window, content.hasNote else { return }
        window.makeFirstResponder(content.editor.textView)
    }

    /// After the window is on screen and its note is in.
    func focusEditorSoon() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.window?.firstResponder === self.window || self.window?.firstResponder == nil else { return }
                self.focusEditor()
            }
        }
    }

    func focusSidebar() {
        if sidebarItem.isCollapsed { setSidebarVisible(true, animated: true) }
        window?.makeFirstResponder(sidebar.outline)
    }

    /// What has the keyboard in this window, for the core.
    func focusArea(of responder: NSResponder?) -> FocusArea {
        if responder is EditorTextView { return .editor }
        if responder === sidebar.outline { return .sidebar }
        if let tv = responder as? NSTextView, tv.isFieldEditor, let field = tv.delegate as? NSView {
            if field.isDescendant(of: sidebar.view) { return .sidebar }
            if let bar = content.editor.scrollView.findBarView, field.isDescendant(of: bar) { return .findBar }
        }
        return .other
    }

    // MARK: - Rename (File ▸ Rename…)

    func beginRename() {
        guard let note = snapshot.note, let window else { return }
        window.makeKeyAndOrderFront(nil)
        rename?.close()
        let popover = RenamePopover(name: note.title) { [weak self] name in
            guard let self else { return }
            self.rename = nil
            if let name, name != note.title {
                self.store.flushEditors()
                self.store.send(.window(window: self.id, input: .renameNote(name: name)))
            }
            self.focusEditor()
            self.store.updateFocus()
        }
        rename = popover
        popover.show(in: content)
        store.updateFocus()
    }

    // MARK: - The sidebar's layout

    /// The core's sidebar: shown or hidden, and its width (another tab's
    /// drag; this window's own drag is already there).
    func applySidebarLayout(_ s: SidebarSnapshot) {
        if let (wanted, at) = pendingVisible {
            if wanted == s.visible || Date().timeIntervalSince(at) > 1 { pendingVisible = nil } else { return }
        }
        if sidebarItem.isCollapsed == s.visible {
            setSidebarVisible(s.visible, animated: window?.isKeyWindow == true && window?.isVisible == true)
        }
        if s.visible, window?.isKeyWindow != true, resizeTimer == nil,
           let first = split.splitView.arrangedSubviews.first, abs(first.frame.width - s.width) > 0.5 {
            split.splitView.setPosition(s.width, ofDividerAt: 0)
        }
    }

    private func setSidebarVisible(_ visible: Bool, animated: Bool) {
        if animated {
            sidebarItem.animator().isCollapsed = !visible
        } else {
            sidebarItem.isCollapsed = !visible
        }
    }

    /// The divider moved or the sidebar collapsed: the user's doing when it
    /// differs from the core (a drag, the toolbar's button).
    @objc func splitResized() {
        guard let window, window.isKeyWindow, !closingFromCore else { return }
        // The inspector shown or hidden by the user (its toolbar button,
        // View ▸ Show Inspector, a drag): for every window of the vault.
        if hasPanes, inspectorItem.isCollapsed == inspectorWanted {
            inspectorWanted = !inspectorItem.isCollapsed
            store.setInspectorShown(inspectorWanted)
            updateToggleBadge()
        }
        // Its width, for the windows (tabs) to come.
        if !inspectorItem.isCollapsed, let last = split.splitView.arrangedSubviews.last, !last.isHidden,
           last.frame.width >= inspectorItem.minimumThickness, last.frame.width <= inspectorItem.maximumThickness {
            store.inspectorWidth = last.frame.width
        }
        let visible = !sidebarItem.isCollapsed
        if visible != store.snapshot.sidebar.visible, pendingVisible?.0 != visible {
            pendingVisible = (visible, Date())
            store.send(.sidebar(input: .setVisible(visible: visible)))
        }
        guard visible, let first = split.splitView.arrangedSubviews.first else { return }
        let width = first.frame.width
        guard abs(width - store.snapshot.sidebar.width) > 0.5 else { return }
        // Saved once the drag is over.
        resizeTimer?.invalidate()
        resizeTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.resizeTimer = nil
                guard !self.sidebarItem.isCollapsed, let first = self.split.splitView.arrangedSubviews.first else { return }
                self.store.send(.sidebar(input: .resized(width: Double(first.frame.width))))
            }
        }
    }

    // MARK: - NSWindowDelegate

    public func windowDidBecomeKey(_ notification: Notification) {
        store.windowBecameKey(self)
    }

    /// The user moved or resized it: the frame the next launch opens with
    /// (not a scripted run's).
    public func windowDidMove(_ notification: Notification) { saveFrame() }
    public func windowDidEndLiveResize(_ notification: Notification) { saveFrame() }

    public func windowDidResize(_ notification: Notification) {
        if window?.inLiveResize == false { saveFrame() }
    }

    private func saveFrame() {
        guard let window, window.isKeyWindow, window.isVisible, !closingFromCore, store.launch.script == nil,
              !window.styleMask.contains(.fullScreen) else { return }
        window.saveFrame(usingName: Self.frameName)
    }

    public func windowDidResignKey(_ notification: Notification) {
        content.flush()
    }

    /// The close button or the tab's ×: the core closes it (and quits
    /// after the last one, once everything is saved).
    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        if closingFromCore { return true }
        store.flushEditors()
        store.send(.window(window: id, input: .closed))
        return false
    }

    /// The tab bar's + button.
    @objc public override func newWindowForTab(_ sender: Any?) {
        store.run("file.new-tab")
    }

    // MARK: - Toolbar

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .navigation, .flexibleSpace, .newNote, .quickOpen]
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.inspectorTrackingSeparator, .toggleInspector]
    }

    public func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch id {
        case .navigation:
            let images = [NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Back")!,
                          NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Forward")!]
            let group = NSToolbarItemGroup(itemIdentifier: id, images: images, selectionMode: .momentary,
                                           labels: ["Back", "Forward"], target: self, action: #selector(navigate(_:)))
            group.label = "Back/Forward"
            group.isNavigational = true
            group.controlRepresentation = .expanded
            for item in group.subitems { item.autovalidates = false }
            group.subitems.first?.toolTip = "Show the previous note"
            group.subitems.last?.toolTip = "Show the next note"
            group.subitems.first?.isEnabled = snapshot.canGoBack
            group.subitems.last?.isEnabled = snapshot.canGoForward
            navigation = group
            return group
        case .newNote:
            return button(id, "New Note", "square.and.pencil", #selector(newNote(_:)))
        case .quickOpen:
            return button(id, "Open Note", "magnifyingglass", #selector(quickOpen(_:)))
        default:
            return NSToolbarItem(itemIdentifier: id)
        }
    }

    private func button(_ id: NSToolbarItem.Identifier, _ label: String, _ symbol: String, _ action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = label
        item.toolTip = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.target = self
        item.action = action
        return item
    }

    @objc func navigate(_ sender: NSToolbarItemGroup) {
        store.flushEditors()
        store.send(.window(window: id, input: sender.selectedIndex == 0 ? .back : .forward))
    }

    @objc func newNote(_ sender: Any?) { store.run("file.new-note") }
    @objc func quickOpen(_ sender: Any?) { store.run("file.open-note") }
}

/// The window's split view: the inspector's toggle works (and its menu
/// item is enabled) only while the window has panes.
@MainActor
final class WindowSplitViewController: NSSplitViewController {
    var hasPanes: () -> Bool = { false }

    override func toggleInspector(_ sender: Any?) {
        guard hasPanes() else { return NSSound.beep() }
        super.toggleInspector(sender)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(toggleInspector(_:)), !hasPanes() {
            if let mi = item as? NSMenuItem { mi.title = "Show Inspector" }
            return false
        }
        return super.validateUserInterfaceItem(item)
    }
}

extension NSToolbarItem.Identifier {
    static let navigation = NSToolbarItem.Identifier("konijn.navigation")
    static let newNote = NSToolbarItem.Identifier("konijn.new-note")
    static let quickOpen = NSToolbarItem.Identifier("konijn.quick-open")
}
#endif
