#if os(macOS)
// The inspector's Contents tab: the window's note's headings
// (`NoteContents`, from the editor's text as it is now, so it follows
// typing), each a row indented by its level under the shallowest one there
// is. A click takes the note to the heading (`EditorController.showHeading`:
// its block selected in block mode, else the caret at its end; at the top
// of the view). A note without headings says so.

import AppKit
import KonijnEditor

@MainActor
final class ContentsSection: NSViewController, InspectorPage {
    let tab = InspectorTab.contents
    let tabTitle = "Contents"
    let tabSymbol: String? = "list.bullet.indent"
    var widthConstraint: NSLayoutConstraint?
    var keyView: NSView? { nil }
    /// A heading's row was clicked: its line.
    var onChoose: ((Int) -> Void)?
    /// What the rows show.
    private(set) var headings: [NoteHeading] = []
    private let stack = NSStackView()
    private let empty = NSTextField(labelWithString: "No Headings")
    private var emptyRow: NSView?
    private var rows: [HeadingRow] = []

    static let indent: CGFloat = 14

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        // (Hidden views leave the stack: the rows or the empty note.)
        stack.detachesHiddenViews = true
        empty.font = .systemFont(ofSize: NSFont.systemFontSize)
        empty.textColor = .secondaryLabelColor
        let emptyRow = NSView()
        emptyRow.translatesAutoresizingMaskIntoConstraints = false
        empty.translatesAutoresizingMaskIntoConstraints = false
        emptyRow.addSubview(empty)
        stack.addArrangedSubview(emptyRow)
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            emptyRow.heightAnchor.constraint(equalToConstant: HeadingRow.height),
            emptyRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            empty.leadingAnchor.constraint(equalTo: emptyRow.leadingAnchor, constant: PaneHeaderView.inset),
            empty.centerYAnchor.constraint(equalTo: emptyRow.centerYAnchor),
        ])
        self.emptyRow = emptyRow
        root.setAccessibilityElement(true)
        root.setAccessibilityRole(.list)
        root.setAccessibilityLabel("Contents")
        view = root
        rebuild()
    }

    /// The note's headings now; the rows are made again only when they
    /// changed.
    func show(_ next: [NoteHeading]) {
        guard next != headings else { return }
        headings = next
        if isViewLoaded { rebuild() }
    }

    private func rebuild() {
        let top = headings.map(\.level).min() ?? 1
        while rows.count > headings.count { rows.removeLast().removeFromSuperview() }
        while rows.count < headings.count {
            let r = HeadingRow()
            r.onClick = { [weak self, weak r] in
                guard let self, let r else { return }
                self.onChoose?(r.line)
            }
            stack.addArrangedSubview(r)
            r.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            rows.append(r)
        }
        for (r, h) in zip(rows, headings) {
            r.set(h, depth: h.level - top)
        }
        emptyRow?.isHidden = !headings.isEmpty
    }

    /// The row titled `title` (scripts).
    func row(titled title: String) -> HeadingRow? { rows.first { $0.title == title } }

    func refreshHeight() {}

    func flush() {}

    func fillMenu(_ menu: NSMenu) {}
}

/// A heading in Contents: its title, indented by its depth; hovering
/// highlights it, a click chooses it.
@MainActor
final class HeadingRow: NSView {
    private(set) var line = 0
    private(set) var title = ""
    private(set) var depth = 0
    var onClick: (() -> Void)?
    private let label = NSTextField(labelWithString: "")
    private var leading: NSLayoutConstraint!
    private var tracking: NSTrackingArea?
    private var hovering = false {
        didSet { if hovering != oldValue { needsDisplay = true } }
    }

    static let height: CGFloat = 24

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)
        leading = label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: PaneHeaderView.inset)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            leading,
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -PaneHeaderView.inset),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    func set(_ h: NoteHeading, depth d: Int) {
        line = h.line
        title = h.title
        depth = d
        label.stringValue = h.title.isEmpty ? "Untitled" : h.title
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: d == 0 ? .medium : .regular)
        label.textColor = h.title.isEmpty ? .tertiaryLabelColor : d == 0 ? .labelColor : .secondaryLabelColor
        leading.constant = PaneHeaderView.inset + CGFloat(d) * ContentsSection.indent
        toolTip = h.title
        setAccessibilityLabel(h.title.isEmpty ? "Untitled heading" : h.title)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard hovering else { return }
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: PaneHeaderView.inset - 8, dy: 1), xRadius: 5, yRadius: 5).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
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
