#if os(macOS)
// The bar over the note, in the window's title strip (docs/spec-app.md
// §2.1). One note open: its name, centred over the card; a click on it
// renames the note. Two or more: a tab each, glass with the card's corners,
// from the card's left edge; a click shows that note at once (every tab keeps its own
// editor), × or a middle click closes it, a double click renames it. With
// the planner showing, the tabs stay and none is chosen.
//
// Everything is laid out by hand, by frame, so a switch is a few
// assignments: no Auto Layout pass, no animation to wait for.

import AppKit
import KonijnDesign
import KonijnEditor

@MainActor
final class NoteBar: NSView, NSTextFieldDelegate {
    /// The title strip's height (a compact toolbar's): everything in it is
    /// centred on the traffic lights' middle line.
    static let height: CGFloat = CardMetrics.titleStrip
    static let tabHeight: CGFloat = 28
    static let spacing: CGFloat = 6
    /// The card's inset from the bar's sides.
    static let margin: CGFloat = SurfaceView.margin

    enum Content: Equatable {
        case empty
        case title(String)
        case tabs([String], active: Int?)
    }

    var onSelect: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?
    /// The open note's new name (from the title or its tab).
    var onRename: ((String) -> Void)?
    /// Renaming ended (Return, Escape, a click elsewhere).
    var onRenameEnded: (() -> Void)?
    var menuForTab: ((Int) -> NSMenu?)?
    /// How far right of the window's left edge the traffic lights and the
    /// sidebar button reach (the bar keeps clear of them).
    var obstruction: (() -> CGFloat)?
    /// The tabs' corner radius: the card's under them.
    var tabRadius: CGFloat = 10 {
        didSet { for t in tabViews { t.glass.cornerRadius = tabRadius } }
    }

    /// The name, editable: the title, or over the chosen tab while it is
    /// renamed.
    let titleField = NSTextField()
    private(set) var tabViews: [NoteTabView] = []
    private(set) var content: Content = .empty
    /// The tab being renamed (its label hidden under the field).
    private var renaming: Int?

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        titleField.isBordered = false
        titleField.drawsBackground = false
        titleField.focusRingType = .none
        titleField.alignment = .center
        titleField.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        titleField.textColor = .labelColor
        titleField.lineBreakMode = .byTruncatingTail
        titleField.cell?.usesSingleLineMode = true
        titleField.cell?.wraps = false
        titleField.placeholderString = "Untitled"
        titleField.delegate = self
        titleField.isHidden = true
        titleField.setAccessibilityLabel("Title")
        addSubview(titleField)
        setAccessibilityElement(true)
        setAccessibilityLabel("Open Notes")
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: Content

    func show(_ new: Content) {
        guard new != content else { return }
        if renaming != nil || titleField.currentEditor() != nil { window?.makeFirstResponder(nil) }
        content = new
        if case .tabs = new { setAccessibilityRole(.tabGroup) } else { setAccessibilityRole(.group) }
        switch new {
        case .empty:
            titleField.isHidden = true
            setTabs([], active: nil)
        case let .title(name):
            setTabs([], active: nil)
            titleField.stringValue = name
            titleField.alignment = .center
            titleField.isEditable = true
            titleField.isHidden = false
        case let .tabs(names, active):
            titleField.isHidden = true
            setTabs(names, active: active)
        }
        needsLayout = true
    }

    /// The tabs, reusing the views there are (a switch only changes states).
    private func setTabs(_ names: [String], active: Int?) {
        while tabViews.count > names.count { tabViews.removeLast().removeFromSuperview() }
        while tabViews.count < names.count {
            let t = NoteTabView()
            t.bar = self
            t.glass.cornerRadius = tabRadius
            addSubview(t, positioned: .below, relativeTo: titleField)
            tabViews.append(t)
        }
        for (i, t) in tabViews.enumerated() {
            t.index = i
            t.title = names[i]
            t.isActive = i == active
        }
    }

