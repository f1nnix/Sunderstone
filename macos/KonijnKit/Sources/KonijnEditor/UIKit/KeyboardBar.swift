#if os(iOS)
// The bar over the keyboard: checklist, a text-style menu (bold … code,
// headings, list, table), a note link, outdent and indent, the List menu
// (move, fold, focus), undo (redo on a long press). On iPhone it's the
// keyboard's accessory bar, a row that scrolls sideways when its buttons
// don't fit (a narrow phone, larger text), undo at its end; on iPad the same
// buttons go in the shortcuts bar, which also shows with a hardware
// keyboard. (Done, which hides the keyboard, is the app's: in the
// navigation bar while the note is being edited.)

import UIKit

extension MobileEditorController {
    /// A button of the bar: what it does on a tap, and the menu it shows (on
    /// a tap when it has no action, else on a long press).
    struct BarButton {
        var title: String
        var symbol: String
        var action: (() -> Void)?
        var menu: UIMenu?
    }

    /// The bar's groups, left to right (the last: undo).
    func barGroups() -> [[BarButton]] {
        func command(_ id: String, _ symbol: String? = nil) -> UIAction {
            let c = EditorCommands.command(id)
            let a = UIAction(title: c?.name ?? id, image: symbol.map { UIImage(systemName: $0) } ?? nil) { [weak self] _ in self?.run(id) }
            if let key = shortcut(id) { a.subtitle = key }
            return a
        }
        let style = UIMenu(children: [
            UIMenu(options: .displayInline, children: [
                command("format.bold", "bold"), command("format.italic", "italic"),
                command("format.strikethrough", "strikethrough"), command("format.highlight", "highlighter"),
                command("format.code", "chevron.left.forwardslash.chevron.right"), command("format.link", "link"),
            ]),
            UIMenu(options: .displayInline, children: [
                command("format.heading-1"), command("format.heading-2"), command("format.heading-3"), command("format.body"),
            ]),
            UIMenu(options: .displayInline, children: [
                command("format.list", "list.bullet"), command("format.insert-table", "tablecells"),
            ]),
        ])
        let redo = UIMenu(children: [UIAction(title: "Redo", image: UIImage(systemName: "arrow.uturn.forward")) { [weak self] _ in
            self?.textView.undoManager?.redo()
        }])
        return [
            [
                BarButton(title: "Checklist", symbol: "checklist", action: { [weak self] in self?.run("format.toggle-task") }),
                BarButton(title: "Text Style", symbol: "textformat", menu: style),
                BarButton(title: "Link to Note", symbol: "link", action: { [weak self] in self?.insertNoteLink() }),
            ],
            [
                BarButton(title: "Outdent", symbol: "decrease.indent", action: { [weak self] in self?.run("text.outdent") }),
                BarButton(title: "Indent", symbol: "increase.indent", action: { [weak self] in self?.run("text.indent") }),
                BarButton(title: "List", symbol: "list.bullet.indent", menu: outlineMenu()),
            ],
            [BarButton(title: "Undo", symbol: "arrow.uturn.backward", action: { [weak self] in self?.textView.undoManager?.undo() }, menu: redo)],
        ]
    }

    func installKeyboardBar() {
        let groups = barGroups()
        if traitCollection.userInterfaceIdiom == .pad {
            let items = groups.map { $0.map(Self.barItem) }
            undoItem = items.last?.first
            let assistant = textView.inputAssistantItem
            // Formatting on the left, indent and undo on the right (the bar
            // runs groups on one side together).
            assistant.leadingBarButtonGroups = items.prefix(1).map { UIBarButtonItemGroup(barButtonItems: $0, representativeItem: nil) }
            assistant.trailingBarButtonGroups = items.dropFirst().map { UIBarButtonItemGroup(barButtonItems: $0, representativeItem: nil) }
        } else {
            let bar = KeyboardBarView(groups: groups.map { $0.map(Self.barButton) })
            undoButton = bar.last
            textView.inputAccessoryView = bar
        }
        updateBar()
    }

    static func barItem(_ b: BarButton) -> UIBarButtonItem {
        let item: UIBarButtonItem
        if let action = b.action {
            item = UIBarButtonItem(title: b.title, image: UIImage(systemName: b.symbol), primaryAction: UIAction(title: b.title) { _ in action() }, menu: b.menu)
        } else {
            item = UIBarButtonItem(title: b.title, image: UIImage(systemName: b.symbol), menu: b.menu)
        }
        item.accessibilityLabel = b.title
        return item
    }

