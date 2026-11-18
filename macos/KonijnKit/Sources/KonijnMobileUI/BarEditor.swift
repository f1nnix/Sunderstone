#if os(iOS)
// Customize Toolbar: the bar under the notes, its actions to reorder and
// remove, and every other command to add (the palette's: the app's, the
// plugins', the editor's), by category, with a search. Changes show at
// once; Reset brings back Search, the palette and New Note.

import SwiftUI
import KonijnCore

struct BarEditor: View {
    @Bindable var workspace: MobileWorkspace
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let all = workspace.barActions()
        let shown = workspace.bar.shown(all, id: \.id)
        let others = workspace.bar.others(all, id: \.id).filter(matches)
        NavigationStack {
            List {
                if query.isEmpty {
                    Section {
                        ForEach(shown) { BarActionLabel(action: $0) }
                            .onMove { from, to in
                                var ids = shown.map(\.id)
                                ids.move(fromOffsets: from, toOffset: to)
                                workspace.bar.reorder(ids)
                            }
                            .onDelete { rows in
                                for i in rows { workspace.bar.remove(shown[i].id) }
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
                                withAnimation { workspace.bar.add(action.id) }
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
                    Button("Reset") { withAnimation { workspace.bar = ActionBar() } }
                        .disabled(workspace.bar == ActionBar())
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                        .buttonStyle(.glassProminent)
                }
            }
        }
    }

    func matches(_ action: MobileWorkspace.PaletteCommand) -> Bool {
        query.isEmpty || fuzzyScore(query, action.name) != nil || fuzzyScore(query, action.title) != nil
    }

    /// The commands by category, in the order they first come.
    static func groups(_ actions: [MobileWorkspace.PaletteCommand]) -> [(String, [MobileWorkspace.PaletteCommand])] {
        var order: [String] = []
        var by: [String: [MobileWorkspace.PaletteCommand]] = [:]
        for a in actions {
            if by[a.category] == nil { order.append(a.category) }
            by[a.category, default: []].append(a)
        }
        return order.map { ($0, by[$0] ?? []) }
    }
}

extension MobileWorkspace.PaletteCommand {
    var addID: String { "add:" + id }
}

/// An action as the bar shows it: its symbol, and its name.
struct BarActionLabel: View {
    let action: MobileWorkspace.PaletteCommand

    var body: some View {
        Label {
            Text(action.name).foregroundStyle(Color.primary)
        } icon: {
            Image(systemName: action.icon ?? "bolt")
        }
    }
}
#endif
