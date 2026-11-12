import SwiftUI

/// Shared modal list used by the quick switcher, command palette and template picker.
struct PaletteList<Item: Identifiable>: View {
    var placeholder: String
    @Binding var query: String
    var items: [Item]
    var footer: String
    var onPick: (Item, NSEvent.ModifierFlags) -> Void
    var onSubmitEmpty: ((NSEvent.ModifierFlags) -> Void)? = nil
    var onClose: () -> Void
    @ViewBuilder var row: (Item, Bool) -> AnyView
    @State private var selected = 0
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            TextField(placeholder, text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .padding(14)
                .focused($focused)
                .onSubmit { submit() }
                .onKeyPress(.downArrow) { selected = min(items.count - 1, selected + 1); return .handled }
                .onKeyPress(.upArrow) { selected = max(0, selected - 1); return .handled }
                .onKeyPress(.escape) { onClose(); return .handled }
                .onKeyPress(.tab) { selected = min(items.count - 1, selected + 1); return .handled }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                            row(item, idx == selected)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 6).fill(idx == selected ? Color.accentColor.opacity(0.18) : .clear))
                                .contentShape(Rectangle())
                                .onTapGesture { onPick(item, NSEvent.modifierFlags) }
                                .id(idx)
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 380)
                .onChange(of: selected) { _, s in proxy.scrollTo(s) }
            }
            Divider()
            Text(footer).font(.caption).foregroundStyle(.secondary).padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 600)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.25), radius: 30, y: 10)
        .onAppear { focused = true; selected = 0 }
        .onChange(of: query) { _, _ in selected = 0 }
    }

    private func submit() {
        let mods = NSEvent.modifierFlags
        if mods.contains(.shift), let onSubmitEmpty { onSubmitEmpty(mods); return }
        if selected < items.count { onPick(items[selected], mods) } else { onSubmitEmpty?(mods) }
    }
}

struct SwitcherItem: Identifiable {
    let id = UUID()
    var match: NoteNameMatch
}

struct QuickSwitcher: View {
    @Environment(AppModel.self) private var app
    let workspace: Workspace
    let vault: Vault
    @State private var query = ""

    private var items: [SwitcherItem] {
        if query.isEmpty {
            let recent = workspace.recent.prefix(20).map { u in
                SwitcherItem(match: NoteNameMatch(title: u.deletingPathExtension().lastPathComponent, subtitle: (vault.relativePath(u) as NSString).deletingLastPathComponent, icon: Vault.symbol(for: u), insertion: "", url: u))
            }
            if !recent.isEmpty { return Array(recent) }
        }
        return vault.searchNoteNames(query, limit: 60).map { SwitcherItem(match: $0) }
    }

