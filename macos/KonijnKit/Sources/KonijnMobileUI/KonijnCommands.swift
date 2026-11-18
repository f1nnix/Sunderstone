#if os(iOS)
// The app's keyboard shortcuts and the iPad menu bar: File (New Note, New
// Folder, Open Note…, Command Palette…) and Go (Back, Forward), from the
// commands both platforms share (KonijnCore.AppCommands). The editor's own
// are its key commands (MobileEditorController).

public import SwiftUI
import KonijnCore

public struct KonijnCommands: Commands {
    let workspace: MobileWorkspace

    public init(workspace: MobileWorkspace) {
        self.workspace = workspace
    }

    public var body: some Commands {
        CommandGroup(replacing: .newItem) {
            item("file.new-note") { workspace.newNote() }
            item("file.new-folder") { workspace.newFolder() }
        }
        CommandGroup(after: .newItem) {
            item("file.open-note") { workspace.showQuickOpen() }
            item("file.command-palette") { workspace.showPalette() }
        }
        CommandMenu("Go") {
            item("go.back") { workspace.goBack() }
            item("go.forward") { workspace.goForward() }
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
