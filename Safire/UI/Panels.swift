import SwiftUI

// MARK: - Search

struct SearchPanel: View {
    @Bindable var workspace: Workspace
    let vault: Vault
    @State private var matchCase = false
    @State private var sort: SearchSort = .nameAsc
    @State private var collapsed = false
    @State private var results: [SearchResult] = []
    @State private var explain = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search…", text: $workspace.searchQuery)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .onSubmit(runSearch)
                if !workspace.searchQuery.isEmpty {
                    Button { workspace.searchQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
                Button { matchCase.toggle() } label: { Text("Aa").font(.system(size: 11, weight: matchCase ? .bold : .regular)) }
                    .buttonStyle(.plain).foregroundStyle(matchCase ? Color.accentColor : .secondary).help("Match case")
            }
            .padding(7)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
            .padding(.horizontal, 10)
            .padding(.top, 8)

            HStack(spacing: 10) {
                Text(workspace.searchQuery.isEmpty ? "" : "\(results.count) result\(results.count == 1 ? "" : "s")")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Picker("Sort", selection: $sort) { ForEach(SearchSort.allCases) { Text($0.title).tag($0) } }.pickerStyle(.inline)
                } label: { Image(systemName: "arrow.up.arrow.down") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                Button { collapsed.toggle() } label: { Image(systemName: collapsed ? "list.bullet" : "list.bullet.indent") }
                    .buttonStyle(.plain).help("Collapse results")
                Button { explain.toggle() } label: { Image(systemName: "questionmark.circle") }
                    .buttonStyle(.plain).help("Search syntax")
                Button { workspace.bookmarkSearch(workspace.searchQuery) } label: { Image(systemName: "bookmark") }
                    .buttonStyle(.plain).help("Bookmark this search")
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            if explain {
                Text("""
                Operators: file: path: content: tag: line:( ) block:( ) section:( ) task: task-todo: task-done: match-case: ignore-case:
                Properties: [prop] [prop:value]  ·  "exact phrase"  ·  OR  ·  -exclude  ·  (group)  ·  /regex/
                """)
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 12).padding(.bottom, 6)
            }
            Divider()
            if workspace.searchQuery.isEmpty {
                EmptyPanel(text: "Type to search notes.\nTry tag:#project or line:(todo urgent)")
            } else if results.isEmpty {
                EmptyPanel(text: "No matches found.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(results) { r in
                            SearchResultRow(result: r, collapsed: collapsed, workspace: workspace)
                        }
                    }
                    .padding(10)
                }
            }
        }
        .onChange(of: workspace.searchQuery) { _, _ in runSearchDebounced() }
        .onChange(of: matchCase) { _, _ in runSearch() }
        .onChange(of: sort) { _, _ in runSearch() }
        .onChange(of: vault.revision) { _, _ in runSearch() }
        .onChange(of: workspace.searchFocus) { _, _ in focused = true; runSearch() }
        .onAppear { runSearch(); focused = true }
    }

    @State private var work: DispatchWorkItem?

    private func runSearchDebounced() {
        work?.cancel()
        let w = DispatchWorkItem { runSearch() }
        work = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: w)
    }

    private func runSearch() {
        results = SearchEngine(vault: vault).run(workspace.searchQuery, matchCase: matchCase, sort: sort)
    }
}