    var body: some View {
        PaletteList(placeholder: "Find or create a note…", query: $query, items: items,
                    footer: "↑↓ navigate   ↵ open   ⌘↵ open in new tab   ⇧↵ create   esc dismiss",
                    onPick: { item, mods in
                        close()
                        if let u = item.match.url { workspace.open(u, newTab: mods.contains(.command)) }
                    },
                    onSubmitEmpty: { mods in
                        let name = query.trimmingCharacters(in: .whitespaces)
                        close()
                        guard !name.isEmpty else { return }
                        if let u = vault.createNote(forLink: name, from: workspace.activeNoteURL) { workspace.open(u, newTab: mods.contains(.command)) }
                    },
                    onClose: close) { item, sel in
            AnyView(HStack(spacing: 8) {
                Image(systemName: item.match.icon).foregroundStyle(.secondary).frame(width: 16)
                Text(item.match.title).lineLimit(1)
                if let s = item.match.subtitle, !s.isEmpty {
                    Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
            })
        }
        .onAppear { query = app.quickSwitcherSeed; app.quickSwitcherSeed = "" }
    }

    private func close() { app.showQuickSwitcher = false; workspace.focusEditor() }
}

struct PaletteCommand: Identifiable {
    let id: String
    var title: String
    var shortcut: String
    var run: () -> Void
}

enum CommandCatalog {
    static func all(_ app: AppModel) -> [PaletteCommand] {
        let ws = app.workspace
        var c: [PaletteCommand] = [
            .init(id: "note.new", title: "Create new note", shortcut: "⌘N") { ws?.createNote() },
            .init(id: "note.new-tab", title: "Create new note in new tab", shortcut: "⇧⌘N") { ws?.createNote(newTab: true) },
            .init(id: "daily", title: "Daily notes: Open today's daily note", shortcut: "⌥⌘D") { ws?.openDailyNote() },
            .init(id: "switcher", title: "Quick switcher: Open quick switcher", shortcut: "⌘O") { app.showQuickSwitcher = true },
            .init(id: "search", title: "Search: Search in all files", shortcut: "⇧⌘F") { ws?.searchFor("") },
            .init(id: "graph", title: "Graph view: Open graph view", shortcut: "⇧⌘G") { ws?.openGraph() },
            .init(id: "graph.local", title: "Graph view: Open local graph", shortcut: "") { ws?.show(.localGraph) },
            .init(id: "outline", title: "Outline: Show outline", shortcut: "") { ws?.show(.outline) },
            .init(id: "backlinks", title: "Backlinks: Show backlinks", shortcut: "") { ws?.show(.backlinks) },
            .init(id: "outgoing", title: "Outgoing links: Show outgoing links", shortcut: "") { ws?.show(.outgoing) },
            .init(id: "tags", title: "Tags view: Show tags", shortcut: "") { ws?.show(.tags) },
            .init(id: "props", title: "Properties view: Show file properties", shortcut: "") { ws?.show(.properties) },
            .init(id: "props.all", title: "Properties view: Show all properties", shortcut: "") { ws?.show(.allProperties) },
            .init(id: "bookmarks", title: "Bookmarks: Show bookmarks", shortcut: "") { ws?.show(.bookmarks) },
            .init(id: "files", title: "Files: Show file explorer", shortcut: "") { ws?.show(.files) },
            .init(id: "recent", title: "Show recent files", shortcut: "") { ws?.show(.recent) },
            .init(id: "reading", title: "Toggle reading view", shortcut: "⌘E") { ws?.toggleReading() },
            .init(id: "source", title: "Toggle Live Preview/Source mode", shortcut: "⇧⌘E") { ws?.toggleSourceMode() },
            .init(id: "split", title: "Split right", shortcut: "⌘\\") { ws?.splitRight() },
            .init(id: "tab.new", title: "New tab", shortcut: "⌘T") { ws?.newTab() },
            .init(id: "tab.close", title: "Close current tab", shortcut: "⌘W") { ws?.closeActiveTab() },
            .init(id: "tab.reopen", title: "Reopen closed tab", shortcut: "⇧⌘T") { ws?.reopenClosedTab() },
            .init(id: "nav.back", title: "Navigate back", shortcut: "⌥⌘←") { ws?.goBack() },
            .init(id: "nav.fwd", title: "Navigate forward", shortcut: "⌥⌘→") { ws?.goForward() },
            .init(id: "sidebar.right", title: "Toggle right sidebar", shortcut: "") { ws?.rightVisible.toggle() },
            .init(id: "bookmark", title: "Bookmark current file", shortcut: "") { if let u = ws?.activeNoteURL { ws?.toggleBookmark(u) } },
            .init(id: "reveal", title: "Reveal current file in navigation", shortcut: "") { if let u = ws?.activeNoteURL { ws?.revealInExplorer = u; ws?.show(.files) } },
            .init(id: "template", title: "Templates: Insert template", shortcut: "") { app.showTemplatePicker = true },
            .init(id: "date", title: "Templates: Insert current date", shortcut: "") { app.editor?.insertDate(format: AppSettings.shared.templateDateFormat) },
            .init(id: "time", title: "Templates: Insert current time", shortcut: "") { app.editor?.insertDate(format: AppSettings.shared.templateTimeFormat) },
            .init(id: "bold", title: "Toggle bold", shortcut: "⌘B") { app.editor?.toggleWrap("**") },
            .init(id: "italic", title: "Toggle italics", shortcut: "⌘I") { app.editor?.toggleWrap("*") },
            .init(id: "strike", title: "Toggle strikethrough", shortcut: "⇧⌘X") { app.editor?.toggleWrap("~~") },
            .init(id: "highlight", title: "Toggle highlight", shortcut: "⇧⌘H") { app.editor?.toggleWrap("==") },
            .init(id: "code", title: "Toggle code", shortcut: "⇧⌘C") { app.editor?.toggleWrap("`") },
            .init(id: "math", title: "Toggle math", shortcut: "⇧⌘M") { app.editor?.toggleWrap("$") },
            .init(id: "comment", title: "Toggle comment", shortcut: "⌘/") { app.editor?.toggleComment() },
            .init(id: "link", title: "Insert Markdown link", shortcut: "⌘K") { app.editor?.insertMarkdownLink() },
            .init(id: "wikilink", title: "Insert internal link", shortcut: "⇧⌘L") { app.editor?.insertWikiLink() },
            .init(id: "bullet", title: "Toggle bullet list", shortcut: "⇧⌘8") { app.editor?.toggleList(.bullet) },
            .init(id: "numbered", title: "Toggle numbered list", shortcut: "⇧⌘7") { app.editor?.toggleList(.ordered) },
            .init(id: "checklist", title: "Toggle checklist status", shortcut: "⌘L") { app.editor?.toggleChecklist() },
            .init(id: "quote", title: "Toggle blockquote", shortcut: "⇧⌘'") { app.editor?.toggleQuote() },
            .init(id: "table", title: "Insert table", shortcut: "⌥⌘T") { app.editor?.insertTable() },
            .init(id: "callout", title: "Insert callout", shortcut: "⌥⌘C") { app.editor?.insertCallout() },
            .init(id: "codeblock", title: "Insert code block", shortcut: "⌥⌘K") { app.editor?.insertCodeBlock() },
            .init(id: "mathblock", title: "Insert math block", shortcut: "") { app.editor?.insertMathBlock() },
            .init(id: "hr", title: "Insert horizontal rule", shortcut: "") { app.editor?.insertHorizontalRule() },
            .init(id: "footnote", title: "Insert footnote", shortcut: "") { app.editor?.insertFootnote() },
            .init(id: "property", title: "Add file property", shortcut: "⌘;") { app.editor?.addProperty() },
            .init(id: "fold", title: "Toggle fold on the current line", shortcut: "⌥⌘[") { app.editor?.toggleFoldAtCursor() },
            .init(id: "fold.all", title: "Fold all headings and lists", shortcut: "⌃⌥⌘[") { app.editor?.setAllFolds(true) },
            .init(id: "unfold.all", title: "Unfold all headings and lists", shortcut: "⌃⌥⌘]") { app.editor?.setAllFolds(false) },
            .init(id: "line.up", title: "Move line up", shortcut: "⌃⌘↑") { app.editor?.moveLines(up: true) },
            .init(id: "line.down", title: "Move line down", shortcut: "⌃⌘↓") { app.editor?.moveLines(up: false) },
            .init(id: "line.dup", title: "Duplicate line", shortcut: "⇧⌘D") { app.editor?.duplicateLines() },
            .init(id: "line.del", title: "Delete paragraph", shortcut: "⇧⌘K") { app.editor?.deleteLines() },
            .init(id: "find", title: "Search current file", shortcut: "⌘F") { app.findInNote(.showFindInterface) },
            .init(id: "replace", title: "Search & replace in current file", shortcut: "⌥⌘F") { app.findInNote(.showReplaceInterface) },
            .init(id: "settings", title: "Open settings", shortcut: "⌘,") { NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) },
            .init(id: "vault.open", title: "Open another vault", shortcut: "⇧⌘O") { app.chooseVault() },
            .init(id: "table.row", title: "Table: Add row below", shortcut: "") { app.editor?.tableAddRow(above: false) },
            .init(id: "table.col", title: "Table: Add column right", shortcut: "") { app.editor?.tableAddColumn(left: false) },
            .init(id: "table.delrow", title: "Table: Delete row", shortcut: "") { app.editor?.tableDeleteRow() },
            .init(id: "table.delcol", title: "Table: Delete column", shortcut: "") { app.editor?.tableDeleteColumn() },
            .init(id: "table.format", title: "Table: Format table", shortcut: "") { app.editor?.formatTable() },
        ]
        for lvl in 1...6 {
            c.append(.init(id: "h\(lvl)", title: "Set heading \(lvl)", shortcut: "⌥⌘\(lvl)") { app.editor?.setHeading(lvl) })
        }
        for type in CalloutStyle.allTypes {
            c.append(.init(id: "callout.\(type)", title: "Insert callout: \(type.capitalized)", shortcut: "") { app.editor?.insertCallout(type) })
        }
        return c
    }
}

