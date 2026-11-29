#if os(macOS)
// The inspector's Properties tab: the window's note's front matter
// (`NoteProperties`, from the editor's text as it is now), which the note
// itself no longer shows. A row per property: its name, then its value — a
// checkbox for `true` / `false`, else text to edit in place (a list as
// "a, b"; Return or leaving the field sets it, Escape puts it back). A
// row's menu removes the property; Add Property names a new one. Every
// change is one undoable edit of the note (`EditorController.
// applyPropertyEdit`). The tab's menu has Show Front Matter in Note, for
// YAML the rows don't cover.

import AppKit
import KonijnEditor

@MainActor
final class PropertiesSection: NSViewController, InspectorPage, NSTextFieldDelegate {
    let tab = InspectorTab.properties
    let tabTitle = "Properties"
    let tabSymbol: String? = "list.bullet.rectangle"
    var widthConstraint: NSLayoutConstraint?
    var keyView: NSView? { nil }
    /// A property's field says `value` now.
    var onSet: ((NoteProperty, String) -> Void)?
    /// A new property named `name`.
    var onAdd: ((String) -> Void)?
    var onRemove: ((NoteProperty) -> Void)?
    /// Show Front Matter in Note: whether it is on, and flipping it.
    var frontmatterShown: (() -> Bool)?
    var onToggleFrontmatter: (() -> Void)?
    /// What the rows show.
    private(set) var properties: [NoteProperty] = []
    private let stack = NSStackView()
    private let empty = NSTextField(labelWithString: "No Properties")
    private var emptyRow: NSView?
    private var rows: [PropertyRow] = []
    private let addButton = NSButton()
    /// The name field of a property being added, while it shows.
    private var adding: NSTextField?
    private var addingRow: NSView?
    /// The note changed while a field was being edited: shown once it ends.
    private var pending: [NoteProperty]?
    /// The property whose value field takes the keyboard once it shows.
    private var focusOnShow: String?