struct SearchResultRow: View {
    let result: SearchResult
    let collapsed: Bool
    let workspace: Workspace
    @State private var open = true

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: open && !collapsed ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                    .onTapGesture { open.toggle() }
                Text(result.title).fontWeight(.medium).lineLimit(1)
                Spacer()
                if !result.matches.isEmpty {
                    Text("\(result.matches.count)").font(.caption2).foregroundStyle(.secondary)
                        .padding(.horizontal, 5).background(Capsule().fill(Color.primary.opacity(0.08)))
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { workspace.open(result.url, newTab: NSEvent.modifierFlags.contains(.command)) }
            if open && !collapsed {
                ForEach(result.matches.prefix(8)) { m in
                    highlighted(m)
                        .font(.system(size: 12))
                        .lineLimit(3)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.04)))
                        .contentShape(Rectangle())
                        .onTapGesture { openMatch(m) }
                }
            }
        }
    }

    private func highlighted(_ m: SearchLineMatch) -> Text {
        let ns = m.text as NSString
        var out = Text("")
        var pos = 0
        for r in m.ranges.sorted(by: { $0.location < $1.location }) where r.location >= pos {
            out = out + Text(ns.substring(with: NSRange(location: pos, length: r.location - pos)))
            out = out + Text(ns.substring(with: r)).bold().foregroundColor(Color(nsColor: Palette.accent))
            pos = r.location + r.length
        }
        out = out + Text(ns.substring(from: min(pos, ns.length)))
        return out.foregroundColor(.primary)
    }

    private func openMatch(_ m: SearchLineMatch) {
        guard let text = workspace.vault.text(of: result.url) else { workspace.open(result.url); return }
        let lines = text.components(separatedBy: "\n")
        var loc = 0
        for i in 0..<min(m.line, lines.count) { loc += (lines[i] as NSString).length + 1 }
        let first = m.ranges.first ?? NSRange(location: 0, length: 0)
        workspace.open(result.url, newTab: NSEvent.modifierFlags.contains(.command), select: NSRange(location: loc + first.location, length: first.length))
    }
}

// MARK: - Bookmarks

struct BookmarksPanel: View {
    @Bindable var workspace: Workspace
    let vault: Vault

    var body: some View {
        if workspace.bookmarks.isEmpty {
            EmptyPanel(text: "No bookmarks yet.\nUse the ⋯ menu or right-click a file to bookmark it.")
        } else {
            List {
                ForEach(workspace.bookmarks) { b in
                    HStack {
                        Image(systemName: b.search != nil ? "magnifyingglass" : (b.path.hasSuffix(".md") ? "doc.text" : "folder"))
                            .foregroundStyle(.secondary)
                        Text(b.title ?? (b.path as NSString).deletingPathExtension.components(separatedBy: "/").last ?? b.path)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { open(b) }
                    .contextMenu {
                        Button("Remove") { workspace.bookmarks.removeAll { $0.id == b.id }; workspace.saveState() }
                    }
                }
                .onMove { from, to in
                    workspace.bookmarks.move(fromOffsets: from, toOffset: to)
                    workspace.saveState()
                }
            }
            .listStyle(.sidebar)
        }
    }

    private func open(_ b: Bookmark) {
        if let q = b.search { workspace.searchFor(q); return }
        let u = vault.root.appendingPathComponent(b.path)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir) {
            if isDir.boolValue { workspace.revealInExplorer = u.appendingPathComponent("x"); workspace.show(.files) } else { workspace.open(u, subpath: b.subpath) }
        }
    }
}

// MARK: - Tags

struct TagsPanel: View {
    let workspace: Workspace
    let vault: Vault
    @State private var byFrequency = false
    @State private var nested = true
    @State private var expanded: Set<String> = []

    private struct TagNode: Identifiable {
        var id: String { path.lowercased() }
        var name: String
        var path: String
        var count: Int
        var children: [TagNode]
    }

    private func build(_ tags: [TagCount]) -> [TagNode] {
        guard nested else {
            return tags.map { TagNode(name: $0.name, path: $0.name, count: $0.count, children: []) }
        }
        final class Box { var name: String; var path: String; var count = 0; var children: [String: Box] = [:]; init(_ n: String, _ p: String) { name = n; path = p } }
        let root = Box("", "")
        for t in tags {
            var node = root
            var path = ""
            for part in t.name.split(separator: "/") {
                path = path.isEmpty ? String(part) : path + "/" + part
                let key = String(part).lowercased()
                if node.children[key] == nil { node.children[key] = Box(String(part), path) }
                node = node.children[key]!
                node.count += t.count
            }
        }
        func convert(_ b: Box) -> [TagNode] {
            b.children.values.map { TagNode(name: $0.name, path: $0.path, count: $0.count, children: convert($0)) }
        }
        return convert(root)
    }

