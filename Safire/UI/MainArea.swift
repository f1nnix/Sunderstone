import SwiftUI
import PDFKit
import AVKit

struct MainArea: View {
    @Bindable var workspace: Workspace
    let vault: Vault

    @State private var fractions: [UUID: CGFloat] = [:]
    @State private var dragStart: (CGFloat, CGFloat)?

    var body: some View {
        let panes = workspace.panes
        if panes.count == 1 {
            PaneView(pane: panes[0], workspace: workspace, vault: vault)
        } else {
            // Custom splitter: HSplitView loops inside an inspector-hosted column.
            GeometryReader { geo in
                let total = panes.map { fractions[$0.id] ?? 1 }.reduce(0, +)
                let available = geo.size.width - CGFloat(panes.count - 1)
                HStack(spacing: 0) {
                    ForEach(Array(panes.enumerated()), id: \.element.id) { i, pane in
                        PaneView(pane: pane, workspace: workspace, vault: vault)
                            .frame(width: max(200, available * (fractions[pane.id] ?? 1) / total))
                        if i < panes.count - 1 {
                            Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1)
                                .overlay(Color.clear.frame(width: 9).contentShape(Rectangle())
                                    .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                                    .gesture(DragGesture(minimumDistance: 1).onChanged { v in
                                        let a = panes[i].id, b = panes[i + 1].id
                                        if dragStart == nil { dragStart = (fractions[a] ?? 1, fractions[b] ?? 1) }
                                        guard let start = dragStart else { return }
                                        let delta = v.translation.width / available * total
                                        guard start.0 + delta > 0.25, start.1 - delta > 0.25 else { return }
                                        fractions[a] = start.0 + delta
                                        fractions[b] = start.1 - delta
                                    }.onEnded { _ in dragStart = nil }))
                        }
                    }
                }
            }
        }
    }
}

struct PaneView: View {
    @Bindable var pane: Pane
    let workspace: Workspace
    let vault: Vault

    var body: some View {
        VStack(spacing: 0) {
            TabBar(pane: pane, workspace: workspace)
            Divider()
            ZStack {
                if let tab = pane.activeTab {
                    TabContentView(tab: tab, workspace: workspace, vault: vault)
                        .id(tab.id)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
        }
        .overlay(alignment: .top) {
            if workspace.panes.count > 1 && workspace.activePaneID == pane.id {
                Rectangle().fill(Color.accentColor).frame(height: 2)
            }
        }
        .simultaneousGesture(TapGesture().onEnded { workspace.activePaneID = pane.id })
    }
}

struct TabBar: View {
    @Bindable var pane: Pane
    let workspace: Workspace

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(pane.tabs) { tab in
                        TabButton(tab: tab, active: tab.id == pane.activeTab?.id, pane: pane, workspace: workspace)
                    }
                }
                .padding(.horizontal, 6)
            }
            Button { workspace.newTab(in: pane) } label: { Image(systemName: "plus") }
                .buttonStyle(.plain).foregroundStyle(.secondary).padding(.horizontal, 10).help("New tab (⌘T)")
            Menu {
                Button("Split right") { workspace.activePaneID = pane.id; workspace.splitRight() }
                Button("Close all tabs") { for t in pane.tabs where !t.pinned { workspace.close(t, in: pane) } }
                Divider()
                Button("Bookmark all tabs") { for t in pane.tabs { if let u = t.content.url, !workspace.isBookmarked(u) { workspace.toggleBookmark(u) } } }
            } label: { Image(systemName: "chevron.down") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().padding(.trailing, 8)
        }
        .frame(height: 34)
        .background(.bar)
    }
}

struct TabButton: View {
    @Bindable var tab: Tab
    let active: Bool
    let pane: Pane
    let workspace: Workspace
    @State private var hover = false

