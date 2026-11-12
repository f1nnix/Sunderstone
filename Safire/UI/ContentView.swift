import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        if let vault = app.vault, let ws = app.workspace {
            WorkspaceView(vault: vault, workspace: ws)
                .id(ObjectIdentifier(vault))
        } else {
            WelcomeView()
        }
    }
}

struct WelcomeView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Recent vaults").font(.headline).padding(.bottom, 6)
                if app.recentVaults.isEmpty {
                    Text("No recent vaults").foregroundStyle(.secondary)
                }
                ForEach(app.recentVaults, id: \.self) { path in
                    Button {
                        app.openVault(URL(fileURLWithPath: path))
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text((path as NSString).lastPathComponent).fontWeight(.medium)
                            Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            .frame(width: 280)
            .background(.background.secondary)

            VStack(spacing: 18) {
                Image(systemName: "diamond.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(LinearGradient(colors: [Color(nsColor: Palette.accent), .purple], startPoint: .top, endPoint: .bottom))
                Text("Safire").font(.largeTitle.bold())
                Text("A Markdown knowledge base for your local folders").foregroundStyle(.secondary)
                VStack(spacing: 10) {
                    WelcomeAction(title: "Open folder as vault", subtitle: "Choose an existing folder of Markdown files.", button: "Open") { app.chooseVault() }
                    WelcomeAction(title: "Create new vault", subtitle: "Create a new vault in a folder.", button: "Create") { app.createVault() }
                }
                .frame(width: 440)
                .padding(.top, 10)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct WelcomeAction: View {
    var title: String
    var subtitle: String
    var button: String
    var action: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.semibold)
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button(button, action: action).buttonStyle(.borderedProminent)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
    }
}

struct WorkspaceView: View {
    @Environment(AppModel.self) private var app
    let vault: Vault
    @Bindable var workspace: Workspace
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarContainer(workspace: workspace, vault: vault, left: true)
                .navigationSplitViewColumnWidth(min: 200, ideal: 260, max: 480)
        } detail: {
            VStack(spacing: 0) {
                MainArea(workspace: workspace, vault: vault)
                if AppSettings.shared.showStatusBar {
                    StatusBar(workspace: workspace, vault: vault)
                }
            }
            .inspector(isPresented: $workspace.rightVisible) {
                SidebarContainer(workspace: workspace, vault: vault, left: false)
                    .inspectorColumnWidth(min: 220, ideal: 280, max: 520)
            }
        }
        .navigationTitle(workspace.activeTab?.title ?? vault.name)
        .navigationSubtitle(vault.name)
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button { workspace.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!(workspace.activeTab?.canGoBack ?? false)).help("Navigate back")
                Button { workspace.goForward() } label: { Image(systemName: "chevron.right") }
                    .disabled(!(workspace.activeTab?.canGoForward ?? false)).help("Navigate forward")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { app.showQuickSwitcher = true } label: { Image(systemName: "magnifyingglass") }.help("Quick switcher (⌘O)")
                Button { app.showCommandPalette = true } label: { Image(systemName: "command") }.help("Command palette (⌘P)")
                Button { workspace.openGraph() } label: { Image(systemName: "point.3.connected.trianglepath.dotted") }.help("Graph view")
                Button { workspace.openDailyNote() } label: { Image(systemName: "calendar") }.help("Open today's daily note")
                if let tab = workspace.activeTab, case .note = tab.content {
                    Menu {
                        Picker("Mode", selection: Binding(get: { tab.mode }, set: { workspace.setMode($0, for: tab) })) {
                            ForEach(EditorMode.allCases) { m in Text(m.title).tag(m) }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Image(systemName: tab.mode == .reading ? "book" : (tab.mode == .source ? "chevron.left.forwardslash.chevron.right" : "pencil.line"))
                    }
                    .help("Editing mode (⌘E toggles reading view)")
                    NoteMoreMenu(workspace: workspace, vault: vault, tab: tab)
                }
                Button { workspace.rightVisible.toggle() } label: { Image(systemName: "sidebar.right") }.help("Toggle right sidebar")
            }
        }
        .overlay(alignment: .top) {
            if app.showQuickSwitcher {
                QuickSwitcher(workspace: workspace, vault: vault).padding(.top, 60)
            } else if app.showCommandPalette {
                CommandPalette(workspace: workspace).padding(.top, 60)
            } else if app.showTemplatePicker {
                TemplatePicker(workspace: workspace, vault: vault).padding(.top, 60)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .safireShowLeftSidebar)) { _ in columnVisibility = .all }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in workspace.saveState() }
    }
}

struct NoteMoreMenu: View {
    let workspace: Workspace
    let vault: Vault
    let tab: Tab

    var body: some View {
        Menu {
            if let url = tab.content.url {
                Button(workspace.isBookmarked(url) ? "Remove bookmark" : "Bookmark") { workspace.toggleBookmark(url) }
                Button("Split right") { workspace.splitRight(tab) }
                Button("Open in new tab") { workspace.newTab(content: tab.content) }
                Divider()
                Button("Rename…") { workspace.renamingURL = url; workspace.revealInExplorer = url; workspace.show(.files) }
                Button("Reveal file in navigation") { workspace.revealInExplorer = url; workspace.show(.files) }
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                Button("Open in default app") { NSWorkspace.shared.open(url) }
                Button("Copy path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(vault.relativePath(url), forType: .string)
                }
                Divider()
                Button("Open outline") { workspace.show(.outline) }
                Button("Open backlinks") { workspace.show(.backlinks) }
                Button("Open local graph") { workspace.show(.localGraph) }
                Button("Find in note") { AppModel.shared.findInNote(.showFindInterface) }
                Button("Find and replace") { AppModel.shared.findInNote(.showReplaceInterface) }
                Divider()
                Button("Fold all") { tab.editor?.setAllFolds(true) }
                Button("Unfold all") { tab.editor?.setAllFolds(false) }
                Divider()
                Button("Delete file", role: .destructive) { confirmDelete(url) }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .help("More options")
    }

    private func confirmDelete(_ url: URL) {
        if AppSettings.shared.confirmDelete {
            let a = NSAlert()
            a.messageText = "Delete \"\(url.deletingPathExtension().lastPathComponent)\"?"
            a.informativeText = "The file will be moved to the Trash."
            a.addButton(withTitle: "Delete")
            a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        workspace.delete(url)
    }
}

struct StatusBar: View {
    let workspace: Workspace
    let vault: Vault

    var body: some View {
        let _ = workspace.editRevision
        let _ = vault.revision
        HStack(spacing: 14) {
            Spacer()
            if let e = workspace.activeEditor, let url = e.document.url {
                let backlinks = vault.backlinks(to: url).count
                Button { workspace.show(.backlinks) } label: {
                    Text("\(backlinks) backlink\(backlinks == 1 ? "" : "s")")
                }
                .buttonStyle(.plain)
                if let tab = workspace.activeTab {
                    Button {
                        workspace.toggleSourceMode()
                    } label: {
                        Image(systemName: tab.mode == .source ? "chevron.left.forwardslash.chevron.right" : (tab.mode == .reading ? "book" : "pencil.line"))
                    }
                    .buttonStyle(.plain)
                    .help(tab.mode.title)
                }
                Text("\(e.wordCount) words")
                Text("\(e.characterCount) characters")
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 24)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}