    private func sorted(_ nodes: [TagNode]) -> [TagNode] {
        nodes.sorted { byFrequency ? ($0.count != $1.count ? $0.count > $1.count : $0.name < $1.name) : $0.name.lowercased() < $1.name.lowercased() }
            .map { var n = $0; n.children = sorted(n.children); return n }
    }

    var body: some View {
        let _ = vault.revision
        let tags = sorted(build(vault.allTags()))
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { byFrequency.toggle() } label: { Image(systemName: byFrequency ? "number" : "textformat") }.help(byFrequency ? "Sorted by frequency" : "Sorted by name")
                Button { nested.toggle() } label: { Image(systemName: nested ? "list.bullet.indent" : "list.bullet") }.help("Show nested tags")
                Spacer()
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.vertical, 6)
            if tags.isEmpty {
                EmptyPanel(text: "No tags found.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(flatten(tags, 0), id: \.0.id) { node, depth in
                            HStack(spacing: 4) {
                                if !node.children.isEmpty {
                                    Image(systemName: expanded.contains(node.id) ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary).frame(width: 12)
                                        .onTapGesture { if expanded.contains(node.id) { expanded.remove(node.id) } else { expanded.insert(node.id) } }
                                } else { Spacer().frame(width: 12) }
                                Text("#" + node.name).foregroundStyle(Color(nsColor: Palette.tagText))
                                Spacer()
                                Text("\(node.count)").font(.caption).foregroundStyle(.secondary)
                            }
                            .font(.system(size: 13))
                            .padding(.leading, CGFloat(depth) * 14 + 4).padding(.vertical, 3).padding(.trailing, 8)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if NSEvent.modifierFlags.contains(.command) {
                                    workspace.searchFor((workspace.searchQuery + " tag:#" + node.path).trimmingCharacters(in: .whitespaces))
                                } else {
                                    workspace.searchFor("tag:#" + node.path)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                }
            }
        }
    }

    private func flatten(_ nodes: [TagNode], _ depth: Int) -> [(TagNode, Int)] {
        var out: [(TagNode, Int)] = []
        for n in nodes {
            out.append((n, depth))
            if expanded.contains(n.id) { out += flatten(n.children, depth + 1) }
        }
        return out
    }
}

// MARK: - Outline

struct OutlinePanel: View {
    let workspace: Workspace

    var body: some View {
        let _ = workspace.editRevision
        let _ = workspace.selectionRevision
        if let e = workspace.activeEditor {
            let headings = e.model.headings
            let current = e.currentHeadingIndex
            if headings.isEmpty {
                EmptyPanel(text: "No headings in this note.")
            } else {
                let minLevel = headings.map { $0.level }.min() ?? 1
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(headings.enumerated()), id: \.offset) { i, h in
                            Text(h.text.isEmpty ? "(empty heading)" : h.text)
                                .font(.system(size: 13, weight: h.level == minLevel ? .medium : .regular))
                                .lineLimit(2)
                                .padding(.leading, CGFloat(h.level - minLevel) * 14 + 8)
                                .padding(.vertical, 4)
                                .padding(.trailing, 8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 5).fill(current == i ? Color.accentColor.opacity(0.15) : .clear))
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    e.reveal(range: NSRange(location: h.lineRange.location, length: 0))
                                    workspace.focusEditor()
                                }
                        }
                    }
                    .padding(6)
                }
            }
        } else {
            EmptyPanel(text: "No file is open.")
        }
    }
}

// MARK: - Backlinks / outgoing links

struct BacklinksPanel: View {
    let workspace: Workspace
    let vault: Vault
    @State private var showUnlinked = false
    @State private var showContext = true

