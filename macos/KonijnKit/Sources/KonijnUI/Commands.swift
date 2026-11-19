#if os(macOS)
// The command registry: everything a user can run from the palette, find in
// a menu or bind to a key, under a stable id (`format.bold`, `go.back`,
// `daily-notes.today`). Built-in commands are AppKit actions sent down the
// responder chain; plugin commands run in their plugin.
//
// Shortcuts come in three layers (KonijnCore.Keymap): Konijn's defaults,
// plugin defaults and the user's keymap.json. A command's first active
// shortcut is its menu item's key equivalent; the others, and the
// shortcuts of commands without a menu item, are dispatched by a local key
// monitor.

public import AppKit
public import KonijnCore
import KonijnEditor

/// Where a command was started from (plugins can tell).
public enum CommandSource: String, Sendable {
    case palette, menu, hotkey, api
}

/// Where a plugin command is available (and its shortcut active).
public enum CommandWhen: String, Sendable {
    case always, vault, note, editor, planner

    /// The key context its shortcuts are bound in.
    var context: String {
        switch self {
        case .editor: "Editor"
        case .planner: "PlannerList"
        default: "Workspace"
        }
    }
}

public struct MenuPlacement: Equatable, Sendable {
    public var menu: String
    public var group: String?

    public init(menu: String, group: String?) {
        self.menu = menu
        self.group = group
    }
}

public struct Command {
    public var id: String
    public var name: String
    /// The palette prefix and the Keyboard page's group: "File", "Text", a plugin's name.
    public var category: String
    public var defaults: [String]
    /// Where its shortcuts apply (nil: everywhere).
    public var context: String?
    /// nil for built-ins.
    public var plugin: String?
    /// Listed in the command palette.
    public var palette = true
    /// Built-ins: the action sent down the responder chain (with `tag`).
    public var action: Selector?
    public var tag = 0
    // Plugin commands
    public var when: CommandWhen = .always
    public var menus: [MenuPlacement] = []
    public var enabled = true
    public var checked = false
    public var hidden = false

    /// "Format: Bold", as the palette lists it.
    public var title: String { "\(category): \(name)" }
    public var isPlugin: Bool { plugin != nil }
}

/// The text finder's actions (Edit ▸ Find).
enum FinderTag {
    static let show = NSTextFinder.Action.showFindInterface.rawValue
    static let replace = NSTextFinder.Action.showReplaceInterface.rawValue
    static let next = NSTextFinder.Action.nextMatch.rawValue
    static let previous = NSTextFinder.Action.previousMatch.rawValue
    static let useSelection = NSTextFinder.Action.setSearchString.rawValue
}

@MainActor
public final class CommandRegistry {
    public static let shared = CommandRegistry()

    public private(set) var commands: [Command] = CommandRegistry.builtins()
    /// The user's shortcuts: command id → keys (empty: none).
    public private(set) var user: [String: [String]] = Keymap.loadUser()
    public private(set) var bindings: [KeyBinding] = []
    /// Bumped on every change, so views can tell.
    public private(set) var version = 0
    /// Recently run commands, most recent first (for the palette).
    public private(set) var recent: [String] = []
    /// Called after shortcuts or commands change (menus rebuild).
    public var onChange: (() -> Void)?
    /// Runs a plugin command (and announces it to plugins).
    public var runPlugin: ((String, CommandSource) -> Void)?
    /// Every run of a built-in command is announced (plugins hear `commands:run`).
    public var onRun: ((String, CommandSource) -> Void)?
    /// Whether a plugin command's `when` holds now.
    public var whenHolds: ((CommandWhen) -> Bool) = { _ in true }

    init() {
        resolve()
    }

    public func command(_ id: String) -> Command? { commands.first { $0.id == id } }

    /// The command's active shortcuts, strongest layer's choice.
    public func hotkeys(_ id: String) -> [String] {
        bindings.filter { $0.active && $0.command == id }.map(\.keys)
    }

    public func bindings(of id: String) -> [KeyBinding] { bindings.filter { $0.command == id } }

    public func isCustomized(_ id: String) -> Bool { user[id] != nil }

    func resolve() {
        bindings = Keymap.resolve(commands.map { CommandKeys(id: $0.id, defaults: $0.defaults, context: $0.context, isPlugin: $0.isPlugin) }, user: user)
        version += 1
        rebuildKeyTable()
    }

