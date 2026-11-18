#if os(iOS)
// Quick Open (⌘O) and the Command Palette (⌘P) on iOS: a sheet with a
// search field, focused, and the list; a tap or Return runs the top row.
// The rows are ranked as on the Mac (VaultIndex.search, rankCommands).

import SwiftUI
import KonijnCore

struct SwitcherSheet: View {
    let workspace: MobileWorkspace
    let kind: MobileWorkspace.Sheet
    @State private var query = ""
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                switch kind {
                case .quickOpen:
                    let notes = workspace.searchNotes(query)
                    ForEach(notes, id: \.url) { note in
                        Button {
                            workspace.sheet = nil
                            workspace.open(note.url)
                        } label: {
                            NoteRow(note: note)
                        }
                    }
                    if notes.isEmpty { Text(query.isEmpty ? "No Notes" : "No Matches").foregroundStyle(.secondary) }
                case .palette, .customizeBar:
                    let commands = workspace.rankedCommands(query)
                    ForEach(commands) { c in
                        Button { workspace.run(c) } label: { CommandRow(command: c) }
                    }
                    if commands.isEmpty { Text("No Matches").foregroundStyle(.secondary) }
                }
            }
            .listStyle(.plain)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: kind == .palette ? "Commands" : "Notes")
            .searchFocused($focused)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .onSubmit(of: .search) { runFirst() }
            .navigationTitle(kind == .palette ? "Commands" : "Open Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() }
                }
            }
            .task {
                // (Asked for at once, the focus is lost while the sheet comes up.)
                try? await Task.sleep(for: .milliseconds(150))
                focused = true
            }
        }
    }

    func runFirst() {
        switch kind {
        case .quickOpen:
            guard let note = workspace.searchNotes(query, limit: 1).first else { return }
            workspace.sheet = nil
            workspace.open(note.url)
        case .palette, .customizeBar:
            if let c = workspace.rankedCommands(query).first { workspace.run(c) }
        }
    }
}

/// A note in a search: its name, and its folder under it.
struct NoteRow: View {
    let note: NoteEntry

    var body: some View {
        let folder = (note.rel as NSString).deletingLastPathComponent
        VStack(alignment: .leading, spacing: 2) {
            Text(note.stem).foregroundStyle(.primary)
            if !folder.isEmpty { Text(folder).font(.footnote).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A command: its name, its group quietly after it, its shortcut at the end.
struct CommandRow: View {
    let command: MobileWorkspace.PaletteCommand

    var body: some View {
        HStack(spacing: 6) {
            Text(command.name).foregroundStyle(.primary)
            Text(command.category).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            if let key = command.shortcut { Text(key).foregroundStyle(.secondary).monospacedDigit() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(command.name), \(command.category)")
    }
}
#endif