    var body: some View {
        let _ = vault.revision
        let _ = workspace.editRevision
        if let url = workspace.activeNoteURL {
            let linked = vault.backlinks(to: url)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    PanelHeader(title: "Linked mentions") {
                        Text("\(linked.count)").font(.caption).foregroundStyle(.secondary)
                        Button { showContext.toggle() } label: { Image(systemName: showContext ? "text.alignleft" : "minus") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).help("Show more context")
                    }
                    if linked.isEmpty {
                        Text("No backlinks found.").font(.callout).foregroundStyle(.secondary).padding(.horizontal, 12)
                    }
                    ForEach(linked.keys.sorted { $0.lastPathComponent < $1.lastPathComponent }, id: \.self) { src in
                        MentionGroup(source: src, mentions: linked[src] ?? [], showContext: showContext, workspace: workspace, linkTarget: nil)
                    }
                    Divider().padding(.vertical, 4)
                    PanelHeader(title: "Unlinked mentions") {
                        Button(showUnlinked ? "Hide" : "Show") { showUnlinked.toggle() }.buttonStyle(.plain).font(.caption).foregroundStyle(Color.accentColor)
                    }
                    if showUnlinked {
                        let unlinked = vault.unlinkedMentions(of: url)
                        if unlinked.isEmpty {
                            Text("No unlinked mentions.").font(.callout).foregroundStyle(.secondary).padding(.horizontal, 12)
                        }
                        ForEach(unlinked.keys.sorted { $0.lastPathComponent < $1.lastPathComponent }, id: \.self) { src in
                            MentionGroup(source: src, mentions: unlinked[src] ?? [], showContext: true, workspace: workspace, linkTarget: url)
                        }
                    }
                }
                .padding(.bottom, 20)
            }
        } else {
            EmptyPanel(text: "Open a note to see its backlinks.")
        }
    }
}

struct MentionGroup: View {
    let source: URL
    let mentions: [Vault.Backlink]
    let showContext: Bool
    let workspace: Workspace
    let linkTarget: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(source.deletingPathExtension().lastPathComponent)
                .fontWeight(.medium)
                .onTapGesture { workspace.open(source, newTab: NSEvent.modifierFlags.contains(.command)) }
            if showContext {
                ForEach(mentions) { m in
                    HStack(alignment: .top) {
                        Text(m.context.trimmingCharacters(in: .whitespaces))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(4)
                        Spacer(minLength: 0)
                        if let linkTarget {
                            Button("Link") { link(m, to: linkTarget) }.font(.caption).buttonStyle(.bordered).controlSize(.small)
                        }
                    }
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.04)))
                    .contentShape(Rectangle())
                    .onTapGesture { openAt(m) }
                }
            }
        }
        .padding(.horizontal, 12)
    }

    private func lineStart(_ text: String, _ line: Int) -> Int {
        let lines = text.components(separatedBy: "\n")
        var loc = 0
        for i in 0..<min(line, lines.count) { loc += (lines[i] as NSString).length + 1 }
        return loc
    }

    private func openAt(_ m: Vault.Backlink) {
        guard let text = workspace.vault.text(of: source) else { return }
        workspace.open(source, newTab: NSEvent.modifierFlags.contains(.command), select: NSRange(location: lineStart(text, m.line), length: 0))
    }

    private func link(_ m: Vault.Backlink, to target: URL) {
        let vault = workspace.vault
        let doc = vault.document(for: source)
        let name = target.deletingPathExtension().lastPathComponent
        let start = lineStart(doc.text, m.line)
        let ns = doc.nsText
        let lineRange = ns.lineRange(for: NSRange(location: min(start, ns.length), length: 0))
        let r = ns.range(of: name, options: [.caseInsensitive], range: lineRange)
        guard r.location != NSNotFound else { return }
        let found = ns.substring(with: r)
        doc.storage.replaceCharacters(in: r, with: found == name ? "[[\(name)]]" : "[[\(name)|\(found)]]")
        doc.save()
        if doc.attachedControllers.isEmpty { vault.closeDocument(source) }
    }
}

