#if os(macOS)
// The window's inspector (its right sidebar): the panes agents write into
// `.konijn/panes` folders (konijn-app panes.rs), the window's agent runs
// and its References, one tab each, in the core's order
// (`WindowSnapshot.panes`: the runs, the vault's panes and the folders'
// the window's note is in, References last). The split view's inspector
// item holds it; the window shows it, and its toolbar toggle, only while it
// has panes.
//
// The tabs are a row of the system's accessory bar buttons (a symbol and
// the title, shortened; the whole title in its tooltip), scrolled sideways
// when they don't fit; a tab's context menu is its pane's. Under them the
// chosen pane: a header (the pane's symbol and title, a pin when pinned,
// its menu) over its composed document in the note's own editor
// (`EditorController(embedded:)`: Live Preview, the same type and
// colours). Embeds, the parts that come from notes, have a rule in the
// leading margin: hovering it names the note, a click opens it there
// (`konijn://open?path=&line=`); one that points nowhere reads "not
// found". Move Left / Move Right in its menu move a pane among the others
// (`PaneInput.move`).
//
// Agent runs are transient panes, first and read-only: no pin or menu;
// while one runs, a spinner and Cancel; its × stops it, or once it ended,
// dismisses it. A run started from the window shows the inspector with its
// tab chosen, and its document follows its end while it grows (unless
// scrolled up). Under a run's pane, a field answers it once it ended
// (`AgentInput.reply`): the agent's session goes on in the same tab.
//
// Editing (konijn-ffi `PaneInput`): a click on a checkbox goes at once as
// exact edits of the shown version; typing is handed over as the whole
// text 600 ms after it stops (and before anything that may show another
// note, on choosing another tab, and on quit). When the pane's version
// moves: the same text is only recorded; with nothing unsent the core's
// text replaces ours (an edit it turned down comes back that way); with
// something unsent ours goes over, with the version it comes from, and the
// core merges.

import AppKit
import KonijnRust
import KonijnCore
import KonijnEditor

@MainActor
final class PaneInspectorViewController: NSViewController {
    unowned let store: AppStore
    let windowID: UInt64
    let scroll = NSScrollView()
    let tabBar = PaneTabBar()
    let replyBar = ReplyBar()
    private let stack = NSStackView()
    private var scrollToBottom: NSLayoutConstraint!
    private var scrollToReply: NSLayoutConstraint!
    /// The sections, in order; only the chosen one shows.
    private(set) var sections: [PaneSection] = []
    /// The chosen tab's pane.
    private(set) var selectedID: UInt64?
    /// Where each tab was scrolled to, while it isn't shown.
    private var scrolledTo: [UInt64: CGFloat] = [:]
    /// The chosen run's document follows its end as it grows.
    private var followsEnd = true
    private var applied = false

