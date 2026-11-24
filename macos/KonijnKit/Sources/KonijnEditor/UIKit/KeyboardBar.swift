#if os(iOS)
// The bar over the keyboard: checklist, a text-style menu (bold … code,
// headings, list, table), a note link, outdent and indent, the Outline menu
// (move, fold, focus), undo (redo on a long press). On iPhone it's the keyboard's accessory bar; on iPad the
// same buttons go in the shortcuts bar, which also shows with a hardware
// keyboard. (Done, which hides the keyboard, is the app's: in the
// navigation bar while the note is being edited.)

import UIKit

extension MobileEditorController {
    /// The bar's groups, left to right.
    func barGroups() -> [[UIBarButtonItem]] {
        func button(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> UIBarButtonItem {
            let item = UIBarButtonItem(title: title, image: UIImage(systemName: symbol),
                                       primaryAction: UIAction(title: title) { _ in action() })
            item.accessibilityLabel = title
            return item
        }
        func command(_ id: String, _ symbol: String? = nil) -> UIAction {
            let c = EditorCommands.command(id)
            let a = UIAction(title: c?.name ?? id, image: symbol.map { UIImage(systemName: $0) } ?? nil) { [weak self] _ in self?.run(id) }
            if let key = shortcut(id) { a.subtitle = key }
            return a
        }
        let style = UIBarButtonItem(title: "Text Style", image: UIImage(systemName: "textformat"), menu: UIMenu(children: [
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
        ]))
        style.accessibilityLabel = "Text Style"
        let undo = UIBarButtonItem(title: "Undo", image: UIImage(systemName: "arrow.uturn.backward"),
                                   primaryAction: UIAction(title: "Undo") { [weak self] _ in self?.textView.undoManager?.undo() },
                                   menu: UIMenu(children: [UIAction(title: "Redo", image: UIImage(systemName: "arrow.uturn.forward")) { [weak self] _ in
                                       self?.textView.undoManager?.redo()
                                   }]))
        undo.accessibilityLabel = "Undo"
        undoItem = undo
        let outline = UIBarButtonItem(title: "Outline", image: UIImage(systemName: "list.bullet.indent"), menu: outlineMenu())
        outline.accessibilityLabel = "Outline"
        return [
            [
                button("Checklist", "checklist") { [weak self] in self?.run("format.toggle-task") },
                style,
                button("Link to Note", "link") { [weak self] in self?.insertNoteLink() },
            ],
            [
                button("Outdent", "decrease.indent") { [weak self] in self?.run("text.outdent") },
                button("Indent", "increase.indent") { [weak self] in self?.run("text.indent") },
                outline,
            ],
            [undo],
        ]
    }

    func installKeyboardBar() {
        let groups = barGroups()
        if traitCollection.userInterfaceIdiom == .pad {
            let assistant = textView.inputAssistantItem
            // Formatting on the left, indent and undo on the right (the bar
            // runs groups on one side together).
            assistant.leadingBarButtonGroups = groups.prefix(1).map { UIBarButtonItemGroup(barButtonItems: $0, representativeItem: nil) }
            assistant.trailingBarButtonGroups = groups.dropFirst().map { UIBarButtonItemGroup(barButtonItems: $0, representativeItem: nil) }
        } else {
            let bar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 400, height: 44))
            var items: [UIBarButtonItem] = []
            for (i, g) in groups.enumerated() {
                if i == groups.count - 1 { items.append(.flexibleSpace()) } else if i > 0 { items.append(.fixedSpace(0)) }
                items += g
            }
            bar.items = items
            bar.sizeToFit()
            textView.inputAccessoryView = bar
        }
        updateBar()
    }

    func updateBar() {
        undoItem?.isEnabled = textView.undoManager?.canUndo ?? false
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
#endif