struct OutgoingLinksPanel: View {
    let workspace: Workspace
    let vault: Vault

    var body: some View {
        let _ = workspace.editRevision
        let _ = vault.revision
        if let e = workspace.activeEditor, let url = e.document.url {
            let links = e.model.blocks.flatMap { $0.links }.compactMap { l -> String? in
                if case .wiki(let t) = l.target, !t.hasPrefix("#") { return t }
                return nil
            }
            var seen = Set<String>()
            let unique = links.filter { seen.insert($0.lowercased()).inserted }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    PanelHeader(title: "Links") { Text("\(unique.count)").font(.caption).foregroundStyle(.secondary) }
                    if unique.isEmpty { Text("No outgoing links.").font(.callout).foregroundStyle(.secondary).padding(.horizontal, 12) }
                    ForEach(unique, id: \.self) { t in
                        let resolved = vault.resolve(link: t, from: url)
                        HStack {
                            Image(systemName: resolved == nil ? "doc.badge.plus" : "doc.text").foregroundStyle(.secondary)
                            Text(t.components(separatedBy: "#").first ?? t)
                                .foregroundStyle(resolved == nil ? Color.secondary : Color.primary)
                            Spacer()
                        }
                        .font(.system(size: 13))
                        .padding(.horizontal, 12).padding(.vertical, 4)
                        .contentShape(Rectangle())
                        .onTapGesture { e.navigator?.editor(e, openLink: t, newTab: NSEvent.modifierFlags.contains(.command)) }
                    }
                }
            }
        } else {
            EmptyPanel(text: "Open a note to see its outgoing links.")
        }
    }
}

// MARK: - Properties

struct PropertiesPanel: View {
    let workspace: Workspace
    let vault: Vault
    @State private var newKey = ""

    var body: some View {
        let _ = workspace.editRevision
        if let e = workspace.activeEditor {
            let props = currentProperties(e)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    PanelHeader(title: "Properties")
                    if props.isEmpty {
                        Text("No properties.").font(.callout).foregroundStyle(.secondary).padding(.horizontal, 12)
                    }
                    ForEach(Array(props.enumerated()), id: \.offset) { _, p in
                        PropertyRow(key: p.0, value: p.1) { newValue in
                            setProperty(e, key: p.0, value: newValue)
                        } onDelete: {
                            setProperty(e, key: p.0, value: nil)
                        }
                    }
                    HStack {
                        TextField("Add property", text: $newKey).textFieldStyle(.roundedBorder)
                            .onSubmit { addProperty(e) }
                        Button { addProperty(e) } label: { Image(systemName: "plus") }.disabled(newKey.isEmpty)
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                }
            }
        } else {
            EmptyPanel(text: "Open a note to see its properties.")
        }
    }

    private func currentProperties(_ e: EditorController) -> [(String, String)] {
        guard let fm = e.model.blocks.first, fm.kind == .frontmatter else { return [] }
        return Frontmatter.parse(e.document.nsText.substring(with: fm.range)).pairs
    }

    private func addProperty(_ e: EditorController) {
        let k = newKey.trimmingCharacters(in: .whitespaces)
        guard !k.isEmpty else { return }
        setProperty(e, key: k, value: "")
        newKey = ""
    }

    /// Rewrites the frontmatter block with one property changed (nil deletes it).
    private func setProperty(_ e: EditorController, key: String, value: String?) {
        let ns = e.document.nsText
        if let fm = e.model.blocks.first, fm.kind == .frontmatter {
            var lines = ns.substring(with: fm.range).components(separatedBy: "\n")
            if lines.last == "" { lines.removeLast() }
            // find key line and its list continuation
            if let idx = lines.firstIndex(where: { $0.hasPrefix(key + ":") }) {
                var end = idx + 1
                while end < lines.count - 1 && (lines[end].hasPrefix("  ") || lines[end].hasPrefix("- ")) { end += 1 }
                if let value {
                    lines.replaceSubrange(idx..<end, with: [Self.yamlLine(key, value)])
                } else {
                    lines.removeSubrange(idx..<end)
                }
            } else if let value {
                lines.insert(Self.yamlLine(key, value), at: max(1, lines.count - 1))
            }
            let text = lines.joined(separator: "\n") + "\n"
            e.replace(fm.range, with: text, keepSelection: true)
        } else if let value {
            e.replace(NSRange(location: 0, length: 0), with: "---\n\(Self.yamlLine(key, value))\n---\n", keepSelection: true)
        }
    }

    static func yamlLine(_ key: String, _ value: String) -> String {
        if key == "tags" || key == "aliases" || key == "cssclasses" {
            let items = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if items.isEmpty { return "\(key):" }
            return "\(key):\n" + items.map { "  - \($0)" }.joined(separator: "\n")
        }
        if value.contains("[[") && !value.hasPrefix("\"") { return "\(key): \"\(value)\"" }
        return value.isEmpty ? "\(key):" : "\(key): \(value)"
    }
}

