#if os(macOS)
// The menu bar, built from the core's commands: each command with a menu
// place, in the core's order, a separator between groups, submenus where
// it says (Edit ▸ Find). Titles, checkmarks and enabled states follow the
// core through validation; key equivalents are the commands' first
// shortcuts. The shell's commands run natively (the text view's, AppKit's),
// the core's through `runCoreCommand(_:)`. AppKit adds its own items: the
// window list, Emoji & Symbols, Enter Full Screen, Show Tab Bar.

import AppKit
import KonijnRust
import KonijnCore

@MainActor
enum MainMenu {
    static let order = ["App", "File", "Edit", "Format", "View", "Go", "Window", "Help"]

    static func build(_ store: AppStore) -> NSMenu {
        let main = NSMenu(title: "Main")
        for name in order {
            let commands = store.commands.filter { $0.menu?.menu == name }
            let title = name == "App" ? "Konijn" : name
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            fill(menu, with: commands, name: name)
            if name == "View" { addInspectorItem(menu) }
            top.submenu = menu
            main.addItem(top)
            switch name {
            case "Window": NSApp.windowsMenu = menu
            case "Help": NSApp.helpMenu = menu
            default: break
            }
        }
        return main
    }

    /// One menu: groups in order, a submenu where a command asks for one
    /// (it appears where its group's first item would be).
    static func fill(_ menu: NSMenu, with commands: [CommandItem], name: String) {
        var lastGroup: String?
        var submenus: [String: NSMenu] = [:]
        for c in commands {
            guard let place = c.menu else { continue }
            if let lastGroup, lastGroup != place.group { menu.addItem(.separator()) }
            if lastGroup != place.group, name == "App", place.group == "hide" {
                // The Services menu, before the Hide items.
                let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
                let servicesMenu = NSMenu(title: "Services")
                services.submenu = servicesMenu
                NSApp.servicesMenu = servicesMenu
                menu.addItem(services)
                menu.addItem(.separator())
            }
            lastGroup = place.group
            if let sub = place.submenu {
                if submenus[sub] == nil {
                    let m = NSMenu(title: sub)
                    submenus[sub] = m
                    let holder = NSMenuItem(title: sub, action: nil, keyEquivalent: "")
                    holder.submenu = m
                    menu.addItem(holder)
                    if name == "Edit", sub == "Find" { menu.addItem(spellingItem()) }
                }
                submenus[sub]?.addItem(item(c))
            } else {
                menu.addItem(item(c))
            }
        }
    }

    static func item(_ c: CommandItem) -> NSMenuItem {
        let mi = NSMenuItem(title: c.title, action: nil, keyEquivalent: "")
        mi.representedObject = c.id
        if let native = ShellActions.nativeMenuActions[c.id] {
            mi.action = native
        } else if c.owner == .shell, let a = ShellActions.action(c.id) {
            mi.action = a.selector
            mi.tag = a.tag
        } else {
            mi.action = #selector((any AppActions).runCoreCommand(_:))
            mi.target = NSApp.delegate
        }
        if let keys = c.keys.first, !keys.contains(" "), let stroke = KeyStroke(parsing: keys), let (ch, mods) = stroke.menuEquivalent {
            mi.keyEquivalent = ch
            mi.keyEquivalentModifierMask = mods
        }
        return mi
    }

    /// View ▸ Show Inspector (the agents' panes), after the sidebar's
    /// items: the split view's own action, which titles it Show or Hide and
    /// enables it while the window has panes.
    static func addInspectorItem(_ menu: NSMenu) {
        let item = NSMenuItem(title: "Show Inspector", action: #selector(NSSplitViewController.toggleInspector(_:)), keyEquivalent: "i")
        item.keyEquivalentModifierMask = [.command, .option]
        let after = menu.items.lastIndex { ($0.representedObject as? String)?.hasPrefix("view.sidebar") == true || ($0.representedObject as? String) == "view.reading" }
        menu.insertItem(item, at: after.map { $0 + 1 } ?? menu.items.count)
    }

    /// Edit ▸ Spelling and Grammar: the text view's own.
    static func spellingItem() -> NSMenuItem {
        let spelling = NSMenuItem(title: "Spelling and Grammar", action: nil, keyEquivalent: "")
        let m = NSMenu(title: "Spelling and Grammar")
        m.addItem(withTitle: "Show Spelling and Grammar", action: #selector(NSText.showGuessPanel(_:)), keyEquivalent: ":")
        m.addItem(withTitle: "Check Document Now", action: #selector(NSText.checkSpelling(_:)), keyEquivalent: ";")
        m.addItem(.separator())
        m.addItem(withTitle: "Check Spelling While Typing", action: #selector(NSTextView.toggleContinuousSpellChecking(_:)), keyEquivalent: "")
        m.addItem(withTitle: "Check Grammar With Spelling", action: #selector(NSTextView.toggleGrammarChecking(_:)), keyEquivalent: "")
        m.addItem(withTitle: "Correct Spelling Automatically", action: #selector(NSTextView.toggleAutomaticSpellingCorrection(_:)), keyEquivalent: "")
        spelling.submenu = m
        return spelling
    }
}
#endif
