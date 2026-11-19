#if os(iOS)
// The app's keyboard shortcuts and the iPad menu bar: File (New Note, New
// Folder, Open Note…, Command Palette…) and Go (Back, Forward), from the
// commands both platforms share (KonijnCore.AppCommands), and the plugins'
// commands in the menus they asked for (File, Edit, Format, Go; those that
// ask for another menu or none in Plugins, as on the Mac), with their
// shortcuts as resolved (`MobileWorkspace.keyBindings`). The editor's own
// are its key commands (MobileEditorController).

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
            Button("Settings…") {
                workspace.plugins?.commandRan("app.settings", source: .menu)
                workspace.sheet = .settings
            }
            .keyboardShortcut(",")
        }
        CommandGroup(replacing: .newItem) {
            item("file.new-note") { workspace.newNote() }
            item("file.new-folder") { workspace.newFolder() }
        }
        CommandGroup(after: .newItem) {
            item("file.open-note") { workspace.showQuickOpen() }
            item("file.command-palette") { workspace.showPalette() }
            plugins("File")
        }
        CommandGroup(after: .pasteboard) {
            plugins("Edit")
        }
        CommandGroup(after: .textFormatting) {
            plugins("Format")
        }
        CommandMenu("Go") {
            item("go.back") { workspace.goBack() }
            item("go.forward") { workspace.goForward() }
            plugins("Go")
        }
        if workspace.pluginCommands.contains(where: Self.inPluginsMenu) {
            CommandMenu("Plugins") {
                plugins("Plugins")
            }
        }
    }

    /// The menus plugin commands can ask for by name.
    static let placed: Set = ["File", "Edit", "Format", "Go"]

    /// Whether a plugin command goes in the Plugins menu: it asks for it,
    /// for a menu the iPad has none of, or for no menu at all (so its
    /// shortcut works: the iPad's shortcuts are its menu items').
    static func inPluginsMenu(_ c: PluginCommand) -> Bool {
        c.menus.isEmpty || c.menus.contains { !placed.contains($0.menu) }
    }

    /// The plugin commands in `menu`, by group with dividers between.
    /// (Hidden ones too: `hidden` keeps a command out of the palette only.)
    @ViewBuilder func plugins(_ menu: String) -> some View {
        let placed = workspace.pluginCommands.compactMap { c -> (command: PluginCommand, group: String)? in
            if menu == "Plugins" {
                guard Self.inPluginsMenu(c) else { return nil }
                return (c, c.menus.first { !Self.placed.contains($0.menu) }?.group ?? c.pluginName)
            }
            return c.menus.first { $0.menu == menu }.map { (command: c, group: $0.group ?? "") }
        }
        let groups = placed.map(\.group).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        ForEach(groups, id: \.self) { group in
            Divider()
            ForEach(placed.filter { $0.group == group }.map(\.command), id: \.id) { c in
                Button(c.name) { workspace.runPlugin(c.id, source: .menu) }
                    .keyboardShortcut(workspace.activeHotkeys(c.id).first.flatMap(KeyboardShortcut.init(keys:)))
                    .disabled(!workspace.pluginAvailable(c))
            }
        }
    }

    func item(_ id: String, _ action: @escaping () -> Void) -> some View {
        let spec = AppCommands.spec(id)
        return Button(spec?.name ?? id) {
            workspace.plugins?.commandRan(id, source: .menu)
            action()
        }
        .keyboardShortcut(workspace.activeHotkeys(id).first.flatMap(KeyboardShortcut.init(keys:)))
        .disabled(workspace.vault.vault == nil)
    }
}

extension KeyboardShortcut {
    /// `cmd-shift-n` as SwiftUI writes it (nil for chords, fn and keys it
    /// lacks, such as F-keys).
    init?(keys: String) {
        guard !keys.contains(" "), let k = KeyStroke(parsing: keys), !k.function else { return nil }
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