struct CommandPalette: View {
    @Environment(AppModel.self) private var app
    let workspace: Workspace
    @State private var query = ""
    @AppStorage("recentCommands") private var recentRaw = ""

    private var items: [PaletteCommand] {
        let all = CommandCatalog.all(app)
        let recent = recentRaw.split(separator: ",").map(String.init)
        if query.isEmpty {
            let r = recent.compactMap { id in all.first { $0.id == id } }
            return r + all.filter { c in !recent.contains(c.id) }
        }
        return all.compactMap { c in Fuzzy.score(query, c.title).map { ($0, c) } }.sorted { $0.0 > $1.0 }.map { $0.1 }
    }

    var body: some View {
        PaletteList(placeholder: "Select a command…", query: $query, items: items,
                    footer: "↑↓ navigate   ↵ use   esc dismiss",
                    onPick: { cmd, _ in
                        var recent = recentRaw.split(separator: ",").map(String.init).filter { $0 != cmd.id }
                        recent.insert(cmd.id, at: 0)
                        recentRaw = recent.prefix(8).joined(separator: ",")
                        app.showCommandPalette = false
                        workspace.focusEditor()
                        DispatchQueue.main.async { cmd.run() }
                    },
                    onClose: { app.showCommandPalette = false; workspace.focusEditor() }) { cmd, _ in
            AnyView(HStack {
                Text(cmd.title)
                Spacer()
                if !cmd.shortcut.isEmpty {
                    Text(cmd.shortcut).font(.system(size: 11, design: .rounded)).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.08)))
                }
            })
        }
    }
}

