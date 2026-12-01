#if os(iOS)
// The bar under the notes (and under a note on iPhone, when the keyboard is
// down): the user's own actions (`ActionBar`, kept per device). It can hold
// Search and any command the palette has: the app's, the day's, the
// editor's (they act on the note that shows). A tap runs one; a long press
// offers Remove from Toolbar and Customize Toolbar…, which lists every
// command by category with a search, and the bar's to reorder and remove.

import SwiftUI
import KonijnCore
import KonijnRust

/// A command as the bar shows it.
struct BarAction: Identifiable, Equatable {
    var id: String
    var name: String
    var category: String
    var icon: String
    /// It can run now (else it shows dimmed and does nothing).
    var enabled: Bool
    /// It acts on the note's text: the keyboard comes up first.
    var inEditor: Bool
}

extension MobileStore {
    /// Everything the bar can hold, available now or not, in the palette's
    /// order: Search, then the commands.
    func barActions() -> [BarAction] {
        let note = self.note.noteID != nil
        let search = BarAction(id: "list.search", name: "Search", category: "List", icon: "magnifyingglass", enabled: true, inEditor: false)
        return [search] + commands.filter { $0.palette && !Self.lacks($0.id) }.map { c in
            let inEditor = c.context != nil && !c.id.hasPrefix("table.")
            return BarAction(id: c.id, name: c.name, category: c.category, icon: Self.barIcons[c.id] ?? "bolt",
                             enabled: inEditor ? note : c.enabled, inEditor: inEditor)
        }
    }

    /// Runs a bar action that isn't the screen's own (Search, a new note
    /// in a folder): one on the note's text with the keyboard up.
    func runBarAction(_ action: BarAction) {
        guard action.enabled else { return }
        if action.inEditor, commandsByID[action.id]?.owner == .core {
            note.editor.focus()
            DispatchQueue.main.async { self.run(action.id) }
        } else {
            run(action.id)
        }
    }

    /// The commands' symbols on the bar (the core's commands have none).
    static let barIcons: [String: String] = {
        var icons = [
            "app.settings": "gearshape",
            "file.new-note": "square.and.pencil", "file.new-folder": "folder.badge.plus",
            "file.open-note": "doc.text.magnifyingglass", "file.command-palette": "command",
            "file.open-folder": "folder", "file.save": "square.and.arrow.down", "file.rename": "pencil",
            "file.add-to-panes": "rectangle.stack.badge.plus", "file.move-to-trash": "trash",
            "file.find-in-notes": "magnifyingglass",
            "edit.find": "text.magnifyingglass", "edit.find-replace": "text.magnifyingglass",
            "edit.move-line-up": "arrow.up.to.line", "edit.move-line-down": "arrow.down.to.line",
            "edit.duplicate-line": "plus.square.on.square",
            "list.move-up": "arrow.up", "list.move-down": "arrow.down", "list.copy-link": "link.badge.plus",
            "list.fold": "rectangle.compress.vertical", "list.unfold": "rectangle.expand.vertical",
            "list.fold-all": "rectangle.compress.vertical", "list.unfold-all": "rectangle.expand.vertical",
            "list.focus": "scope", "list.unfocus": "arrow.uturn.backward",
            "list.previous-item": "arrow.up.circle", "list.next-item": "arrow.down.circle",
            "format.bold": "bold", "format.italic": "italic", "format.strikethrough": "strikethrough",
            "format.highlight": "highlighter", "format.code": "chevron.left.forwardslash.chevron.right",
            "format.link": "link", "format.toggle-task": "checklist", "format.list": "list.bullet",
            "format.insert-table": "tablecells", "format.body": "text.alignleft",
            "table.add-row": "rectangle.split.1x2", "table.delete-row": "minus.rectangle",
            "table.add-column": "rectangle.split.2x1", "table.delete-column": "minus.rectangle",
            "daily.today": "calendar.badge.clock", "daily.pick": "calendar",
            "daily.previous": "arrow.left.circle", "daily.next": "arrow.right.circle",
            "daily.new-block": "text.badge.plus", "daily.resume-block": "text.insert",
            "daily.extract-block": "arrow.up.doc", "daily.schedule-today": "calendar.badge.plus",
            "daily.push-day": "arrowshape.turn.up.right",
            "view.zoom-in": "plus.magnifyingglass", "view.zoom-out": "minus.magnifyingglass",
            "view.actual-size": "textformat.size",
            "go.back": "chevron.backward", "go.forward": "chevron.forward",
        ]
        for n in 1...6 { icons["format.heading-\(n)"] = "\(n).square" }
        return icons
    }()
}