    var names: [String] {
        switch content {
        case .empty: []
        case let .title(n): [n]
        case let .tabs(n, _): n
        }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let m = Self.margin
        // Clear of the traffic lights and the sidebar button when the
        // sidebar is closed (the bar then starts at the window's edge).
        let origin = convert(NSPoint.zero, to: nil).x
        let left = max(m, (obstruction?() ?? 0) - origin + m)
        let right = bounds.width - m
        let h = Self.tabHeight
        let y = ((Self.height - h) / 2).rounded()
        switch content {
        case .empty:
            break
        case .title:
            let text = titleField.currentEditor()?.string ?? titleField.stringValue
            let font = titleField.font ?? .systemFont(ofSize: NSFont.systemFontSize)
            let natural = ceil((text.isEmpty ? "Untitled" : text).size(withAttributes: [.font: font]).width) + 24
            let w = min(max(natural, 80), right - left)
            // Centred over the card, kept clear of what is on the left.
            var x = ((bounds.width - w) / 2).rounded()
            x = min(max(x, left), right - w)
            titleField.frame = fieldFrame(NSRect(x: x, y: y, width: w, height: h))
        case .tabs:
            let n = CGFloat(tabViews.count)
            let available = right - left
            let naturals = tabViews.map { min(max($0.naturalWidth, NoteTabView.minWidth), NoteTabView.maxWidth) }
            let total = naturals.reduce(0, +) + Self.spacing * (n - 1)
            let squeezed = total > available
            let even = max(((available - Self.spacing * (n - 1)) / n).rounded(.down), 36)
            var x = left
            for (i, t) in tabViews.enumerated() {
                let w = squeezed ? even : naturals[i]
                t.frame = NSRect(x: x, y: y, width: w, height: h)
                x += w + Self.spacing
            }
            if let i = renaming, tabViews.indices.contains(i) {
                titleField.frame = fieldFrame(tabViews[i].frame.insetBy(dx: NoteTabView.padding - 4, dy: 0))
            }
        }
    }

    /// A one-line field centred vertically in `r`.
    private func fieldFrame(_ r: NSRect) -> NSRect {
        let lineHeight = ceil(titleField.intrinsicContentSize.height)
        return NSRect(x: r.minX, y: (r.midY - lineHeight / 2).rounded(), width: r.width, height: lineHeight)
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        needsLayout = true
    }

    // MARK: Renaming

    /// Edit the open note's name (the title, or the chosen tab's).
    func beginRename(selectAll: Bool = true) {
        switch content {
        case .title:
            break
        case let .tabs(names, active?):
            renaming = active
            tabViews[active].label.isHidden = true
            titleField.stringValue = names[active]
            titleField.alignment = .left
            titleField.isEditable = true
            titleField.isHidden = false
            layout()
        default:
            return
        }
        window?.makeFirstResponder(titleField)
        guard let editor = titleField.currentEditor() else { return }
        if selectAll { editor.selectAll(nil) } else { editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0) }
    }

    var isRenaming: Bool { titleField.currentEditor() != nil }

    func controlTextDidChange(_ obj: Notification) {
        if case .title = content { needsLayout = true }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        let current = renaming.flatMap { names.indices.contains($0) ? names[$0] : nil } ?? names.first ?? ""
        let name = titleField.stringValue.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        endRenaming()
        if !name.isEmpty, name != current { onRename?(name) } else { titleField.stringValue = current }
        needsLayout = true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.moveDown(_:)):
            // Ends editing (and commits), then back to the note.
            onRenameEnded?()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            let current = renaming.flatMap { names.indices.contains($0) ? names[$0] : nil } ?? names.first ?? ""
            titleField.stringValue = current
            onRenameEnded?()
            return true
        default:
            return false
        }
    }

    /// The chosen tab shows its label again (the field goes back to being
    /// the title, or away).
    private func endRenaming() {
        guard let i = renaming else { return }
        renaming = nil
        if tabViews.indices.contains(i) { tabViews[i].label.isHidden = false }
        if case .tabs = content { titleField.isHidden = true }
        titleField.alignment = .center
    }

    // MARK: Mouse

    /// The bar's empty part is the title bar: it drags the window, and a
    /// double click zooms (or minimizes) it.
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { window?.titleBarDoubleClick() } else { window?.performDrag(with: event) }
    }

    fileprivate func tabMouseDown(_ tab: NoteTabView, _ event: NSEvent) {
        // (A click on the chosen tab goes back to its note, from the planner.)
        if event.clickCount == 2, tab.isActive { beginRename() } else { onSelect?(tab.index) }
    }

    fileprivate func tabClose(_ tab: NoteTabView) { onClose?(tab.index) }

    fileprivate func tabMenu(_ tab: NoteTabView) -> NSMenu? { menuForTab?(tab.index) }
}