struct PropertyRow: View {
    let key: String
    let value: String
    var onCommit: (String) -> Void
    var onDelete: () -> Void
    @State private var text = ""

    private var icon: String {
        switch key.lowercased() {
        case "tags": return "tag"
        case "aliases": return "arrow.turn.down.right"
        case "cssclasses": return "paintbrush"
        default:
            if value == "true" || value == "false" { return "checkmark.square" }
            if value.range(of: "^\\d{4}-\\d{2}-\\d{2}", options: .regularExpression) != nil { return "calendar" }
            if Double(value) != nil { return "number" }
            if value.contains(",") { return "list.bullet" }
            return "text.alignleft"
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 16)
            Text(key).foregroundStyle(.secondary).frame(width: 90, alignment: .leading).lineLimit(1)
            if value == "true" || value == "false" {
                Toggle("", isOn: Binding(get: { value == "true" }, set: { onCommit($0 ? "true" : "false") })).labelsHidden()
                Spacer()
            } else {
                TextField("Empty", text: $text)
                    .textFieldStyle(.plain)
                    .onSubmit { onCommit(text) }
            }
            Button(action: onDelete) { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(.tertiary)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .onAppear { text = value }
        .onChange(of: value) { _, v in text = v }
    }
}

struct AllPropertiesPanel: View {
    let workspace: Workspace
    let vault: Vault
    @State private var byCount = false

    var body: some View {
        let _ = vault.revision
        var counts: [String: Int] = [:]
        for m in vault.notes.values { for (k, _) in m.properties { counts[k, default: 0] += 1 } }
        let items = counts.sorted { byCount ? $0.value > $1.value : $0.key.lowercased() < $1.key.lowercased() }
        return VStack(spacing: 0) {
            HStack {
                Spacer()
                Button { byCount.toggle() } label: { Image(systemName: byCount ? "number" : "textformat") }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            if items.isEmpty {
                EmptyPanel(text: "No properties in this vault.")
            } else {
                List(items, id: \.key) { k, v in
                    HStack {
                        Text(k)
                        Spacer()
                        Text("\(v)").foregroundStyle(.secondary).font(.caption)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { workspace.searchFor("[\(k)]") }
                }
                .listStyle(.sidebar)
            }
        }
    }
}

struct RecentFilesPanel: View {
    let workspace: Workspace
    let vault: Vault

    var body: some View {
        if workspace.recent.isEmpty {
            EmptyPanel(text: "No recent files.")
        } else {
            List(workspace.recent, id: \.self) { u in
                HStack {
                    Image(systemName: Vault.symbol(for: u)).foregroundStyle(.secondary)
                    VStack(alignment: .leading) {
                        Text(u.deletingPathExtension().lastPathComponent)
                        Text((vault.relativePath(u) as NSString).deletingLastPathComponent).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { workspace.open(u, newTab: NSEvent.modifierFlags.contains(.command)) }
            }
            .listStyle(.sidebar)
        }
    }
}