    static let keyWidth: CGFloat = 96

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        empty.font = .systemFont(ofSize: NSFont.systemFontSize)
        empty.textColor = .secondaryLabelColor
        let emptyRow = Self.inset(empty)
        stack.addArrangedSubview(emptyRow)
        emptyRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        self.emptyRow = emptyRow
        addButton.title = "Add Property"
        addButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        addButton.imagePosition = .imageLeading
        addButton.bezelStyle = .accessoryBarAction
        addButton.controlSize = .small
        addButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        addButton.contentTintColor = .secondaryLabelColor
        addButton.target = self
        addButton.action = #selector(addProperty)
        let addRow = Self.inset(addButton, leading: PaneHeaderView.inset - 6)
        root.addSubview(stack)
        root.addSubview(addRow)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            addRow.topAnchor.constraint(equalTo: stack.bottomAnchor, constant: 4),
            addRow.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            addRow.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            addRow.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        root.setAccessibilityElement(true)
        root.setAccessibilityRole(.group)
        root.setAccessibilityLabel("Properties")
        view = root
        rebuild()
    }

    /// A view holding `v` at the text's inset, a row tall.
    static func inset(_ v: NSView, leading: CGFloat = PaneHeaderView.inset) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        v.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(v)
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: PropertyRow.height),
            v.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: leading),
            v.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor, constant: -PaneHeaderView.inset),
            v.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }

    /// The note's properties now. While a field is being edited, a change
    /// of which properties there are waits for it to end (the rows would
    /// move under it); new values show at once (not over what is typed).
    func show(_ next: [NoteProperty]) {
        if isEditing, next.map(\.key) != properties.map(\.key) {
            pending = next
            return
        }
        pending = nil
        guard next != properties else { return }
        properties = next
        if isViewLoaded { rebuild() }
    }

    /// A field of the tab has the keyboard.
    private var isEditing: Bool {
        guard isViewLoaded, let editor = view.window?.firstResponder as? NSTextView, editor.isFieldEditor,
              let field = editor.delegate as? NSView else { return false }
        return field.isDescendant(of: view)
    }

    private func rebuild() {
        while rows.count > properties.count { rows.removeLast().removeFromSuperview() }
        while rows.count < properties.count {
            let r = PropertyRow()
            r.field.delegate = self
            r.field.target = self
            r.field.action = #selector(fieldCommitted(_:))
            r.box.target = self
            r.box.action = #selector(boxClicked(_:))
            r.menuFor = { [weak self, weak r] in
                guard let self, let r else { return nil }
                return self.menu(for: r)
            }
            stack.insertArrangedSubview(r, at: rows.count + 1)
            r.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            rows.append(r)
        }
        for (r, p) in zip(rows, properties) { r.set(p) }
        emptyRow?.isHidden = !properties.isEmpty || adding != nil
        if let key = focusOnShow, let r = rows.first(where: { $0.property?.key == key }) {
            focusOnShow = nil
            if case .bool = r.property?.value {} else { view.window?.makeFirstResponder(r.field) }
        }
    }

    /// The row of property `key` (scripts).
    func row(_ key: String) -> PropertyRow? { rows.first { $0.property?.key == key } }

    // MARK: - Editing

    @objc private func fieldCommitted(_ sender: NSTextField) {
        guard let r = rows.first(where: { $0.field === sender }), let p = r.property else { return }
        onSet?(p, sender.stringValue)
    }

    @objc private func boxClicked(_ sender: NSButton) {
        guard let r = rows.first(where: { $0.box === sender }), let p = r.property else { return }
        onSet?(p, sender.state == .on ? "true" : "false")
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            // Return: set, and done (leaving the field sets it).
            view.window?.makeFirstResponder(nil)
            return true
        }
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        // Escape: as it was, and the keyboard back to the note.
        if control === adding {
            endAdding()
        } else if let r = rows.first(where: { $0.field === control }), let p = r.property {
            r.field.stringValue = p.shown
        }
        view.window?.makeFirstResponder(nil)
        return true
    }

    func controlTextDidEndEditing(_ n: Notification) {
        if let field = n.object as? NSTextField, field === adding {
            let name = field.stringValue
            endAdding()
            if !name.trimmingCharacters(in: .whitespaces).isEmpty {
                focusOnShow = name.trimmingCharacters(in: .whitespaces)
                onAdd?(name)
            }
        }
        // What came meanwhile, now.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let p = self.pending else { return }
                self.show(p)
            }
        }
    }

    @objc func addProperty() {
        guard adding == nil else { return }
        let field = NSTextField(string: "")
        field.placeholderString = "Name"
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .default
        field.delegate = self
        field.setAccessibilityLabel("New property’s name")
        let row = Self.inset(field)
        field.widthAnchor.constraint(equalToConstant: 160).isActive = true
        stack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        adding = field
        addingRow = row
        emptyRow?.isHidden = true
        view.window?.makeFirstResponder(field)
    }

    private func endAdding() {
        addingRow?.removeFromSuperview()
        adding = nil
        addingRow = nil
        emptyRow?.isHidden = !properties.isEmpty
    }

    // MARK: - Menus

    func menu(for r: PropertyRow) -> NSMenu? {
        guard let p = r.property else { return nil }
        let menu = NSMenu()
        let remove = NSMenuItem(title: "Remove Property", action: #selector(removeItem(_:)), keyEquivalent: "")
        remove.target = self
        remove.representedObject = p.key
        menu.addItem(remove)
        return menu
    }

    @objc private func removeItem(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String, let p = properties.first(where: { $0.key == key }) else { return }
        // A field being edited lets go first (its row may be the one going).
        if isEditing { view.window?.makeFirstResponder(nil) }
        onRemove?(p)
    }

    func refreshHeight() {}

    func flush() {}

    /// The tab's menu: Show Front Matter in Note.
    func fillMenu(_ menu: NSMenu) {
        let item = NSMenuItem(title: "Show Front Matter in Note", action: #selector(toggleFrontmatter), keyEquivalent: "")
        item.target = self
        item.state = frontmatterShown?() == true ? .on : .off
        menu.addItem(item)
    }

    @objc func toggleFrontmatter() { onToggleFrontmatter?() }
}

/// A property: its name, then a checkbox or a field for its value; a right
/// click gives its menu.
@MainActor
final class PropertyRow: NSView {
    let key = NSTextField(labelWithString: "")
    let field = NSTextField(string: "")
    let box = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private(set) var property: NoteProperty?
    var menuFor: (() -> NSMenu?)?

    static let height: CGFloat = 26

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        key.font = .systemFont(ofSize: NSFont.systemFontSize)
        key.textColor = .secondaryLabelColor
        key.lineBreakMode = .byTruncatingTail
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.isBordered = false
        field.drawsBackground = false
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.cell?.sendsActionOnEndEditing = true
        field.placeholderString = "Empty"
        for v in [key, field, box] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        let valueX = PaneHeaderView.inset + PropertiesSection.keyWidth + 8
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            key.leadingAnchor.constraint(equalTo: leadingAnchor, constant: PaneHeaderView.inset),
            key.widthAnchor.constraint(equalToConstant: PropertiesSection.keyWidth),
            key.centerYAnchor.constraint(equalTo: centerYAnchor),
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: valueX - 2),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PaneHeaderView.inset),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
            box.leadingAnchor.constraint(equalTo: leadingAnchor, constant: valueX),
            box.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func set(_ p: NoteProperty) {
        property = p
        key.stringValue = p.key
        key.toolTip = p.key
        if case let .bool(on) = p.value {
            box.isHidden = false
            field.isHidden = true
            box.state = on ? .on : .off
            box.setAccessibilityLabel(p.key)
        } else {
            box.isHidden = true
            field.isHidden = false
            // (Not over what is being typed.)
            if field.currentEditor() == nil { field.stringValue = p.shown }
            field.toolTip = p.shown.isEmpty ? nil : p.shown
            field.setAccessibilityLabel(p.key)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? { menuFor?() }
}
#endif