    func apply() {
        resolve()
        onChange?()
    }

    /// Settings ▸ Keyboard: a command's shortcuts (nil: back to defaults).
    public func setHotkeys(_ id: String, _ keys: [String]?) {
        if let keys { user[id] = keys.compactMap(Shortcut.normalize) } else { user[id] = nil }
        Keymap.saveUser(user)
        apply()
    }

    public func resetAll() {
        user = [:]
        Keymap.saveUser(user)
        apply()
    }

    // MARK: Plugin commands

    private var pendingApply = false

    public func addPluginCommand(_ c: Command) {
        commands.removeAll { $0.id == c.id }
        commands.append(c)
        scheduleApply()
    }

    public func updatePluginCommand(_ id: String, _ change: (inout Command) -> Void) {
        guard let i = commands.firstIndex(where: { $0.id == id }) else { return }
        change(&commands[i])
        scheduleApply()
    }

    public func removePluginCommand(_ id: String) {
        commands.removeAll { $0.id == id && $0.isPlugin }
        scheduleApply()
    }

    public func removePlugin(_ plugin: String) {
        commands.removeAll { $0.plugin == plugin }
        scheduleApply()
    }

    func scheduleApply() {
        guard !pendingApply else { return }
        pendingApply = true
        DispatchQueue.main.async { [weak self] in
            self?.pendingApply = false
            self?.apply()
        }
    }

    // MARK: Running

    /// Run a command by id. Returns false for unknown or disabled ones.
    @discardableResult
    public func run(_ id: String, source: CommandSource = .api, sender: Any? = nil) -> Bool {
        guard let c = command(id) else { return false }
        if c.isPlugin {
            guard c.enabled, whenHolds(c.when) else { return false }
            noteRecent(id)
            runPlugin?(id, source)
            return true
        }
        guard let action = c.action else { return false }
        noteRecent(id)
        onRun?(id, source)
        let item = NSMenuItem()
        item.tag = c.tag
        if NSApp.sendAction(action, to: nil, from: sender ?? item) { return true }
        // No key window (the app isn't active, e.g. a konijn:// link from
        // another app): the main window's responder chain.
        let window = NSApp.mainWindow ?? AppServices.shared.main?.window
        if let r = window?.firstResponder, r.tryToPerform(action, with: sender ?? item) { return true }
        if let w = window, w.tryToPerform(action, with: sender ?? item) { return true }
        if let wc = window?.windowController, wc.tryToPerform(action, with: sender ?? item) { return true }
        return NSApp.tryToPerform(action, with: sender ?? item)
    }

    func noteRecent(_ id: String) {
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
        if recent.count > 8 { recent.removeLast() }
    }

    // MARK: Palette

    public struct PaletteEntry {
        public var id: String
        public var title: String
        public var name: String
        public var category: String
        public var shortcut: String?
    }

    /// The commands the palette offers, judged from `origin` — the responder
    /// that was focused when the palette opened (the note, the planner), not
    /// the palette's own search field.
    public func paletteEntries(from origin: NSResponder?) -> [PaletteEntry] {
        commands.filter { c in
            c.palette && c.enabled && !c.hidden && (c.plugin == nil || whenHolds(c.when))
                && (c.action.map { canRun($0, from: origin) } ?? true)
        }.map { c in
            PaletteEntry(id: c.id, title: c.title, name: c.name, category: c.category,
                         shortcut: hotkeys(c.id).first.map(Shortcut.display))
        }
    }

    /// Whether the responder chain starting at `origin` (else the key
    /// window's) would handle `action`, as the menus would validate it there.
    func canRun(_ action: Selector, from origin: NSResponder?) -> Bool {
        guard let origin else { return NSApp.target(forAction: action, to: nil, from: nil) != nil }
        var r: NSResponder? = origin
        while let x = r {
            if x.responds(to: action) { return validates(x, action) }
            r = x.nextResponder
        }
        if let window = (origin as? NSView)?.window ?? (origin as? NSWindow),
           let d = window.delegate as? NSObject, d.responds(to: action) {
            return true
        }
        if NSApp.responds(to: action) { return true }
        if let d = NSApp.delegate as? NSObject, d.responds(to: action) { return true }
        return false
    }