struct TemplateItem: Identifiable {
    var id: URL { url }
    var url: URL
}

struct TemplatePicker: View {
    @Environment(AppModel.self) private var app
    let workspace: Workspace
    let vault: Vault
    @State private var query = ""

    private var items: [TemplateItem] {
        let folder = vault.root.appendingPathComponent(AppSettings.shared.templatesFolder).standardizedFileURL.path
        return vault.noteURLs.filter { $0.path.hasPrefix(folder + "/") }
            .filter { query.isEmpty || Fuzzy.score(query, $0.lastPathComponent) != nil }
            .map { TemplateItem(url: $0) }
    }

    var body: some View {
        PaletteList(placeholder: items.isEmpty && query.isEmpty ? "No templates in “\(AppSettings.shared.templatesFolder)” folder" : "Choose a template…",
                    query: $query, items: items, footer: "Templates folder: \(AppSettings.shared.templatesFolder)",
                    onPick: { item, _ in
                        app.showTemplatePicker = false
                        workspace.focusEditor()
                        DispatchQueue.main.async { app.insertTemplate(item.url) }
                    },
                    onClose: { app.showTemplatePicker = false }) { item, _ in
            AnyView(Label(item.url.deletingPathExtension().lastPathComponent, systemImage: "doc.on.doc"))
        }
    }
}
