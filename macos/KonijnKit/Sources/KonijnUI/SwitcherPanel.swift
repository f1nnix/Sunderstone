#if os(macOS)
// Quick Open (⌘O), the Command Palette (⌘P) and Daily Note…: the core's
// switcher, as an "Open Quickly" panel — a floating rounded panel over the
// top of the window with a large search field and a list of two-line rows
// (a symbol, the title, its folder or category under it, a command's
// shortcut at the trailing edge). The core filters and ranks; the panel
// sends what is typed, ↑ ↓ (the core decides where the selection goes),
// Return (⌘↩: in a new tab), a click and Escape, and shows its rows. A
// click outside closes it, as Spotlight's does.
//
// New Skill… is the same panel as a prompt (`SwitcherSnapshot.prompt`, the
// palette's kind): sparkles instead of the magnifying glass, the core's one
// row saying what Return makes and where. (Ask Agent… is a draft run in the
// inspector, its composer under it: PaneInspector, RunPane.)
//
// Search Notes (⌘O by name, ⇧⌘F in the text) has a row under the field, as
// Finder's search does: Titles | Full Text (Tab), and All Notes | the
// folder (⇧Tab) when there is one to limit it to. What matched is bold; a
// full-text row shows the line that has the words, its folder at the end.

import AppKit
import KonijnRust