    /// The target's own menu validation (a disabled menu item is not offered).
    private func validates(_ target: NSResponder, _ action: Selector) -> Bool {
        let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
        if let v = target as? any NSMenuItemValidation { return v.validateMenuItem(item) }
        if let v = target as? any NSUserInterfaceValidations { return v.validateUserInterfaceItem(item) }
        return true
    }

    // MARK: Keys

    /// Active key → commands, for the key monitor.
    private var keyTable: [String: [Command]] = [:]

    func rebuildKeyTable() {
        keyTable = [:]
        for b in bindings where b.active {
            guard let c = command(b.command) else { continue }
            keyTable[b.keys, default: []].append(c)
        }
    }

    /// The command a key press runs in `contexts`, unless its own menu item
    /// or the text system will handle it anyway.
    func command(for keys: [String], contexts: Set<String>) -> Command? {
        for k in keys {
            guard let candidates = keyTable[k] else { continue }
            // Deepest context first: Editor/Planner before Workspace before global.
            let ranked = candidates.filter { applies($0, in: contexts) }.sorted { depth($0.context) > depth($1.context) }
            guard let c = ranked.first else { continue }
            // A menu item's own key equivalent: the menu bar handles it.
            if c.action != nil, hasMenuItem(c.id), hotkeys(c.id).first == k { return nil }
            // Text commands on their standard keys: the text system's own.
            if c.id.hasPrefix("text."), c.defaults.compactMap(Shortcut.normalize).contains(k), !isCustomized(c.id) { return nil }
            return c
        }
        return nil
    }

    func applies(_ c: Command, in contexts: Set<String>) -> Bool {
        guard let ctx = c.context else { return true }
        return ctx.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { contexts.contains(String($0)) }
    }

    /// The first stroke of a multi-stroke shortcut active in `contexts`
    /// (`cmd-k` of `cmd-k cmd-d`): the one of `keys` it is, else nil. Nil
    /// too when a shortcut of one stroke (a menu item's too) takes the key.
    func chordStart(_ keys: [String], contexts: Set<String>) -> String? {
        for k in keys where keyTable[k]?.contains(where: { applies($0, in: contexts) }) == true { return nil }
        for (binding, commands) in keyTable where binding.contains(" ") {
            let first = String(binding.prefix { $0 != " " })
            if keys.contains(first), commands.contains(where: { applies($0, in: contexts) }) { return first }
        }
        return nil
    }

    func depth(_ context: String?) -> Int {
        switch context {
        case nil: 0
        case "Workspace": 1
        default: 2
        }
    }

    /// Ids that appear in the menu bar.
    var menuIDs: Set<String> = []

    func hasMenuItem(_ id: String) -> Bool { menuIDs.contains(id) }

    // MARK: Built-ins

