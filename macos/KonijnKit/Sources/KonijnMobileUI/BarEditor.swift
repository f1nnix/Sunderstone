#if os(iOS)
// Customize Toolbar: the bar under the notes, its actions to reorder and
// remove, and the others to add. Changes show at once; Reset brings back
// Search, the palette and New Note.

import SwiftUI
import KonijnCore

struct BarEditor: View {
    @Bindable var workspace: MobileWorkspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let all = workspace.barActions()
        let shown = workspace.bar.shown(all, id: \.id)
        let others = workspace.bar.others(all, id: \.id)
        NavigationStack {
            List {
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
                    if shown.isEmpty { Text("Nothing: add actions from below.") }
                }
                if !others.isEmpty {
                    Section("More Actions") {
                        // (Ids of their own: an action added moves to the
                        // section above as a new row, with its controls.)
                        ForEach(others, id: \.addID) { action in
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
            .environment(\.editMode, .constant(.active))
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