    init(store: AppStore, window: UInt64) {
        self.store = store
        windowID = window
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero
        let document = InspectorDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scroll.documentView = document
        let clip = scroll.contentView
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(userScrolled(_:)), name: NSScrollView.didLiveScrollNotification, object: scroll)
        for v in [tabBar, scroll, replyBar] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        tabBar.onSelect = { [weak self] id in self?.select(id, byUser: true) }
        tabBar.menuFor = { [weak self] id in
            guard let s = self?.section(id) else { return nil }
            let menu = NSMenu()
            s.fillMenu(menu)
            return menu
        }
        replyBar.onSend = { [weak self] text in self?.reply(text) }
        replyBar.isHidden = true
        scrollToBottom = scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        scrollToReply = scroll.bottomAnchor.constraint(equalTo: replyBar.topAnchor)
        NSLayoutConstraint.activate([
            tabBar.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            tabBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollToBottom,
            replyBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            replyBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            replyBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -12),
        ])
        scroll.setAccessibilityLabel("Panes")
        view = root
    }

    /// The window's panes (`ids`, in order), from the vault's (`items`).
    func update(_ ids: [UInt64], items: [UInt64: PaneItem]) {
        _ = view
        let shown = ids.filter { items[$0] != nil }
        let before = sections.map(\.paneID)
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
            scrolledTo[s.paneID] = nil
        }
        sections = next
        for s in next { s.apply(items[s.paneID]!) }
        // A run just started from this window: its tab.
        let fresh = next.first { $0.item.transient && !before.contains($0.paneID) }
        if let fresh, applied, store.snapshot.activeWindow == windowID {
            select(fresh.paneID, byUser: false)
        } else if selectedID == nil || !next.contains(where: { $0.paneID == selectedID }) {
            // Gone: the tab in its place, else the first.
            let at = selectedID.flatMap { id in before.firstIndex(of: id) } ?? 0
            select(next.isEmpty ? nil : next[min(at, next.count - 1)].paneID, byUser: false)
        } else {
            showSelected()
        }
        applied = true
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

    var selected: PaneSection? { selectedID.flatMap(section) }

    /// Tab `id` chosen (by a click: `byUser`); the one before keeps where
    /// it was scrolled to and hands its typing over.
    func select(_ id: UInt64?, byUser: Bool) {
        _ = view
        if let old = selected, old.paneID != id {
            old.flush()
            if let r = view.window?.firstResponder as? NSView, r.isDescendant(of: old.view) { view.window?.makeFirstResponder(nil) }
            scrolledTo[old.paneID] = scroll.contentView.bounds.minY
        }
        let changed = id != selectedID
        selectedID = id
        showSelected()
        guard changed, let s = selected else { return }
        view.layoutSubtreeIfNeeded()
        if s.item.transient {
            followsEnd = true
            scrollToEnd()
        } else {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: scrolledTo[s.paneID] ?? 0))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        // A click: the keyboard to its text, or to the reply of a run that
        // can be answered.
        if byUser { view.window?.makeFirstResponder(s.item.canReply ? replyBar.field : s.editor.textView) }
    }

    /// Only the chosen tab's pane is in the inspector (the others wait out
    /// of it); the tabs and the reply field as they are now.
    private func showSelected() {
        let want = selected?.view
        if stack.arrangedSubviews.first !== want || stack.arrangedSubviews.count > 1 {
            for v in stack.arrangedSubviews {
                stack.removeArrangedSubview(v)
                v.removeFromSuperview()
            }
            if let s = selected {
                stack.addArrangedSubview(s.view)
                // Made again: taken out, it lost the constraint.
                s.widthConstraint = s.view.widthAnchor.constraint(equalTo: stack.widthAnchor)
                s.widthConstraint?.isActive = true
                s.refreshHeight()
            }
        }
        tabBar.show(sections.map { PaneTabBar.Tab(id: $0.paneID, title: $0.item.title, symbol: $0.item.icon, running: $0.item.running) }, selected: selectedID)
        let run = selected?.item.transient == true ? selected?.item : nil
        replyBar.isHidden = run == nil
        scrollToBottom.isActive = run == nil
        scrollToReply.isActive = run != nil
        if let run {
            let placeholder = run.running ? "The agent is working…" : run.canReply ? "Reply to the agent…" : "This run can’t be continued"
            replyBar.show(enabled: run.canReply, placeholder: placeholder)
        }
    }

    private func reply(_ text: String) {
        guard let run = selected?.item, run.canReply, let id = run.run else { return NSSound.beep() }
        store.flushEditors()
        store.send(.agent(input: .reply(run: id, text: text)))
        followsEnd = true
    }

    /// The chosen pane grew (its height settled): a run's follows its end.
    func sectionResized(_ s: PaneSection) {
        guard s.paneID == selectedID, s.item.transient, followsEnd else { return }
        scrollToEnd()
    }

    private func scrollToEnd() {
        guard let doc = scroll.documentView else { return }
        doc.layoutSubtreeIfNeeded()
        let y = max(0, doc.frame.height - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// Scrolled by hand: a run follows its end again once back at it.
    @objc private func userScrolled(_ n: Notification) {
        guard let doc = scroll.documentView else { return }
        let bottom = scroll.contentView.bounds.maxY
        followsEnd = doc.frame.height - bottom < 24
    }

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

    /// Whether `responder` is one of the panes' text views (or the reply).
    func owns(_ responder: NSResponder?) -> Bool {
        sections.contains { $0.editor.textView === responder }
            || (responder as? NSView)?.isDescendant(of: replyBar) == true
    }

    /// The pane shown before / after `id` in this window, among those that
    /// move (not runs' panes nor References).
    func neighbour(of id: UInt64, after: Bool) -> PaneSection? {
        guard let i = sections.firstIndex(where: { $0.paneID == id }) else { return nil }
        let j = after ? i + 1 : i - 1
        guard sections.indices.contains(j), !sections[j].item.transient, !sections[j].item.references else { return nil }
        return sections[j]
    }
}

/// The inspector's scrolled content, from the top.
@MainActor
final class InspectorDocumentView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - The tabs

/// The inspector's tabs: the system's accessory bar buttons in a row,
/// scrolled sideways when they don't fit, the chosen one on. A right click
/// gives the tab's pane menu.
@MainActor
final class PaneTabBar: NSView {
    struct Tab: Equatable {
        var id: UInt64
        var title: String
        var symbol: String?
        var running: Bool
    }

    static let height: CGFloat = 34
    /// The longest title a tab shows (the tooltip has it whole).
    static let titleLength = 18
    var onSelect: ((UInt64) -> Void)?
    var menuFor: ((UInt64) -> NSMenu?)?
    private let scroll = NSScrollView()
    private let row = NSStackView()
    private let separator = NSBox()
    private var buttons: [UInt64: TabButton] = [:]
    private(set) var tabs: [Tab] = []
    private(set) var selected: UInt64?

    override init(frame: NSRect) {
        super.init(frame: frame)
        row.orientation = .horizontal
        row.spacing = 2
        row.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(row)
        scroll.documentView = document
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.horizontalScrollElasticity = .allowed
        scroll.verticalScrollElasticity = .none
        scroll.translatesAutoresizingMaskIntoConstraints = false
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        addSubview(separator)
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: separator.topAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            document.bottomAnchor.constraint(equalTo: clip.bottomAnchor),
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.widthAnchor.constraint(greaterThanOrEqualTo: clip.widthAnchor),
            row.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            row.trailingAnchor.constraint(lessThanOrEqualTo: document.trailingAnchor),
            row.topAnchor.constraint(equalTo: document.topAnchor),
            row.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])
        let fit = document.trailingAnchor.constraint(equalTo: row.trailingAnchor)
        fit.priority = .defaultLow
        fit.isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel("Panes")
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ next: [Tab], selected id: UInt64?) {
        let reorder = next.map(\.id) != tabs.map(\.id)
        var keep: [UInt64: TabButton] = [:]
        for t in next {
            let b = buttons[t.id] ?? makeButton(t.id)
            b.set(t)
            b.state = t.id == id ? .on : .off
            keep[t.id] = b
        }
        for (id, b) in buttons where keep[id] == nil { b.removeFromSuperview() }
        buttons = keep
        if reorder {
            for v in row.arrangedSubviews { row.removeArrangedSubview(v) }
            for t in next { if let b = keep[t.id] { row.addArrangedSubview(b) } }
        }
        tabs = next
        let moved = selected != id
        selected = id
        if moved, let id, let b = buttons[id] {
            layoutSubtreeIfNeeded()
            b.scrollToVisible(b.bounds.insetBy(dx: -12, dy: 0))
        }
    }

    private func makeButton(_ id: UInt64) -> TabButton {
        let b = TabButton()
        b.paneID = id
        b.target = self
        b.action = #selector(clicked(_:))
        b.menuFor = { [weak self] in self?.menuFor?(id) }
        return b
    }

    @objc private func clicked(_ sender: TabButton) {
        // A click on the chosen tab leaves it on.
        sender.state = .on
        onSelect?(sender.paneID)
    }

    /// The tab of pane `id` (scripts).
    func button(_ id: UInt64) -> NSButton? { buttons[id] }
}