    static func builtins() -> [Command] {
        var out: [Command] = []
        func add(_ id: String, _ name: String, _ category: String, _ action: Selector?, _ keys: [String] = [], _ context: String? = nil, tag: Int = 0, quiet: Bool = false) {
            var c = Command(id: id, name: name, category: category, defaults: keys, context: context, plugin: nil)
            c.action = action
            c.tag = tag
            c.palette = !quiet
            out.append(c)
        }
        /// A command both platforms have (KonijnCore.AppCommands).
        func shared(_ id: String, _ action: Selector, _ context: String? = nil, tag: Int = 0) {
            guard let c = AppCommands.spec(id) else { return assertionFailure("no shared command \(id)") }
            add(c.id, c.name, c.category, action, c.defaults, context, tag: tag)
        }
        let ed = "Editor", find = "Editor || FindBar", pl = "PlannerList"
        add("app.about", "About Konijn", "App", #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
        add("app.settings", "Settings…", "App", #selector((any AppActions).showSettings(_:)), ["cmd-,"])
        add("app.hide", "Hide Konijn", "App", #selector(NSApplication.hide(_:)), ["cmd-h"])
        add("app.hide-others", "Hide Others", "App", #selector(NSApplication.hideOtherApplications(_:)), ["alt-cmd-h"])
        add("app.show-all", "Show All", "App", #selector(NSApplication.unhideAllApplications(_:)))
        add("app.quit", "Quit Konijn", "App", #selector(NSApplication.terminate(_:)), ["cmd-q"])
        shared("file.new-note", #selector((any AppActions).newNote(_:)))
        shared("file.new-folder", #selector((any AppActions).newFolder(_:)))
        shared("file.open-note", #selector((any AppActions).openNote(_:)))
        shared("file.command-palette", #selector((any AppActions).showCommandPalette(_:)))
        add("file.open-folder", "Open Folder…", "File", #selector((any AppActions).openFolder(_:)), ["cmd-shift-o"])
        add("file.close-tab", "Close Tab", "File", #selector((any AppActions).closeTab(_:)), ["cmd-w"])
        add("file.close-window", "Close Window", "File", #selector(NSWindow.performClose(_:)), ["cmd-shift-w"])
        add("file.save", "Save", "File", #selector((any AppActions).saveNote(_:)), ["cmd-s"])
        shared("file.rename", #selector((any AppActions).renameNote(_:)))
        add("file.mark-checklist", "Mark as Checklist", "File", #selector((any AppActions).toggleChecklistNote(_:)))
        add("file.reveal-in-finder", "Reveal in Finder", "File", #selector((any AppActions).revealInFinder(_:)))
        add("file.reveal-in-sidebar", "Reveal in Sidebar", "File", #selector((any AppActions).revealInSidebar(_:)), ["alt-cmd-j"])
        shared("file.move-to-trash", #selector((any AppActions).moveNoteToTrash(_:)))
        add("edit.undo", "Undo", "Edit", Selector(("undo:")), ["cmd-z"], ed)
        add("edit.redo", "Redo", "Edit", Selector(("redo:")), ["cmd-shift-z"], ed)
        add("edit.cut", "Cut", "Edit", #selector(NSText.cut(_:)), ["cmd-x"], ed)
        add("edit.copy", "Copy", "Edit", #selector(NSText.copy(_:)), ["cmd-c"], ed)
        add("edit.paste", "Paste", "Edit", #selector(NSText.paste(_:)), ["cmd-v"], ed)
        add("edit.paste-plain", "Paste and Match Style", "Edit", #selector(NSTextView.pasteAsPlainText(_:)), ["alt-cmd-shift-v"], ed)
        add("edit.delete", "Delete", "Edit", #selector(NSText.delete(_:)), [], ed)
        add("edit.select-all", "Select All", "Edit", #selector(NSText.selectAll(_:)), ["cmd-a"], ed)
        shared("edit.find", #selector(NSTextView.performTextFinderAction(_:)), find, tag: FinderTag.show)
        add("edit.find-replace", "Find and Replace…", "Edit", #selector(NSTextView.performTextFinderAction(_:)), ["alt-cmd-f"], find, tag: FinderTag.replace)
        add("edit.find-next", "Find Next", "Edit", #selector(NSTextView.performTextFinderAction(_:)), ["cmd-g"], find, tag: FinderTag.next)
        add("edit.find-previous", "Find Previous", "Edit", #selector(NSTextView.performTextFinderAction(_:)), ["cmd-shift-g"], find, tag: FinderTag.previous)
        add("edit.use-selection-for-find", "Use Selection for Find", "Edit", #selector(NSTextView.performTextFinderAction(_:)), ["cmd-e"], ed, tag: FinderTag.useSelection)
        add("edit.jump-to-selection", "Jump to Selection", "Edit", #selector(NSTextView.centerSelectionInVisibleArea(_:)), ["cmd-j"], ed)
        add("edit.upper-case", "Make Upper Case", "Edit", #selector(NSTextView.uppercaseWord(_:)), [], ed)
        add("edit.lower-case", "Make Lower Case", "Edit", #selector(NSTextView.lowercaseWord(_:)), [], ed)
        add("edit.capitalize", "Capitalize", "Edit", #selector(NSTextView.capitalizeWord(_:)), [], ed)
        add("edit.start-speaking", "Start Speaking", "Edit", #selector(NSTextView.startSpeaking(_:)), [], ed)
        add("edit.stop-speaking", "Stop Speaking", "Edit", #selector(NSTextView.stopSpeaking(_:)))
        for c in EditorCommands.edit { add(c.id, c.name, c.category, Selector((c.action)), c.defaults, ed) }
        add("edit.emoji", "Emoji & Symbols", "Edit", #selector(NSApplication.orderFrontCharacterPalette(_:)), ["ctrl-cmd-space"], ed)
        for c in EditorCommands.format { add(c.id, c.name, c.category, Selector((c.action)), c.defaults, ed) }
        for c in EditorCommands.table { add(c.id, c.name, c.category, Selector((c.action)), c.defaults, ed) }
        add("view.sidebar", "Toggle Sidebar", "View", #selector((any AppActions).toggleVaultSidebar(_:)), ["cmd-\\", "ctrl-cmd-s"])
        add("view.planner", "Planner", "View", #selector((any AppActions).togglePlanner(_:)), ["cmd-t"])
        add("view.reading", "Reading View", "View", #selector((any AppActions).toggleReadingView(_:)), ["cmd-shift-e"])
        add("view.actual-size", "Actual Size", "View", #selector((any AppActions).actualSize(_:)), ["cmd-0"])
        add("view.zoom-in", "Zoom In", "View", #selector((any AppActions).zoomIn(_:)), ["cmd-+", "cmd-="])
        add("view.zoom-out", "Zoom Out", "View", #selector((any AppActions).zoomOut(_:)), ["cmd--"])
        add("view.full-screen", "Enter Full Screen", "View", #selector(NSWindow.toggleFullScreen(_:)), ["ctrl-cmd-f"])
        shared("go.back", #selector((any AppActions).goBack(_:)))
        shared("go.forward", #selector((any AppActions).goForward(_:)))
        add("window.minimize", "Minimize", "Window", #selector(NSWindow.performMiniaturize(_:)), ["cmd-m"])
        add("window.zoom", "Zoom", "Window", #selector(NSWindow.performZoom(_:)))
        add("window.previous-tab", "Show Previous Tab", "Window", #selector((any AppActions).selectPreviousTab(_:)), ["cmd-shift-[", "ctrl-shift-tab"])
        add("window.next-tab", "Show Next Tab", "Window", #selector((any AppActions).selectNextTab(_:)), ["cmd-shift-]", "ctrl-tab"])
        for n in 1...9 {
            // (⌘1–⌘6 are the headings.)
            add("window.tab-\(n)", n == 9 ? "Show Last Tab" : "Show Tab \(n)", "Window", #selector((any AppActions).selectTabNumber(_:)), ["alt-cmd-\(n)"], tag: n, quiet: true)
        }
        add("window.bring-all-to-front", "Bring All to Front", "Window", #selector(NSApplication.arrangeInFront(_:)))
        add("help.konijn-help", "Konijn Help", "Help", #selector((any AppActions).showKonijnHelp(_:)))
        add("planner.toggle-done", "Mark Done", "Planner", #selector((any AppActions).plannerToggleDone(_:)), ["space"], pl, quiet: true)
        add("planner.open-task", "Show in Note", "Planner", #selector((any AppActions).plannerOpenTask(_:)), ["enter"], pl, quiet: true)
        add("planner.next-day", "Plan for Next Day", "Planner", #selector((any AppActions).plannerNextDay(_:)), ["ctrl-]"], pl, quiet: true)
        add("planner.previous-day", "Plan for Previous Day", "Planner", #selector((any AppActions).plannerPreviousDay(_:)), ["ctrl-["], pl, quiet: true)
        add("planner.unplan", "Unplan", "Planner", #selector((any AppActions).plannerUnplan(_:)), ["backspace", "delete"], pl, quiet: true)
        add("planner.close", "Close Planner", "Planner", #selector((any AppActions).togglePlanner(_:)), ["escape"], "PlannerList || PlannerFilter", quiet: true)
        // Text editing: the text system's own actions.
        let text: [(String, String, String, [String])] = [
            ("move-left", "Move Left", "moveLeft:", ["left", "ctrl-b"]),
            ("move-right", "Move Right", "moveRight:", ["right", "ctrl-f"]),
            ("move-up", "Move Up", "moveUp:", ["up", "ctrl-p"]),
            ("move-down", "Move Down", "moveDown:", ["down", "ctrl-n"]),
            ("move-word-left", "Move Word Left", "moveWordLeft:", ["alt-left"]),
            ("move-word-right", "Move Word Right", "moveWordRight:", ["alt-right"]),
            ("move-line-start", "Move to Line Start", "moveToBeginningOfLine:", ["cmd-left", "home", "ctrl-a"]),
            ("move-line-end", "Move to Line End", "moveToEndOfLine:", ["cmd-right", "end", "ctrl-e"]),
            ("move-doc-start", "Move to Start", "moveToBeginningOfDocument:", ["cmd-up"]),
            ("move-doc-end", "Move to End", "moveToEndOfDocument:", ["cmd-down"]),
            ("page-up", "Page Up", "pageUp:", ["pageup"]),
            ("page-down", "Page Down", "pageDown:", ["pagedown"]),
            ("select-left", "Select Left", "moveLeftAndModifySelection:", ["shift-left"]),
            ("select-right", "Select Right", "moveRightAndModifySelection:", ["shift-right"]),
            ("select-up", "Select Up", "moveUpAndModifySelection:", ["shift-up"]),
            ("select-down", "Select Down", "moveDownAndModifySelection:", ["shift-down"]),
            ("select-word-left", "Select Word Left", "moveWordLeftAndModifySelection:", ["alt-shift-left"]),
            ("select-word-right", "Select Word Right", "moveWordRightAndModifySelection:", ["alt-shift-right"]),
            ("select-line-start", "Select to Line Start", "moveToBeginningOfLineAndModifySelection:", ["cmd-shift-left", "shift-home"]),
            ("select-line-end", "Select to Line End", "moveToEndOfLineAndModifySelection:", ["cmd-shift-right", "shift-end"]),
            ("select-doc-start", "Select to Start", "moveToBeginningOfDocumentAndModifySelection:", ["cmd-shift-up"]),
            ("select-doc-end", "Select to End", "moveToEndOfDocumentAndModifySelection:", ["cmd-shift-down"]),
            ("select-page-up", "Select Page Up", "pageUpAndModifySelection:", ["shift-pageup"]),
            ("select-page-down", "Select Page Down", "pageDownAndModifySelection:", ["shift-pagedown"]),
            ("delete-backward", "Delete Backward", "deleteBackward:", ["backspace", "shift-backspace", "ctrl-h"]),
            ("delete-forward", "Delete Forward", "deleteForward:", ["delete", "ctrl-d"]),
            ("delete-word-left", "Delete Word Backward", "deleteWordBackward:", ["alt-backspace"]),
            ("delete-word-right", "Delete Word Forward", "deleteWordForward:", ["alt-delete"]),
            ("delete-to-line-start", "Delete to Line Start", "deleteToBeginningOfLine:", ["cmd-backspace"]),
            ("delete-to-line-end", "Delete to Line End", "deleteToEndOfLine:", ["cmd-delete", "ctrl-k"]),
            ("newline", "New Line", "insertNewline:", ["enter"]),
            ("soft-newline", "Line Break", "insertLineBreak:", ["shift-enter"]),
            ("indent", "Indent", "insertTab:", ["tab"]),
            ("outdent", "Outdent", "insertBacktab:", ["shift-tab"]),
            ("cancel", "Cancel", "cancelOperation:", ["escape"]),
        ]
        for (id, name, sel, keys) in text {
            add("text.\(id)", name, "Text", Selector((sel)), keys, ed, quiet: true)
        }
        return out
    }
}

/// Actions the app's controllers implement; declared here so menus and the
/// registry can name them.
@MainActor @objc public protocol AppActions {
    @objc optional func showSettings(_ sender: Any?)
    @objc optional func newNote(_ sender: Any?)
    @objc optional func newFolder(_ sender: Any?)
    @objc optional func openNote(_ sender: Any?)
    @objc optional func showCommandPalette(_ sender: Any?)
    @objc optional func openFolder(_ sender: Any?)
    @objc optional func saveNote(_ sender: Any?)
    @objc optional func renameNote(_ sender: Any?)
    @objc optional func toggleChecklistNote(_ sender: Any?)
    @objc optional func revealInFinder(_ sender: Any?)
    @objc optional func revealInSidebar(_ sender: Any?)
    @objc optional func toggleVaultSidebar(_ sender: Any?)
    @objc optional func moveNoteToTrash(_ sender: Any?)
    @objc optional func togglePlanner(_ sender: Any?)
    @objc optional func toggleReadingView(_ sender: Any?)
    @objc optional func actualSize(_ sender: Any?)
    @objc optional func zoomIn(_ sender: Any?)
    @objc optional func zoomOut(_ sender: Any?)
    @objc optional func goBack(_ sender: Any?)
    @objc optional func goForward(_ sender: Any?)
    @objc optional func closeTab(_ sender: Any?)
    @objc optional func selectNextTab(_ sender: Any?)
    @objc optional func selectPreviousTab(_ sender: Any?)
    @objc optional func selectTabNumber(_ sender: Any?)
    @objc optional func showKonijnHelp(_ sender: Any?)
    @objc optional func plannerToggleDone(_ sender: Any?)
    @objc optional func plannerOpenTask(_ sender: Any?)
    @objc optional func plannerNextDay(_ sender: Any?)
    @objc optional func plannerPreviousDay(_ sender: Any?)
    @objc optional func plannerUnplan(_ sender: Any?)
}

// MARK: - Keys and AppKit

extension KeyStroke {
    /// The menu key equivalent: characters and modifier mask.
    var menuEquivalent: (String, NSEvent.ModifierFlags)? {
        var mods: NSEvent.ModifierFlags = []
        if command { mods.insert(.command) }
        if option { mods.insert(.option) }
        if control { mods.insert(.control) }
        if shift { mods.insert(.shift) }
        if function { mods.insert(.function) }
        let ch: String
        switch key {
        case "enter": ch = "\r"
        case "escape": ch = "\u{1b}"
        case "backspace": ch = "\u{8}"
        case "delete": ch = String(UnicodeScalar(NSDeleteFunctionKey)!)
        case "tab": ch = "\t"
        case "space": ch = " "
        case "left": ch = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        case "right": ch = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        case "up": ch = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        case "down": ch = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        case "home": ch = String(UnicodeScalar(NSHomeFunctionKey)!)
        case "end": ch = String(UnicodeScalar(NSEndFunctionKey)!)
        case "pageup": ch = String(UnicodeScalar(NSPageUpFunctionKey)!)
        case "pagedown": ch = String(UnicodeScalar(NSPageDownFunctionKey)!)
        default:
            if isFunctionKey, let n = Int(key.dropFirst()), (1...35).contains(n) {
                ch = String(UnicodeScalar(NSF1FunctionKey + n - 1)!)
                mods.remove(.function)
            } else if key.count == 1 {
                ch = key
            } else {
                return nil
            }
        }
        return (ch, mods)
    }

    /// The ways a key press can be written: with the unshifted key and shift
    /// (`cmd-shift-=`) and with the shifted character (`cmd-+`).
    static func candidates(_ event: NSEvent) -> [String] {
        let f = event.modifierFlags
        var base = KeyStroke(key: "")
        base.command = f.contains(.command)
        base.option = f.contains(.option)
        base.control = f.contains(.control)
        base.shift = f.contains(.shift)
        let named: [UInt16: String] = [
            36: "enter", 76: "enter", 48: "tab", 49: "space", 51: "backspace", 53: "escape", 117: "delete",
            115: "home", 119: "end", 116: "pageup", 121: "pagedown",
            123: "left", 124: "right", 125: "down", 126: "up",
            122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6", 98: "f7", 100: "f8", 101: "f9", 109: "f10", 103: "f11", 111: "f12",
            105: "f13", 107: "f14", 113: "f15", 106: "f16", 64: "f17", 79: "f18", 80: "f19", 90: "f20",
        ]
        if let n = named[event.keyCode] {
            // These keys carry the function flag of their own: fn isn't
            // told apart on them.
            var k = base
            k.key = n
            return [k.description]
        }
        // fn (or 🌐) held with a character key.
        base.function = f.contains(.function)
        var out: [String] = []
        if let plain = event.characters(byApplyingModifiers: [])?.lowercased(), plain.count == 1 {
            var k = base
            k.key = plain
            out.append(k.description)
        }
        if base.shift, let shifted = event.charactersIgnoringModifiers, shifted.count == 1, shifted.lowercased() != shifted || !shifted.first!.isLetter {
            var k = base
            k.shift = false
            k.key = shifted.lowercased()
            if !out.contains(k.description) { out.append(k.description) }
        }
        return out
    }
}
#endif
