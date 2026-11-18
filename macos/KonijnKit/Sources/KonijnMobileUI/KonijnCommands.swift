#if os(iOS)
// The app's keyboard shortcuts and the iPad menu bar: File (New Note, New
// Folder, Open Note…, Command Palette…) and Go (Back, Forward), from the
// commands both platforms share (KonijnCore.AppCommands), and the plugins'
// commands in the menus they asked for (File, Edit, Format, Go; the rest in
// Plugins), with their shortcuts. The editor's own are its key commands
// (MobileEditorController).

public import SwiftUI
import KonijnCore
import KonijnPlugins

public struct KonijnCommands: Commands {
    let workspace: MobileWorkspace

    public init(workspace: MobileWorkspace) {
        self.workspace = workspace
    }

    public var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { workspace.sheet = .settings }
                .keyboardShortcut(",")
        }
        CommandGroup(replacing: .newItem) {
            item("file.new-note") { workspace.newNote() }
            item("file.new-folder") { workspace.newFolder() }
        }
        CommandGroup(after: .newItem) {
            item("file.open-note") { workspace.showQuickOpen() }
            item("file.command-palette") { workspace.showPalette() }
            plugins { $0 == "File" }
        }
        CommandGroup(after: .pasteboard) {
            plugins { $0 == "Edit" }
        }
        CommandGroup(after: .textFormatting) {
            plugins { $0 == "Format" }
        }
        CommandMenu("Go") {
            item("go.back") { workspace.goBack() }
            item("go.forward") { workspace.goForward() }
            plugins { $0 == "Go" }
        }
        // Only when a plugin asked for a menu other than those.
        if workspace.pluginCommands.contains(where: { $0.menus.contains { !Self.placed.contains($0.menu) } }) {
            CommandMenu("Plugins") {
                plugins { !Self.placed.contains($0) }
            }
        }
    }

    /// The menus plugin commands go in as asked.
    static let placed: Set = ["File", "Edit", "Format", "Go"]

    /// The plugin commands placed in a menu `menu` takes, by group with
    /// dividers between.
    @ViewBuilder func plugins(_ menu: @escaping (String) -> Bool) -> some View {
        let placed = workspace.pluginCommands.compactMap { c in
            c.menus.first { menu($0.menu) }.map { (command: c, group: $0.group ?? "") }
        }
        let groups = placed.map(\.group).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        ForEach(groups, id: \.self) { group in
            Divider()
            ForEach(placed.filter { $0.group == group }.map(\.command), id: \.id) { c in
                Button(c.name) { workspace.runPlugin(c.id, source: .menu) }
                    .keyboardShortcut(c.hotkeys.first.flatMap(KeyboardShortcut.init(keys:)))
                    .disabled(!workspace.pluginAvailable(c))
            }
        }
    }

    func item(_ id: String, _ action: @escaping () -> Void) -> some View {
        let spec = AppCommands.spec(id)
        return Button(spec?.name ?? id, action: action)
            .keyboardShortcut(spec?.defaults.first.flatMap(KeyboardShortcut.init(keys:)))
            .disabled(workspace.vault.vault == nil)
    }
}

extension KeyboardShortcut {
    /// `cmd-shift-n` as SwiftUI writes it (nil for chords and keys it lacks).
    init?(keys: String) {
        guard !keys.contains(" "), let k = KeyStroke(parsing: keys) else { return nil }
        let key: KeyEquivalent
        switch k.key {
        case "enter": key = .return
        case "tab": key = .tab
        case "space": key = .space
        case "escape": key = .escape
        case "backspace": key = .delete
        case "delete": key = .deleteForward
        case "up": key = .upArrow
        case "down": key = .downArrow
        case "left": key = .leftArrow
        case "right": key = .rightArrow
        case "home": key = .home
        case "end": key = .end
        case "pageup": key = .pageUp
        case "pagedown": key = .pageDown
        default:
            guard k.key.count == 1, let c = k.key.first else { return nil }
            key = KeyEquivalent(c)
        }
        var mods: EventModifiers = []
        if k.command { mods.insert(.command) }
        if k.option { mods.insert(.option) }
        if k.control { mods.insert(.control) }
        if k.shift { mods.insert(.shift) }
        self.init(key, modifiers: mods)
    }
}
#endif