@MainActor
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// A tab: the pane's symbol and title, on while chosen.
@MainActor
final class TabButton: NSButton {
    var paneID: UInt64 = 0
    var menuFor: (() -> NSMenu?)?
    private var shown: PaneTabBar.Tab?

    init() {
        super.init(frame: .zero)
        bezelStyle = .accessoryBar
        setButtonType(.pushOnPushOff)
        controlSize = .small
        font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        imagePosition = .imageLeading
        imageHugsTitle = true
        lineBreakMode = .byTruncatingTail
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func set(_ t: PaneTabBar.Tab) {
        guard t != shown else { return }
        shown = t
        let short = t.title.count > PaneTabBar.titleLength ? String(t.title.prefix(PaneTabBar.titleLength - 1)).trimmingCharacters(in: .whitespaces) + "…" : t.title
        title = short
        let name = t.running ? "ellipsis.circle" : t.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil ? $0 : nil } ?? "doc.text"
        image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        symbolConfiguration = .init(pointSize: 11, weight: .regular)
        toolTip = t.running ? "\(t.title) — running" : t.title
        setAccessibilityLabel(t.running ? "\(t.title), running" : t.title)
    }

    override func menu(for event: NSEvent) -> NSMenu? { menuFor?() }
}

// MARK: - Answering a run

