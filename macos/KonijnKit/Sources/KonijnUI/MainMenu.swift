#if os(macOS)
// The menu bar, built from the command registry: titles from the commands,
// key equivalents from their first active shortcut.

import AppKit
import KonijnCore

@MainActor
enum MainMenu {
    /// Build the whole main menu.
    static func build(registry: CommandRegistry) -> NSMenu {
        var ids = Set<String>()
        func item(_ id: String, title: String? = nil) -> NSMenuItem {
            ids.insert(id)
            let c = registry.command(id)
            let mi = NSMenuItem(title: title ?? c?.name ?? id, action: c?.action, keyEquivalent: "")
            mi.tag = c?.tag ?? 0
            mi.representedObject = id
            if let keys = registry.hotkeys(id).first, !keys.contains(" "), let stroke = KeyStroke(parsing: keys), let (ch, mods) = stroke.menuEquivalent {
                mi.keyEquivalent = ch
                mi.keyEquivalentModifierMask = mods
            }
            return mi
        }
        func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let m = NSMenu(title: title)
            m.autoenablesItems = true
            items.forEach(m.addItem)
            appendPluginItems(to: m, menu: title, registry: registry, ids: &ids)
            top.submenu = m
            return top
        }
        let main = NSMenu(title: "Main")

        // Konijn
        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Services")
        services.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        main.addItem(menu("Konijn", [
            item("app.about", title: "About Konijn"),
            .separator(),
            item("app.settings"),
            .separator(),
            services,
            .separator(),
            item("app.hide"), item("app.hide-others"), item("app.show-all"),
            .separator(),
            item("app.quit"),
        ]))

        // File
        main.addItem(menu("File", [
            item("file.new-note"), item("file.new-folder"),
            .separator(),
            item("file.open-note"), item("file.command-palette"), item("file.open-folder"),
            .separator(),
            item("file.close-tab"), item("file.close-window"), item("file.save"),
            .separator(),
            item("file.rename"), item("file.mark-checklist"), item("file.reveal-in-finder"), item("file.reveal-in-sidebar"), item("file.move-to-trash"),
        ]))