/// A button of the bar: a tap runs it; a long press offers to take it off,
/// or to choose what's there (a bar button's menu, as iOS's own have).
struct BarButton: View {
    @Bindable var store: MobileStore
    let action: BarAction
    let run: () -> Void

    var body: some View {
        Menu {
            Button("Remove from Toolbar", systemImage: "minus.circle", role: .destructive) {
                withAnimation { store.bar.remove(action.id) }
            }
            Button("Customize Toolbar…", systemImage: "slider.horizontal.3") { store.sheet = .customizeBar }
        } label: {
            Label(action.name, systemImage: action.icon)
        } primaryAction: {
            if action.enabled { run() }
        }
        .foregroundStyle(action.enabled ? Color.primary : Color.secondary)
        .accessibilityHint(action.enabled ? "" : "Not available now")
    }
}

/// Customize Toolbar: the bar's actions to reorder and remove, and every
/// other command to add, by category, with a search. Changes show at once;
/// Reset brings back Today's Note, Search and New Note.
struct BarEditor: View {
    @Bindable var store: MobileStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let all = store.barActions()
        let shown = store.bar.shown(all, id: \.id)
        let others = store.bar.others(all, id: \.id).filter(matches)
        NavigationStack {
            List {
                if query.isEmpty {
                    Section {
                        ForEach(shown) { BarActionLabel(action: $0) }
                            .onMove { from, to in
                                var ids = shown.map(\.id)
                                ids.move(fromOffsets: from, toOffset: to)
                                store.bar.reorder(ids)
                            }
                            .onDelete { rows in
                                for i in rows { store.bar.remove(shown[i].id) }
                            }
                    } header: {
                        Text("In the Toolbar")
                    } footer: {
                        Text(shown.isEmpty ? "Nothing: add commands from below." : "A long press on a button in the toolbar removes it too.")
                    }
                }
                ForEach(Self.groups(others), id: \.0) { category, actions in
                    Section(category) {
                        // (Ids of their own: an action added moves to the
                        // section above as a new row, with its controls.)
                        ForEach(actions, id: \.addID) { action in
                            Button {
                                withAnimation { store.bar.add(action.id) }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "plus.circle.fill")
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, .green)
                                        .imageScale(.large)
                                    BarActionLabel(action: action)
                                }
                            }
                            .accessibilityLabel("Add \(action.name)")
                        }
                    }
                }
            }
            .overlay {
                if !query.isEmpty, others.isEmpty { ContentUnavailableView.search(text: query) }
            }
            .environment(\.editMode, .constant(.active))
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Commands")
            .navigationTitle("Customize Toolbar")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Reset") { withAnimation { store.bar = ActionBar() } }
                        .disabled(store.bar == ActionBar())
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                        .buttonStyle(.glassProminent)
                }
            }
        }
    }

    func matches(_ action: BarAction) -> Bool {
        query.isEmpty || action.name.localizedStandardContains(query) || action.category.localizedStandardContains(query)
    }

    /// The commands by category, in the order they first come.
    static func groups(_ actions: [BarAction]) -> [(String, [BarAction])] {
        var order: [String] = []
        var by: [String: [BarAction]] = [:]
        for a in actions {
            if by[a.category] == nil { order.append(a.category) }
            by[a.category, default: []].append(a)
        }
        return order.map { ($0, by[$0] ?? []) }
    }
}

extension BarAction {
    var addID: String { "add:" + id }
}

/// An action as the bar shows it: its symbol, and its name.
struct BarActionLabel: View {
    let action: BarAction

    var body: some View {
        Label {
            Text(action.name).foregroundStyle(Color.primary)
        } icon: {
            Image(systemName: action.icon)
        }
    }
}
#endif
