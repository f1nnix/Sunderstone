import SwiftUI

/// A sidebar holding several views (components). Views can be switched, moved to the other sidebar,
/// closed and added from the "+" menu.
struct SidebarContainer: View {
    @Bindable var workspace: Workspace
    let vault: Vault
    let left: Bool

    private var views: [SidebarKind] { left ? workspace.leftViews : workspace.rightViews }
    private var selection: SidebarKind? {
        let s = left ? workspace.leftSelection : workspace.rightSelection
        return views.contains(s) ? s : views.first
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(views) { kind in
                    Button {
                        if left { workspace.leftSelection = kind } else { workspace.rightSelection = kind }
                        workspace.saveState()
                    } label: {
                        Image(systemName: kind.icon)
                            .frame(width: 26, height: 24)
                            .background(RoundedRectangle(cornerRadius: 5).fill(selection == kind ? Color.primary.opacity(0.1) : .clear))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(selection == kind ? Color.primary : Color.secondary)
                    .help(kind.title)
                    .contextMenu {
                        Button(left ? "Move to right sidebar" : "Move to left sidebar") { workspace.move(kind, toLeft: !left) }
                        Button("Close") { workspace.remove(kind) }
                    }
                }
                Spacer(minLength: 0)
                Menu {
                    let present = Set(workspace.leftViews + workspace.rightViews)
                    let missing = SidebarKind.allCases.filter { !present.contains($0) }
                    if missing.isEmpty { Text("All views are open") }
                    ForEach(missing) { kind in
                        Button { workspace.move(kind, toLeft: left) } label: { Label(kind.title, systemImage: kind.icon) }
                    }
                    if let s = selection {
                        Divider()
                        Button("Move \"\(s.title)\" to \(left ? "right" : "left") sidebar") { workspace.move(s, toLeft: !left) }
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 24)
                .help("Open a view in this sidebar")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            Divider()
            Group {
                if let s = selection {
                    SidebarPanel(kind: s, workspace: workspace, vault: vault)
                } else {
                    VStack {
                        Spacer()
                        Text("No views").foregroundStyle(.secondary)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct SidebarPanel: View {
    let kind: SidebarKind
    let workspace: Workspace
    let vault: Vault

    var body: some View {
        switch kind {
        case .files: FileExplorerView(workspace: workspace, vault: vault)
        case .search: SearchPanel(workspace: workspace, vault: vault)
        case .bookmarks: BookmarksPanel(workspace: workspace, vault: vault)
        case .tags: TagsPanel(workspace: workspace, vault: vault)
        case .outline: OutlinePanel(workspace: workspace)
        case .backlinks: BacklinksPanel(workspace: workspace, vault: vault)
        case .outgoing: OutgoingLinksPanel(workspace: workspace, vault: vault)
        case .properties: PropertiesPanel(workspace: workspace, vault: vault)
        case .allProperties: AllPropertiesPanel(workspace: workspace, vault: vault)
        case .localGraph: GraphView(workspace: workspace, vault: vault, local: true)
        case .recent: RecentFilesPanel(workspace: workspace, vault: vault)
        }
    }
}

struct PanelHeader<Trailing: View>: View {
    var title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).textCase(.uppercase)
            Spacer()
            trailing
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }
}

extension PanelHeader where Trailing == EmptyView {
    init(title: String) {
        self.title = title
        self.trailing = EmptyView()
    }
}

struct EmptyPanel: View {
    var text: String
    var body: some View {
        VStack {
            Text(text).foregroundStyle(.secondary).font(.callout).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}