        // Edit
        let find = NSMenuItem(title: "Find", action: nil, keyEquivalent: "")
        let findMenu = NSMenu(title: "Find")
        [item("edit.find"), item("edit.find-replace"), item("edit.find-next"), item("edit.find-previous"),
         item("edit.use-selection-for-find"), item("edit.jump-to-selection")].forEach(findMenu.addItem)
        find.submenu = findMenu
        let spelling = NSMenuItem(title: "Spelling and Grammar", action: nil, keyEquivalent: "")
        let spellingMenu = NSMenu(title: "Spelling and Grammar")
        spellingMenu.addItem(withTitle: "Show Spelling and Grammar", action: #selector(NSText.showGuessPanel(_:)), keyEquivalent: ":")
        spellingMenu.addItem(withTitle: "Check Document Now", action: #selector(NSText.checkSpelling(_:)), keyEquivalent: ";")
        spellingMenu.addItem(.separator())
        spellingMenu.addItem(withTitle: "Check Spelling While Typing", action: #selector(NSTextView.toggleContinuousSpellChecking(_:)), keyEquivalent: "")
        spellingMenu.addItem(withTitle: "Check Grammar With Spelling", action: #selector(NSTextView.toggleGrammarChecking(_:)), keyEquivalent: "")
        spellingMenu.addItem(withTitle: "Correct Spelling Automatically", action: #selector(NSTextView.toggleAutomaticSpellingCorrection(_:)), keyEquivalent: "")
        spelling.submenu = spellingMenu
        let transform = NSMenuItem(title: "Transformations", action: nil, keyEquivalent: "")
        let transformMenu = NSMenu(title: "Transformations")
        [item("edit.upper-case"), item("edit.lower-case"), item("edit.capitalize")].forEach(transformMenu.addItem)
        transform.submenu = transformMenu
        let speech = NSMenuItem(title: "Speech", action: nil, keyEquivalent: "")
        let speechMenu = NSMenu(title: "Speech")
        [item("edit.start-speaking"), item("edit.stop-speaking")].forEach(speechMenu.addItem)
        speech.submenu = speechMenu
        main.addItem(menu("Edit", [
            item("edit.undo"), item("edit.redo"),
            .separator(),
            item("edit.cut"), item("edit.copy"), item("edit.paste"), item("edit.paste-plain"), item("edit.delete"), item("edit.select-all"),
            .separator(),
            find, spelling, transform, speech,
            .separator(),
            item("edit.move-line-up"), item("edit.move-line-down"), item("edit.duplicate-line"), item("edit.delete-line"),
        ]))

        // Format
        main.addItem(menu("Format", [
            item("format.bold"), item("format.italic"), item("format.strikethrough"), item("format.highlight"),
            item("format.code"), item("format.link"),
            .separator(),
            item("format.toggle-task"), item("format.list"), item("format.insert-table"),
            .separator(),
            item("format.body"),
        ] + (1...6).map { item("format.heading-\($0)") }))

        // View
        main.addItem(menu("View", [
            item("view.sidebar", title: "Toggle Sidebar"), item("view.planner"), item("view.reading"),
            .separator(),
            item("view.actual-size"), item("view.zoom-in"), item("view.zoom-out"),
        ]))

        // Go
        main.addItem(menu("Go", [item("go.back"), item("go.forward")]))

        // Plugins: commands without a menu of their own.
        if let plugins = pluginsMenu(registry: registry, ids: &ids) { main.addItem(plugins) }

        // Window
        let window = menu("Window", [
            item("window.minimize"), item("window.zoom"),
            .separator(),
            item("window.previous-tab"), item("window.next-tab"),
            .separator(),
            item("window.bring-all-to-front"),
        ])
        NSApp.windowsMenu = window.submenu
        main.addItem(window)

        // Help
        let help = menu("Help", [item("help.konijn-help")])
        NSApp.helpMenu = help.submenu
        main.addItem(help)

        registry.menuIDs = ids
        return main
    }

    /// The menus plugin commands can ask for by name ("Konijn" is the app menu).
    static let pluginMenus: Set = ["Konijn", "File", "Edit", "Format", "View", "Go", "Window", "Help"]

    /// Whether a plugin command goes in the Plugins menu: it asks for it,
    /// for a menu there is none of, or for no menu at all (as on the iPad).
    static func inPluginsMenu(_ c: Command) -> Bool {
        c.menus.isEmpty || c.menus.contains { !pluginMenus.contains($0.menu) }
    }

    /// Plugin commands placed in `menu`, after a separator per group change.
    /// (Hidden ones too: `hidden` keeps a command out of the palette only.)
    static func appendPluginItems(to m: NSMenu, menu: String, registry: CommandRegistry, ids: inout Set<String>) {
        var lastGroup: String??
        for c in registry.commands where c.isPlugin {
            for p in c.menus where p.menu == menu {
                if lastGroup == nil || lastGroup! != p.group { m.addItem(.separator()) }
                lastGroup = .some(p.group)
                m.addItem(pluginItem(c, registry: registry))
                ids.insert(c.id)
            }
        }
    }

    static func pluginItem(_ c: Command, registry: CommandRegistry) -> NSMenuItem {
        let mi = NSMenuItem(title: c.name, action: #selector(AppDelegate.runPluginCommand(_:)), keyEquivalent: "")
        mi.representedObject = c.id
        mi.state = c.checked ? .on : .off
        if let keys = registry.hotkeys(c.id).first, !keys.contains(" "), let stroke = KeyStroke(parsing: keys), let (ch, mods) = stroke.menuEquivalent {
            mi.keyEquivalent = ch
            mi.keyEquivalentModifierMask = mods
        }
        return mi
    }

    /// The Plugins menu: a submenu per plugin (`inPluginsMenu`).
    static func pluginsMenu(registry: CommandRegistry, ids: inout Set<String>) -> NSMenuItem? {
        var byPlugin: [(String, [Command])] = []
        for c in registry.commands where c.isPlugin {
            guard inPluginsMenu(c) else { continue }
            if let i = byPlugin.firstIndex(where: { $0.0 == c.category }) {
                byPlugin[i].1.append(c)
            } else {
                byPlugin.append((c.category, [c]))
            }
        }
        guard !byPlugin.isEmpty else { return nil }
        let top = NSMenuItem(title: "Plugins", action: nil, keyEquivalent: "")
        let m = NSMenu(title: "Plugins")
        for (name, cmds) in byPlugin {
            let sub = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            let sm = NSMenu(title: name)
            for c in cmds {
                sm.addItem(pluginItem(c, registry: registry))
                ids.insert(c.id)
            }
            sub.submenu = sm
            m.addItem(sub)
        }
        top.submenu = m
        return top
    }
}
#endif