@MainActor
final class SwitcherPanel: NSPanel, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    unowned let store: AppStore
    let field = NSSearchField()
    let table = NSTableView()
    let scroll = NSScrollView()
    let emptyLabel = NSTextField(labelWithString: "")
    /// Search Notes: Titles | Full Text, and All Notes | the folder.
    let mode = NSSegmentedControl(labels: ["Titles", "Full Text"], trackingMode: .selectOne, target: nil, action: nil)
    let place = NSSegmentedControl(labels: ["All Notes", ""], trackingMode: .selectOne, target: nil, action: nil)
    private let options = NSStackView()
    private var ruleUnderField: NSLayoutConstraint!
    private var ruleUnderOptions: NSLayoutConstraint!
    private let rule = NSBox()
    private(set) var rows: [SwitcherRow] = []
    private(set) var kind: SwitcherKind?
    /// New Skill…: the query is a name, not a search.
    private(set) var prompt = false
    private var searchImage: NSImage?
    private var listHeight: NSLayoutConstraint!
    private var width: NSLayoutConstraint!
    private var dismissing = false

    static let maxWidth: CGFloat = 640
    static let rowHeight: CGFloat = 40
    static let maxRows = 9

    init(store: AppStore) {
        self.store = store
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.maxWidth, height: 60),
                   styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = false
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = true
        becomesKeyOnlyIfNeeded = false
        animationBehavior = .utilityWindow
        delegate = self
        setAccessibilitySubrole(.dialog)

        let background = NSVisualEffectView()
        background.material = .menu
        background.state = .active
        background.blendingMode = .behindWindow
        contentView = background

        field.controlSize = .extraLarge
        field.font = .systemFont(ofSize: 20)
        field.delegate = self
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.focusRingType = .none
        (field.cell as? NSSearchFieldCell)?.maximumRecents = 0
        field.translatesAutoresizingMaskIntoConstraints = false

        rule.boxType = .separator
        rule.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: .init("row"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .inset
        table.rowSizeStyle = .custom
        table.rowHeight = Self.rowHeight
        table.backgroundColor = .clear
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        table.refusesFirstResponder = true
        table.setAccessibilityLabel("Results")
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        for (c, tip) in [(mode, "Tab"), (place, "⇧Tab")] {
            c.controlSize = .small
            c.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            c.target = self
            c.toolTip = tip
            c.setContentHuggingPriority(.required, for: .horizontal)
        }
        mode.action = #selector(modeChanged)
        place.action = #selector(placeChanged)
        mode.setAccessibilityLabel("Search in")
        place.setAccessibilityLabel("Where")
        let gap = NSView()
        gap.setContentHuggingPriority(.defaultLow, for: .horizontal)
        options.orientation = .horizontal
        options.setViews([mode, gap, place], in: .leading)
        options.translatesAutoresizingMaskIntoConstraints = false
        options.isHidden = true

        background.addSubview(field)
        background.addSubview(options)
        background.addSubview(rule)
        background.addSubview(scroll)
        background.addSubview(emptyLabel)
        listHeight = scroll.heightAnchor.constraint(equalToConstant: 0)
        width = background.widthAnchor.constraint(equalToConstant: Self.maxWidth)
        ruleUnderField = rule.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 14)
        ruleUnderOptions = rule.topAnchor.constraint(equalTo: options.bottomAnchor, constant: 10)
        NSLayoutConstraint.activate([
            field.topAnchor.constraint(equalTo: background.topAnchor, constant: 14),
            field.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 14),
            field.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -14),
            options.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 10),
            options.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 14),
            options.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -14),
            ruleUnderField,
            rule.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: rule.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            listHeight,
            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            width,
        ])
    }

    override var canBecomeKey: Bool { true }

    // MARK: - From the core

    func update(_ s: SwitcherSnapshot, rows: [SwitcherRow], parent: NSWindow?) {
        let opened = kind == nil || kind != s.kind || prompt != s.prompt
        kind = s.kind
        if prompt != s.prompt || opened {
            prompt = s.prompt
            showPromptSymbol(s.prompt)
        }
        showOptions(s)
        field.placeholderString = s.kind == .notes && s.fullText ? "Search in Notes" : s.placeholder
        field.setAccessibilityLabel(field.placeholderString)
        if opened || (field.currentEditor() == nil && field.stringValue != s.query) {
            field.stringValue = s.query
        }
        self.rows = rows
        table.reloadData()
        // The list as tall as its rows, up to `maxRows`; nothing under the
        // field when nothing matches (as Spotlight), a line for the core's
        // empty text ("No Notes").
        let shown = s.empty != nil ? 1 : min(rows.count, Self.maxRows)
        if s.empty != nil {
            listHeight.constant = Self.rowHeight + 16
        } else if shown > 0 {
            // The inset list's own margin above the first row, and as much
            // under the last one shown.
            listHeight.constant = table.rect(ofRow: shown - 1).maxY + table.rect(ofRow: 0).minY
        } else {
            listHeight.constant = 0
        }
        rule.isHidden = shown == 0
        scroll.isHidden = shown == 0
        emptyLabel.stringValue = s.empty ?? ""
        emptyLabel.isHidden = s.empty == nil
        if let sel = s.selected.map(Int.init), sel < rows.count {
            table.selectRowIndexes(IndexSet(integer: sel), byExtendingSelection: false)
            table.scrollRowToVisible(sel)
        } else {
            table.deselectAll(nil)
        }
        if !isVisible, let parent {
            present(over: parent)
        } else if let parent {
            place(over: parent)
        }
    }

    /// Search Notes' row: the mode, and the folder it can be limited to.
    private func showOptions(_ s: SwitcherSnapshot) {
        let shown = s.kind == .notes && !s.prompt
        options.isHidden = !shown
        ruleUnderOptions.isActive = shown
        ruleUnderField.isActive = !shown
        guard shown else { return }
        mode.selectedSegment = s.fullText ? 1 : 0
        if let scope = s.scope {
            place.isHidden = false
            let name = (scope as NSString).lastPathComponent
            place.setLabel(name, forSegment: 1)
            place.setToolTip("Only the notes in “\(scope)” (⇧Tab)", forSegment: 1)
            place.setWidth(0, forSegment: 1)
            place.selectedSegment = s.inFolder ? 1 : 0
        } else {
            place.isHidden = true
        }
    }

    @objc private func modeChanged() {
        store.send(.switcher(input: .fullText(on: mode.selectedSegment == 1)))
        makeFirstResponder(field)
    }

    @objc private func placeChanged() {
        store.send(.switcher(input: .inFolder(on: place.selectedSegment == 1)))
        makeFirstResponder(field)
    }

    /// Tab: Titles ↔ Full Text; ⇧Tab: All Notes ↔ the folder.
    private func toggleOption(folder: Bool) {
        guard kind == .notes, !prompt, let s = store.snapshot.switcher else { return }
        if folder {
            if s.scope != nil { store.send(.switcher(input: .inFolder(on: !s.inFolder))) }
        } else {
            store.send(.switcher(input: .fullText(on: !s.fullText)))
        }
    }

    /// The field's magnifying glass, or sparkles for a prompt.
    private func showPromptSymbol(_ on: Bool) {
        guard let button = (field.cell as? NSSearchFieldCell)?.searchButtonCell else { return }
        if searchImage == nil { searchImage = button.image }
        button.image = on ? NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Ask Agent") : searchImage
        field.needsDisplay = true
    }

    /// What is chosen goes to an agent or a script, or opens a note: the
    /// editors' text goes over first.
    private func flushIfNeeded(_ row: Int?) {
        let agent = row.flatMap { rows.indices.contains($0) ? rows[$0].id.hasPrefix("agent.") || rows[$0].id.hasPrefix("script.") : nil } ?? false
        if kind == .notes || kind == .days || prompt || agent { store.flushEditors() }
    }

    private func present(over parent: NSWindow) {
        dismissing = false
        place(over: parent)
        parent.addChildWindow(self, ordered: .above)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        store.updateFocus()
    }

    /// Centred over the window, a little below its toolbar, and on its
    /// screen.
    private func place(over parent: NSWindow) {
        let p = parent.frame
        width.constant = min(Self.maxWidth, max(360, p.width - 48))
        contentView?.layoutSubtreeIfNeeded()
        let size = contentView?.fittingSize ?? frame.size
        let toolbar = p.height - parent.contentLayoutRect.height
        let below = min(max(p.height / 8, 24), 96)
        var r = NSRect(x: (p.midX - size.width / 2).rounded(), y: p.maxY - toolbar - below - size.height,
                       width: size.width, height: size.height)
        if let visible = (parent.screen ?? NSScreen.main)?.visibleFrame {
            r.origin.x = min(max(r.minX, visible.minX + 8), visible.maxX - r.width - 8)
            r.origin.y = min(max(r.minY, visible.minY + 8), visible.maxY - r.height - 8)
        }
        setFrame(r, display: true)
    }

    /// The core closed it.
    func dismiss() {
        dismissing = true
        parent?.removeChildWindow(self)
        orderOut(nil)
    }

    // MARK: - Input

    func controlTextDidChange(_ obj: Notification) {
        store.send(.switcher(input: .query(query: field.stringValue)))
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)):
            store.send(.switcher(input: .move(delta: -1)))
        case #selector(NSResponder.moveDown(_:)):
            store.send(.switcher(input: .move(delta: 1)))
        case #selector(NSResponder.insertNewline(_:)):
            confirm(newWindow: NSApp.currentEvent?.modifierFlags.contains(.command) == true)
        case #selector(NSResponder.cancelOperation(_:)):
            requestClose()
        case #selector(NSResponder.insertTab(_:)):
            toggleOption(folder: false)
        case #selector(NSResponder.insertBacktab(_:)):
            toggleOption(folder: true)
        default:
            return false
        }
        return true
    }

    /// ⌘↩ (no key binding of the text system's): open in a new tab.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function]) == .command {
            confirm(newWindow: true)
            return
        }
        super.sendEvent(event)
    }

    private func confirm(newWindow: Bool) {
        flushIfNeeded(table.selectedRow >= 0 ? table.selectedRow : nil)
        store.send(.switcher(input: .confirm(newWindow: newWindow)))
    }

    @objc func clicked() {
        let row = table.clickedRow
        guard row >= 0 else { return }
        flushIfNeeded(row)
        let newWindow = NSApp.currentEvent?.modifierFlags.contains(.command) == true
        store.send(.switcher(input: .choose(index: UInt32(row), newWindow: newWindow)))
    }

    func requestClose() {
        guard !dismissing else { return }
        store.send(.switcher(input: .close))
    }

    /// A click elsewhere closes it, as Spotlight does.
    func windowDidResignKey(_ notification: Notification) {
        if isVisible, !dismissing { requestClose() }
    }

    override func cancelOperation(_ sender: Any?) { requestClose() }

    // MARK: - Rows

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        SwitcherRowView()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("switcher")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? SwitcherCell ?? SwitcherCell(id)
        cell.show(rows[row], kind: kind ?? .notes, prompt: prompt)
        return cell
    }
}

