#if os(iOS)
// The iPad menu bar and the app's keyboard shortcuts: the core's commands
// in the menus and groups it gives them (File, Edit, Format, View, Go; the
// Mac's window and app actions aren't iOS's), with their shortcuts as the
// core resolved them (the user's keymap.json on top), enabled as the core
// says for where the keyboard is. The editor's own commands are its key
// commands (MobileEditorController), which iPadOS lists while ⌘ is held.

public import SwiftUI
import KonijnRust
import KonijnCore

public struct KonijnCommands: Commands {
    let store: MobileStore

    public init(store: MobileStore) {
        self.store = store
    }

    public var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { store.sheet = .settings }
                .keyboardShortcut(",")
        }
        CommandGroup(replacing: .newItem) {
            items("File")
        }
        CommandGroup(after: .pasteboard) {
            items("Edit")
        }
        CommandGroup(after: .textFormatting) {
            items("Format")
        }
        CommandGroup(after: .toolbar) {
            items("View")
        }
        CommandMenu("Go") {
            items("Go")
        }
    }

    /// The core's commands in `menu`, by group with dividers between (as
    /// the core orders them).
    @ViewBuilder func items(_ menu: String) -> some View {
        let placed = store.menuCommands.filter { $0.menu?.menu == menu }
        let groups = placed.compactMap(\.menu?.group).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        ForEach(Array(groups.enumerated()), id: \.element) { i, group in
            if i > 0 { Divider() }
            ForEach(placed.filter { $0.menu?.group == group }, id: \.id) { c in
                Button(c.name) { store.run(c.id) }
                    .keyboardShortcut(c.keys.first.flatMap(KeyboardShortcut.init(keys:)))
                    .disabled(!c.enabled || store.snapshot.vault == nil)
            }
        }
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