    static func barButton(_ b: BarButton) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: b.symbol)
        config.preferredSymbolConfigurationForImage = .init(textStyle: .body, scale: .large)
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
        config.baseForegroundColor = .label
        let button = UIButton(configuration: config)
        if let action = b.action { button.addAction(UIAction { _ in action() }, for: .primaryActionTriggered) }
        button.menu = b.menu
        button.showsMenuAsPrimaryAction = b.action == nil && b.menu != nil
        button.accessibilityLabel = b.title
        button.largeContentTitle = b.title
        button.showsLargeContentViewer = true
        return button
    }

    func updateBar() {
        let can = textView.undoManager?.canUndo ?? false
        undoItem?.isEnabled = can
        undoButton?.isEnabled = can
    }

    /// `[[` (with `]]` when pairs close, or around the selection), as one
    /// undoable edit, and the note list opens.
    func insertNoteLink() {
        let m = model
        let sel = m.selection.range
        let inner = m.slice(sel)
        let close = settings.autoPair || !inner.isEmpty ? "]]" : ""
        let after = inner.isEmpty ? Selection.caret(sel.lowerBound + 2) : Selection(sel.lowerBound + 2, sel.lowerBound + 2 + inner.utf16.count)
        perform(.edit([TextEdit(sel, "[[" + inner + close)], selection: after, kind: .other))
        completion.update(open: true)
    }
}
/// The iPhone's bar: the system's bar behind a row of the buttons, its
/// groups apart, that scrolls sideways when they don't fit; when they do,
/// the last group (undo) sits at the far end, as a toolbar puts it.
final class KeyboardBarView: UIToolbar {
    private let scroll = UIScrollView()
    private let row = UIStackView()
    /// The last group's last button (undo).
    private(set) var last: UIButton?

    init(groups: [[UIButton]]) {
        super.init(frame: CGRect(x: 0, y: 0, width: 400, height: 44))
        autoresizingMask = .flexibleWidth
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 0
        row.translatesAutoresizingMaskIntoConstraints = false
        for (i, g) in groups.enumerated() {
            if i == groups.count - 1 {
                // Takes what is left over, so the last group ends the row.
                let spring = UIView()
                spring.setContentHuggingPriority(.init(1), for: .horizontal)
                spring.setContentCompressionResistancePriority(.init(1), for: .horizontal)
                row.addArrangedSubview(spring)
                spring.widthAnchor.constraint(greaterThanOrEqualToConstant: 12).isActive = true
            } else if i > 0 {
                let gap = UIView()
                gap.widthAnchor.constraint(equalToConstant: 12).isActive = true
                row.addArrangedSubview(gap)
            }
            row.addArrangedSubview(Self.capsule(g))
        }
        last = groups.last?.last
        addSubview(scroll)
        scroll.addSubview(row)
        let content = scroll.contentLayoutGuide, frame = scroll.frameLayoutGuide
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 6),
            row.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -6),
            row.topAnchor.constraint(equalTo: content.topAnchor),
            row.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            row.heightAnchor.constraint(equalTo: frame.heightAnchor),
            // At least as wide as the bar: the spring then pushes undo right.
            row.widthAnchor.constraint(greaterThanOrEqualTo: frame.widthAnchor, constant: -12),
        ])
        let fit = row.widthAnchor.constraint(equalTo: frame.widthAnchor, constant: -12)
        fit.priority = .defaultLow
        fit.isActive = true
        accessibilityLabel = "Formatting"
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// A group's buttons on a glass capsule, as a toolbar groups them.
    static func capsule(_ buttons: [UIButton]) -> UIView {
        let group = UIStackView(arrangedSubviews: buttons)
        group.axis = .horizontal
        group.spacing = 0
        group.translatesAutoresizingMaskIntoConstraints = false
        for b in buttons {
            b.setContentHuggingPriority(.required, for: .horizontal)
            b.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let glass = UIVisualEffectView(effect: UIGlassEffect())
        glass.cornerConfiguration = .capsule()
        glass.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(group)
        NSLayoutConstraint.activate([
            group.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: 4),
            group.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -4),
            group.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            group.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
            glass.heightAnchor.constraint(equalToConstant: 44),
        ])
        glass.setContentHuggingPriority(.required, for: .horizontal)
        glass.setContentCompressionResistancePriority(.required, for: .horizontal)
        return glass
    }

    /// Whether the row is wider than the bar (scripts).
    var scrolls: Bool {
        layoutIfNeeded()
        return scroll.contentSize.width > scroll.bounds.width + 0.5
    }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: 44) }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Over the toolbar's own (empty) content, which would take the touches.
        bringSubviewToFront(scroll)
    }
}
#endif
