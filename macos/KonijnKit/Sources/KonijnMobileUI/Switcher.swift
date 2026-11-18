#if os(iOS)
// Quick Open (⌘O), the Command Palette (⌘P) and a plugin's list to choose
// from (`ui.pick`) on iOS: a sheet with a search field, focused, and the
// list; a tap or Return takes the top row. The rows are ranked as on the
// Mac (VaultIndex.search, rankCommands, fuzzyScore).

import SwiftUI
import KonijnCore
import KonijnPlugins

struct SwitcherSheet: View {
    let workspace: MobileWorkspace
    let kind: MobileWorkspace.Sheet
    /// The plugin's list as it was asked for (it stays while the sheet
    /// goes, after the answer).
    @State private var pick: PickRequest?
    @State private var query = ""
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    init(workspace: MobileWorkspace, kind: MobileWorkspace.Sheet) {
        self.workspace = workspace
        self.kind = kind
        _pick = State(initialValue: kind == .pick ? workspace.picking : nil)
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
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
                    case .palette, .customizeBar, .settings:
                        let commands = workspace.rankedCommands(query)
                        ForEach(commands) { c in
                            Button { workspace.run(c) } label: { CommandRow(command: c) }
                        }
                        if commands.isEmpty { Text("No Matches").foregroundStyle(.secondary) }
                    case .pick:
                        let rows = pickRows()
                        ForEach(rows, id: \.offset) { row in
                            Button { choose(row.offset) } label: {
                                PickRow(item: row.element, selected: row.offset == pick?.selected)
                            }
                            .id(row.offset)
                        }
                        if rows.isEmpty { Text("No Matches").foregroundStyle(.secondary) }
                    }
                }
                .onAppear {
                    guard let pick else { return }
                    workspace.picking?.shown = true
                    proxy.scrollTo(pick.selected, anchor: .center)
                }
            }
            .listStyle(.plain)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: prompt)
            .searchFocused($focused)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .onSubmit(of: .search) { runFirst() }
            .navigationTitle(title)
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
        case .palette, .customizeBar, .settings:
            if let c = workspace.rankedCommands(query).first { workspace.run(c) }
        case .pick:
            if let first = pickRows().first { choose(first.offset) }
        }
    }

    var title: String {
        switch kind {
        case .palette, .customizeBar, .settings: "Commands"
        case .quickOpen: "Open Note"
        case .pick: ""
        }
    }

    var prompt: String {
        switch kind {
        case .palette, .customizeBar, .settings: "Commands"
        case .quickOpen: "Notes"
        case .pick: pick?.placeholder ?? ""
        }
    }

    /// The plugin's rows in its order, or the matches best first.
    func pickRows() -> [EnumeratedSequence<[PluginPickItem]>.Element] {
        let rows = Array((pick?.items ?? []).enumerated())
        guard !query.isEmpty else { return rows }
        return rows.compactMap { row in fuzzyScore(query, row.element.title).map { (row, $0) } }
            .enumerated()
            .sorted { $0.element.1 != $1.element.1 ? $0.element.1 > $1.element.1 : $0.offset < $1.offset }
            .map(\.element.0)
    }

    func choose(_ index: Int) {
        workspace.answerPick(index)
        workspace.sheet = nil
    }
}

/// A row of a plugin's list: its title, its detail quietly on the right,
/// a checkmark on the one it pointed at.
struct PickRow: View {
    let item: PluginPickItem
    let selected: Bool

    var body: some View {
        HStack(spacing: 6) {
            Text(item.title).foregroundStyle(Color.primary)
            Spacer(minLength: 8)
            if !item.detail.isEmpty { Text(item.detail).foregroundStyle(.secondary) }
            if selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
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
            // (Text presentation: a bare ↩ is drawn as an emoji.)
            if let key = command.shortcut {
                Text(key.replacingOccurrences(of: "↩", with: "↩\u{FE0E}")).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(command.name), \(command.category)")
    }
}
#endif