    var body: some View {
        HStack(spacing: 6) {
            if tab.pinned {
                Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(.secondary)
            }
            Image(systemName: tab.icon).font(.system(size: 11)).foregroundStyle(.secondary)
            Text(tab.title).lineLimit(1).font(.system(size: 12, weight: active ? .medium : .regular))
                .frame(maxWidth: 160, alignment: .leading)
            Button { workspace.close(tab, in: pane) } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .opacity(hover || active ? 1 : 0)
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 6).fill(active ? Color(nsColor: .textBackgroundColor) : (hover ? Color.primary.opacity(0.06) : .clear)))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(active ? Color.primary.opacity(0.1) : .clear))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { workspace.activate(tab, in: pane) }
        .contextMenu {
            Button(tab.pinned ? "Unpin" : "Pin") { tab.pinned.toggle() }
            Button("Close") { workspace.close(tab, in: pane) }
            Button("Close others") { workspace.closeOthers(tab, in: pane) }
            Divider()
            Button("Split right") { workspace.activePaneID = pane.id; workspace.splitRight(tab) }
            if let u = tab.content.url {
                Button(workspace.isBookmarked(u) ? "Remove bookmark" : "Bookmark") { workspace.toggleBookmark(u) }
                Button("Reveal file in navigation") { workspace.revealInExplorer = u; workspace.show(.files) }
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([u]) }
            }
        }
        .onDrag { NSItemProvider(object: (tab.content.url ?? URL(fileURLWithPath: "/")) as NSURL) }
    }
}

struct TabContentView: View {
    @Bindable var tab: Tab
    let workspace: Workspace
    let vault: Vault

    var body: some View {
        switch tab.content {
        case .empty:
            EmptyTabView(workspace: workspace)
        case .note:
            if let e = tab.editor {
                NoteView(editor: e, workspace: workspace, vault: vault)
            }
        case .file(let url):
            FileView(url: url)
        case .graph:
            GraphView(workspace: workspace, vault: vault, local: false)
        }
    }
}

/// Editor plus the inline title (file name) shown above the note.
struct NoteView: View {
    let editor: EditorController
    let workspace: Workspace
    let vault: Vault

    var body: some View {
        EditorHost(controller: editor)
            .onAppear { workspace.focusEditor() }
    }
}

struct EmptyTabView: View {
    let workspace: Workspace

    var body: some View {
        VStack(spacing: 14) {
            Text("No file is open").font(.title2).foregroundStyle(.secondary)
            VStack(spacing: 8) {
                Button("Create new note (⌘N)") { workspace.createNote() }
                Button("Go to file (⌘O)") { AppModel.shared.showQuickSwitcher = true }
                Button("See recent files") { workspace.show(.recent) }
                Button("Open graph view") { workspace.openGraph() }
                Button("Close") { workspace.closeActiveTab() }
            }
            .buttonStyle(.link)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct FileView: View {
    let url: URL

    var body: some View {
        let ext = url.pathExtension.lowercased()
        if Vault.imageExtensions.contains(ext), let img = NSImage(contentsOf: url) {
            ScrollView([.horizontal, .vertical]) {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                    .frame(maxWidth: max(200, img.size.width))
                    .padding(30)
            }
        } else if ext == "pdf" {
            PDFViewer(url: url)
        } else if Vault.audioExtensions.contains(ext) || Vault.videoExtensions.contains(ext) {
            VideoPlayer(player: AVPlayer(url: url))
        } else {
            VStack(spacing: 12) {
                Image(systemName: Vault.symbol(for: url)).font(.system(size: 48)).foregroundStyle(.secondary)
                Text(url.lastPathComponent).font(.title3)
                Button("Open in default app") { NSWorkspace.shared.open(url) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct PDFViewer: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> PDFView {
        let v = PDFView()
        v.autoScales = true
        v.document = PDFDocument(url: url)
        return v
    }
    func updateNSView(_ v: PDFView, context: Context) {
        if v.document?.documentURL != url { v.document = PDFDocument(url: url) }
    }
}