/// The keyboard stays in the search field, and the selection is drawn as
/// the list's own (the accent colour), as in Spotlight.
final class SwitcherRowView: NSTableRowView {
    override var isEmphasized: Bool {
        get { true }
        set {}
    }
}

/// A row: the kind's symbol, the title over its quiet line (a note's
/// folder, a command's category, a day's notes), a command's shortcut at the
/// trailing edge.
@MainActor
final class SwitcherCell: NSTableCellView {
    let symbol = NSImageView()
    let title = NSTextField(labelWithString: "")
    let secondary = NSTextField(labelWithString: "")
    let shortcut = NSTextField(labelWithString: "")

    init(_ id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        textField = title
        imageView = symbol
        symbol.symbolConfiguration = .init(pointSize: 16, weight: .regular)
        title.font = .systemFont(ofSize: NSFont.systemFontSize)
        title.lineBreakMode = .byTruncatingTail
        secondary.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        secondary.lineBreakMode = .byTruncatingHead
        shortcut.font = .systemFont(ofSize: NSFont.systemFontSize)
        shortcut.alignment = .right
        for f in [title, secondary] {
            f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            f.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }
        shortcut.setContentCompressionResistancePriority(.required, for: .horizontal)
        shortcut.setContentHuggingPriority(.required, for: .horizontal)
        let lines = NSStackView(views: [title, secondary])
        lines.orientation = .vertical
        lines.alignment = .leading
        lines.spacing = 1
        for v in [symbol, lines, shortcut] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            symbol.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            symbol.centerYAnchor.constraint(equalTo: centerYAnchor),
            symbol.widthAnchor.constraint(equalToConstant: 22),
            lines.leadingAnchor.constraint(equalTo: symbol.trailingAnchor, constant: 10),
            lines.centerYAnchor.constraint(equalTo: centerYAnchor),
            lines.trailingAnchor.constraint(lessThanOrEqualTo: shortcut.leadingAnchor, constant: -12),
            shortcut.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            shortcut.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// A command's symbol, by its category (the menu it lives in).
    static let categorySymbols: [String: String] = [
        "App": "app", "File": "doc", "Edit": "pencil", "Format": "textformat", "Table": "tablecells",
        "View": "eye", "Go": "arrow.forward.circle", "Window": "macwindow", "Help": "questionmark.circle",
        "Daily Notes": "calendar", "Agents": "sparkles", "Scripts": "terminal",
    ]

    func show(_ r: SwitcherRow, kind: SwitcherKind, prompt: Bool) {
        let line: String?
        let trailing: String?
        let name: String
        switch kind {
        case .commands where prompt:
            // The core's one row: the prompt, and where the run starts.
            name = "sparkles"
            line = [r.subtitle, r.detail.map { "in \($0)" }].compactMap { $0 }.joined(separator: " ")
            trailing = "↩"
        case .notes where r.subtitle != nil:
            // Full text: the line with the words, the folder at the end.
            name = "text.magnifyingglass"
            line = r.subtitle
            trailing = r.detail.map { ($0 as NSString).lastPathComponent }
        case .notes:
            name = "doc.text"
            line = r.detail.map { $0.split(separator: "/").joined(separator: " › ") }
            trailing = nil
        case .commands:
            name = r.subtitle.flatMap { Self.categorySymbols[$0] } ?? "command"
            line = r.subtitle
            trailing = r.detail
        case .days:
            name = "calendar"
            line = r.detail
            trailing = nil
        }
        symbol.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        row = r
        lineText = line ?? ""
        lineMarks = kind == .notes && r.subtitle != nil ? r.subtitleMarks : []
        title.stringValue = r.title
        secondary.stringValue = line ?? ""
        secondary.isHidden = line?.isEmpty ?? true
        // A note's folder gives way to its line.
        let folderAtEnd = kind == .notes
        shortcut.setContentCompressionResistancePriority(folderAtEnd ? .defaultLow - 1 : .required, for: .horizontal)
        shortcut.lineBreakMode = folderAtEnd ? .byTruncatingHead : .byClipping
        shortcut.stringValue = trailing ?? ""
        shortcut.isHidden = trailing == nil
        setAccessibilityLabel([r.title, line, trailing].compactMap { $0 }.joined(separator: ", "))
        applyStyle()
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyStyle() }
    }

