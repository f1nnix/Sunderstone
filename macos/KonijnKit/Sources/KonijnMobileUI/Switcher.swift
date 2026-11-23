#if os(iOS)
// Quick Open (⌘O), the Command Palette (⌘P) and Daily Note… on iOS: the
// core's switcher as a sheet with a search field, focused, and the list.
// The core filters and ranks (`SwitcherInput.query`), says which row is
// chosen, and acts on Return or a tap (`confirm`, `choose`); closing the
// sheet closes it (`close`). The palette offers what can run where the
// keyboard was when it opened.

import SwiftUI
import KonijnRust

struct SwitcherSheet: View {
    let store: MobileStore
    @State private var query = ""
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    var kind: SwitcherKind { store.snapshot.switcher?.kind ?? .notes }

    var body: some View {
        let s = store.snapshot.switcher
        let rows = store.switcherRows
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                        Button { choose(i) } label: {
                            SwitcherRowView(row: row, kind: kind, selected: s?.selected == UInt32(i))
                        }
                        .listRowBackground(s?.selected == UInt32(i) ? Color.accentColor.opacity(0.15) : nil)
                        .id(i)
                    }
                    if rows.isEmpty {
                        Text(s?.empty ?? (query.isEmpty ? "" : "No Matches")).foregroundStyle(.secondary)
                    }
                }
                .onChange(of: s?.selected) {
                    if let i = s?.selected { proxy.scrollTo(Int(i)) }
                }
            }
            .listStyle(.plain)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: s?.placeholder ?? "")
            .searchFocused($focused)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .onChange(of: query) { store.send(.switcher(input: .query(query: query))) }
            .onSubmit(of: .search) { confirm() }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() }
                }
            }
            .task {
                query = s?.query ?? ""
                // (Asked for at once, the focus is lost while the sheet comes up.)
                try? await Task.sleep(for: .milliseconds(150))
                focused = true
            }
        }
    }

    var title: String {
        switch kind {
        case .notes: "Open Note"
        case .commands: "Commands"
        case .days: "Daily Note"
        }
    }

    /// Notes and days show another note: the editor's text goes first.
    func prepare() {
        store.flush()
        store.expectNote()
    }

    func choose(_ i: Int) {
        prepare()
        store.send(.switcher(input: .choose(index: UInt32(i), newWindow: false)))
    }

    func confirm() {
        prepare()
        store.send(.switcher(input: .confirm(newWindow: false)))
    }
}

/// A row: the title, its folder or category quietly after it, a command's
/// shortcut at the end; the core's choice marked.
struct SwitcherRowView: View {
    let row: SwitcherRow
    let kind: SwitcherKind
    let selected: Bool

    var body: some View {
        HStack(spacing: 6) {
            if kind == .notes {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title).foregroundStyle(.primary)
                    if let folder = row.detail { Text(folder).font(.footnote).foregroundStyle(.secondary) }
                }
            } else {
                Text(row.title).foregroundStyle(.primary)
                if let sub = row.subtitle { Text(sub).foregroundStyle(.secondary) }
                Spacer(minLength: 8)
                // (Text presentation: a bare ↩ is drawn as an emoji.)
                if let detail = row.detail {
                    Text(detail.replacingOccurrences(of: "↩", with: "↩\u{FE0E}")).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            if kind == .notes { Spacer(minLength: 0) }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
#endif