/// Under a run's pane: a field to answer it (Return sends, ⌥↩ a new line)
/// once it ended, and its send button.
@MainActor
final class ReplyBar: NSView, NSTextFieldDelegate {
    let field = NSTextField()
    let sendButton = NSButton()
    var onSend: ((String) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        let separator = NSBox()
        separator.boxType = .separator
        field.isBordered = true
        field.bezelStyle = .roundedBezel
        field.usesSingleLineMode = false
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.lineBreakMode = .byWordWrapping
        field.maximumNumberOfLines = 6
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.delegate = self
        field.setAccessibilityLabel("Reply to the agent")
        sendButton.image = NSImage(systemSymbolName: "arrow.up.circle.fill", accessibilityDescription: "Send")
        sendButton.isBordered = false
        sendButton.bezelStyle = .accessoryBarAction
        sendButton.imagePosition = .imageOnly
        sendButton.symbolConfiguration = .init(pointSize: 18, weight: .regular)
        sendButton.contentTintColor = .controlAccentColor
        sendButton.toolTip = "Send (Return)"
        sendButton.target = self
        sendButton.action = #selector(send)
        sendButton.setContentHuggingPriority(.required, for: .horizontal)
        for v in [separator, field, sendButton] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            separator.topAnchor.constraint(equalTo: topAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            field.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 10),
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: PaneHeaderView.inset - 4),
            field.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            sendButton.leadingAnchor.constraint(equalTo: field.trailingAnchor, constant: 6),
            sendButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(PaneHeaderView.inset - 6)),
            sendButton.bottomAnchor.constraint(equalTo: field.bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(enabled: Bool, placeholder: String) {
        if field.placeholderString != placeholder { field.placeholderString = placeholder }
        field.isEnabled = enabled
        sendButton.isEnabled = enabled
    }

    override func layout() {
        super.layout()
        let w = field.frame.width - 8
        if w > 0, abs(field.preferredMaxLayoutWidth - w) > 0.5 {
            field.preferredMaxLayoutWidth = w
            field.invalidateIntrinsicContentSize()
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        field.invalidateIntrinsicContentSize()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            if NSApp.currentEvent?.modifierFlags.contains(.option) == true {
                textView.insertNewlineIgnoringFieldEditor(nil)
            } else {
                send()
            }
            return true
        }
        return false
    }

    /// The field's text to the agent, and the field cleared.
    @objc func send() {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard field.isEnabled, !text.isEmpty else { return NSSound.beep() }
        field.stringValue = ""
        field.invalidateIntrinsicContentSize()
        onSend?(text)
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
        // One pane at a time, under the tabs: no rule above it.
        separator.isHidden = true
        header.translatesAutoresizingMaskIntoConstraints = false
        header.paneID = paneID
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
        showExpanded()
    }

    // MARK: - The core's pane

    func apply(_ p: PaneItem) {
        _ = view
        item = p
        header.show(title: p.title, symbol: p.icon, pinned: p.pinned, run: p.transient ? p.running : nil)
        editor.textView.setAccessibilityLabel(p.title)
        editor.url = URL(filePath: p.absPath)
        editor.readOnly = p.readOnly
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
        let shown = embeds.filter { !$0.missing && $0.sourcePath != nil && $0.range.length > 0 && NSMaxRange($0.range) <= length }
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

    /// Its height again (put back into the inspector).
    func refreshHeight() { scheduleHeight() }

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
        if abs(bodyHeight.constant - h) > 0.5 {
            bodyHeight.constant = h
            inspector?.sectionResized(self)
        }
        layoutMarks()
    }

    /// The document under the header (a tab shows its pane whole).
    private func showExpanded() {
        guard !expandedBottom.isActive else { return }
        collapsedBottom.isActive = false
        expandedBottom.isActive = true
        scheduleHeight()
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

    /// Pin, Open as Note, Move Left/Right, Close Pane.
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
        _ = add("Move Left", #selector(movePaneUp), enabled: inspector?.neighbour(of: paneID, after: false) != nil)
        _ = add("Move Right", #selector(movePaneDown), enabled: inspector?.neighbour(of: paneID, after: true) != nil)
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

/// A pane's header: its symbol, title and pin, the menu; a run's spinner,
/// Cancel and close buttons.
@MainActor
final class PaneHeaderView: NSView {
    static let inset: CGFloat = 16
    let icon = NSImageView()
    let title = NSTextField(labelWithString: "")
    let pin = NSImageView()
    let menuButton = NSButton()
    /// A run's pane: under way, its Cancel button; its close button.
    let spinner = NSProgressIndicator()
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    let closeButton = NSButton()
    var paneID: UInt64 = 0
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
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let stack = NSStackView(views: [icon, spinner, title, pin, spacer, cancelButton, menuButton, closeButton])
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
        setAccessibilityElement(false)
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
        title.setAccessibilityLabel(pinned ? "\(t), pinned" : running ? "\(t), running" : t)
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