    private var row: SwitcherRow?
    private var lineText = ""
    private var lineMarks: [TextMark] = []

    /// White on the selection, quiet colours elsewhere; what matched bold.
    private func applyStyle() {
        let selected = backgroundStyle == .emphasized
        let main: NSColor = selected ? .alternateSelectedControlTextColor : .labelColor
        let quiet: NSColor = selected ? .alternateSelectedControlTextColor.withAlphaComponent(0.8) : .secondaryLabelColor
        title.textColor = main
        secondary.textColor = quiet
        shortcut.textColor = quiet
        if let r = row, !r.titleMarks.isEmpty {
            title.attributedStringValue = Self.marked(r.title, r.titleMarks, font: title.font!, color: main)
        }
        if !lineMarks.isEmpty {
            secondary.attributedStringValue = Self.marked(lineText, lineMarks, font: secondary.font!, color: quiet, markColor: main)
        }
        symbol.contentTintColor = selected ? .alternateSelectedControlTextColor : .secondaryLabelColor
    }

    /// `text` with the runs `marks` (UTF-16) in bold.
    static func marked(_ text: String, _ marks: [TextMark], font: NSFont, color: NSColor, markColor: NSColor? = nil) -> NSAttributedString {
        let s = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        let bold = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        let length = (text as NSString).length
        for m in marks where Int(m.start) + Int(m.length) <= length {
            s.addAttributes([.font: bold, .foregroundColor: markColor ?? color], range: NSRange(location: Int(m.start), length: Int(m.length)))
        }
        if let p = NSMutableParagraphStyle.default.mutableCopy() as? NSMutableParagraphStyle {
            p.lineBreakMode = .byTruncatingTail
            s.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: length))
        }
        return s
    }
}
#endif