/// A tab: glass with the card's corners, the note's name, × on hover.
@MainActor
final class NoteTabView: NSView {
    static let minWidth: CGFloat = 96
    static let maxWidth: CGFloat = 220
    /// Each side of the name (× sits in the left one).
    static let padding: CGFloat = 26

    weak var bar: NoteBar?
    var index = 0
    let glass = NSGlassEffectView()
    let label = NSTextField(labelWithString: "")
    let close = NSButton()
    private var hovering = false {
        didSet { if hovering != oldValue { updateClose() } }
    }

    var title = "" {
        didSet {
            guard title != oldValue else { return }
            label.stringValue = title
            setAccessibilityLabel(title)
            bar?.needsLayout = true
        }
    }

    var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            applyState()
        }
    }

    var naturalWidth: CGFloat { ceil(label.intrinsicContentSize.width) + Self.padding * 2 }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    init() {
        super.init(frame: .zero)
        glass.frame = bounds
        glass.autoresizingMask = [.width, .height]
        addSubview(glass)
        label.font = .systemFont(ofSize: NSFont.systemFontSize)
        label.lineBreakMode = .byTruncatingTail
        label.alignment = .center
        label.cell?.usesSingleLineMode = true
        addSubview(label)
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close Tab")?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        close.isBordered = false
        close.imagePosition = .imageOnly
        close.contentTintColor = .secondaryLabelColor
        close.target = self
        close.action = #selector(closeClicked)
        close.toolTip = "Close Tab"
        close.isHidden = true
        addSubview(close)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        applyState()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func applyState() {
        // The chosen tab is the clear glass, bright like the card under it;
        // the others are the frosted glass, their names quieter.
        glass.style = isActive ? .clear : .regular
        // In dark mode clear glass is as dark as the rest: a little light
        // marks the chosen one.
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        glass.tintColor = isActive && dark ? NSColor(white: 1, alpha: 0.16) : nil
        label.textColor = isActive ? .labelColor : .secondaryLabelColor
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: isActive ? .medium : .regular)
        setAccessibilityValue(isActive)
        updateClose()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyState()
    }

    private func updateClose() {
        close.isHidden = !hovering || bounds.width < 70
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let lineHeight = ceil(label.intrinsicContentSize.height)
        let inset = bounds.width < Self.padding * 2 + 20 ? 8 : Self.padding
        label.frame = NSRect(x: inset, y: ((h - lineHeight) / 2).rounded(), width: max(bounds.width - inset * 2, 0), height: lineHeight)
        close.frame = NSRect(x: 7, y: ((h - 16) / 2).rounded(), width: 16, height: 16)
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        needsLayout = true
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    // At once on the press, not the release.
    override func mouseDown(with event: NSEvent) { bar?.tabMouseDown(self, event) }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { bar?.tabClose(self) } else { super.otherMouseDown(with: event) }
    }

    override func menu(for event: NSEvent) -> NSMenu? { bar?.tabMenu(self) }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    @objc private func closeClicked() { bar?.tabClose(self) }

    override func accessibilityPerformPress() -> Bool {
        bar?.onSelect?(index)
        return true
    }
}
#endif
