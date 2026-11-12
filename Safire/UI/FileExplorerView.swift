import SwiftUI
import UniformTypeIdentifiers

struct FileExplorerView: View {
    let workspace: Workspace
    @Bindable var vault: Vault
    @State private var expanded: Set<URL> = []
    @State private var autoReveal = true
    @State private var renameText = ""
    @State private var dropTarget: URL?
    @FocusState private var renameFocused: Bool

    private struct Row: Identifiable {
        let node: FileNode
        let depth: Int
        var id: URL { node.url }
    }

    private var rows: [Row] {
        var out: [Row] = []
        func walk(_ nodes: [FileNode], _ depth: Int) {
            for n in nodes {
                out.append(Row(node: n, depth: depth))
                if n.isFolder, expanded.contains(n.url), let c = n.children { walk(c, depth + 1) }
            }
        }
        walk(vault.tree.children ?? [], 0)
        return out
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { newNote(in: nil) } label: { Image(systemName: "square.and.pencil") }.help("New note")
                Button { newFolder(in: nil) } label: { Image(systemName: "folder.badge.plus") }.help("New folder")
                Menu {
                    Picker("Sort", selection: $vault.sortOrder) {
                        ForEach(FileSortOrder.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                } label: { Image(systemName: "arrow.up.arrow.down") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Change sort order")
                Button { autoReveal.toggle(); if autoReveal { reveal(workspace.activeTab?.content.url) } } label: {
                    Image(systemName: autoReveal ? "scope" : "circle.dashed")
                }.help("Auto-reveal current file")
                Button {
                    if expanded.isEmpty { expandAll() } else { expanded.removeAll() }
                } label: { Image(systemName: expanded.isEmpty ? "chevron.down.2" : "chevron.up.2") }
                    .help(expanded.isEmpty ? "Expand all" : "Collapse all")
                Spacer()
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(rows) { row in
                            rowView(row)
                                .id(row.id)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 40)
                }
                .onChange(of: workspace.revealInExplorer) { _, url in
                    guard let url else { return }
                    reveal(url)
                    DispatchQueue.main.async { proxy.scrollTo(url, anchor: .center) }
                    workspace.revealInExplorer = nil
                }
                .onChange(of: workspace.activeTab?.content.url) { _, url in
                    if autoReveal, let url {
                        reveal(url)
                        DispatchQueue.main.async { withAnimation { proxy.scrollTo(url, anchor: .center) } }
                    }
                }
            }
            .contextMenu {
                Button("New note") { newNote(in: nil) }
                Button("New folder") { newFolder(in: nil) }
            }
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                handleDrop(providers, into: vault.root)
            }
        }
        .onAppear { reveal(workspace.activeTab?.content.url) }
    }

    @ViewBuilder
    private func rowView(_ row: Row) -> some View {
        let node = row.node
        let active = workspace.activeTab?.content.url == node.url
        let renaming = workspace.renamingURL == node.url
        HStack(spacing: 4) {
            if node.isFolder {
                Image(systemName: expanded.contains(node.url) ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 12)
            } else {
                Spacer().frame(width: 12)
            }
            if !node.isFolder && node.url.pathExtension.lowercased() != "md" {
                Image(systemName: Vault.symbol(for: node.url)).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if renaming {
                TextField("Name", text: $renameText)
                    .textFieldStyle(.roundedBorder)
                    .focused($renameFocused)
                    .onSubmit { commitRename(node) }
                    .onExitCommand { workspace.renamingURL = nil }
                    .onAppear {
                        renameText = node.displayName
                        DispatchQueue.main.async { renameFocused = true }
                    }
            } else {
                Text(node.displayName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !node.isFolder && node.url.pathExtension.lowercased() != "md" {
                    Text(node.url.pathExtension.uppercased())
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 4)
                        .background(RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.08)))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 13))
        .padding(.leading, CGFloat(row.depth) * 14 + 4)
        .padding(.vertical, 3)
        .padding(.trailing, 6)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(active ? Color.accentColor.opacity(0.18) : (dropTarget == node.url ? Color.accentColor.opacity(0.12) : Color.clear))
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if node.isFolder {
                if expanded.contains(node.url) { expanded.remove(node.url) } else { expanded.insert(node.url) }
            } else {
                let cmd = NSEvent.modifierFlags.contains(.command)
                workspace.open(node.url, newTab: cmd)
            }
        }
        .onDrag { NSItemProvider(object: node.url as NSURL) }
        .onDrop(of: [.fileURL], isTargeted: Binding(get: { dropTarget == node.url }, set: { dropTarget = $0 ? node.url : (dropTarget == node.url ? nil : dropTarget) })) { providers in
            handleDrop(providers, into: node.isFolder ? node.url : node.url.deletingLastPathComponent())
        }
        .contextMenu { contextMenu(for: node) }
    }

    @ViewBuilder
    private func contextMenu(for node: FileNode) -> some View {
        if node.isFolder {
            Button("New note") { newNote(in: node.url) }
            Button("New folder") { newFolder(in: node.url) }
            Divider()
            Button("Search in folder") { workspace.searchFor("path:\"\(vault.relativePath(node.url))\" ") }
        } else {
            Button("Open in new tab") { workspace.open(node.url, newTab: true) }
            Button("Open to the right") {
                workspace.splitRight()
                workspace.open(node.url)
            }
            Divider()
            Button("Duplicate") { if let u = vault.duplicate(node.url) { workspace.open(u) } }
        }
        Button(workspace.isBookmarked(node.url) ? "Remove bookmark" : "Bookmark") { workspace.toggleBookmark(node.url) }
        Button("Copy path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(vault.relativePath(node.url), forType: .string)
        }
        Divider()
        Button("Open in default app") { NSWorkspace.shared.open(node.url) }
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([node.url]) }
        Divider()
        Button("Rename…") { workspace.renamingURL = node.url }
        Button("Delete", role: .destructive) { delete(node) }
    }

    // MARK: Actions

    private func reveal(_ url: URL?) {
        guard let url else { return }
        var dir = url.deletingLastPathComponent().standardizedFileURL
        while dir.path.count > vault.root.path.count {
            expanded.insert(dir)
            dir = dir.deletingLastPathComponent().standardizedFileURL
        }
    }

    private func expandAll() {
        func walk(_ n: [FileNode]) { for x in n where x.isFolder { expanded.insert(x.url); walk(x.children ?? []) } }
        walk(vault.tree.children ?? [])
    }

    private func newNote(in folder: URL?) {
        let f = folder ?? vault.folderForNewNote(current: workspace.activeNoteURL)
        if let u = vault.createNote(in: f) {
            if let folder { expanded.insert(folder) }
            workspace.open(u)
            workspace.renamingURL = u
        }
    }

    private func newFolder(in parent: URL?) {
        if let u = vault.createFolder(in: parent ?? vault.root) {
            if let parent { expanded.insert(parent) }
            workspace.renamingURL = u
        }
    }

    private func commitRename(_ node: FileNode) {
        let name = renameText.trimmingCharacters(in: .whitespaces)
        workspace.renamingURL = nil
        guard !name.isEmpty, name != node.displayName else { return }
        let wasExpanded = expanded.contains(node.url)
        workspace.rename(node.url, to: name)
        if wasExpanded { expanded.insert(node.url.deletingLastPathComponent().appendingPathComponent(name)) }
    }

    private func delete(_ node: FileNode) {
        if AppSettings.shared.confirmDelete {
            let a = NSAlert()
            a.messageText = "Delete \"\(node.displayName)\"?"
            a.informativeText = node.isFolder ? "The folder and all its contents will be moved to the Trash." : "The file will be moved to the Trash."
            a.addButton(withTitle: "Delete")
            a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        workspace.delete(node.url)
    }

    private func handleDrop(_ providers: [NSItemProvider], into folder: URL) -> Bool {
        dropTarget = nil
        for p in providers {
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                DispatchQueue.main.async {
                    if vault.contains(url) {
                        let dst = folder.appendingPathComponent(url.lastPathComponent)
                        guard dst.standardizedFileURL != url.standardizedFileURL, !dst.path.hasPrefix(url.path + "/") else { return }
                        if let nu = vault.move(url, to: dst) {
                            for pane in workspace.panes {
                                for t in pane.tabs where t.content.url == url.standardizedFileURL {
                                    t.content = nu.pathExtension.lowercased() == "md" ? .note(nu) : .file(nu)
                                }
                            }
                            expanded.insert(folder)
                        }
                    } else {
                        let dst = vault.uniqueURL(in: folder, base: url.deletingPathExtension().lastPathComponent, ext: url.pathExtension)
                        try? FileManager.default.copyItem(at: url, to: dst)
                        vault.rescan(full: false)
                    }
                }
            }
        }
        return true
    }
}
