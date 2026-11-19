// What plugins ask of the app. The app (KonijnUI) implements
// `PluginHostApp`; `PluginManager` calls it on the main actor, only ever
// from inside its own methods, and carries out every plugin request through
// it the way the user's own actions are carried out.
//
// Positions and ranges are UTF-16 offsets into the editor's text (NSString
// coordinates). URLs are absolute file URLs inside the open vault.

public import Foundation

/// The workspace as plugins see it (`app.workspace`).
public struct PluginWorkspaceState: Sendable, Equatable {
    /// The open vault's folder (nil: none).
    public var vaultRoot: URL?
    /// The vault's name, shown to plugins (`VaultInfo.name`).
    public var vaultName: String
    public var plannerVisible: Bool
    public var sidebarVisible: Bool
    /// Notes in Back/Forward order and where the current one is.
    public var history: [URL]
    public var historyIndex: Int

    public init(vaultRoot: URL?, vaultName: String = "", plannerVisible: Bool = false, sidebarVisible: Bool = true,
                history: [URL] = [], historyIndex: Int = 0) {
        self.vaultRoot = vaultRoot
        self.vaultName = vaultName
        self.plannerVisible = plannerVisible
        self.sidebarVisible = sidebarVisible
        self.history = history
        self.historyIndex = historyIndex
    }
}

/// The main window's editor as plugins see it (`app.editor`), without its text.
public struct PluginEditorState: Sendable, Equatable {
    /// The open note (nil: none).
    public var note: URL?
    /// Changes whenever the text does.
    public var version: Int
    /// The selection, UTF-16 offsets; `head` is the caret.
    public var anchor: Int
    public var head: Int
    public var focused: Bool
    /// Unsaved changes.
    public var dirty: Bool
    /// Reading view rather than editing.
    public var reading: Bool

    public init(note: URL?, version: Int = 0, anchor: Int = 0, head: Int = 0, focused: Bool = false, dirty: Bool = false, reading: Bool = false) {
        self.note = note
        self.version = version
        self.anchor = anchor
        self.head = head
        self.focused = focused
        self.dirty = dirty
        self.reading = reading
    }
}

/// Replace `range` (UTF-16, in the current text) with `text`.
public struct PluginTextEdit: Sendable, Equatable {
    public var range: Range<Int>
    public var text: String

    public init(range: Range<Int>, text: String) {
        self.range = range
        self.text = text
    }
}

/// Where a plugin command is available (and its shortcut active).
public enum PluginWhen: String, Sendable, CaseIterable {
    case always, vault, note, editor, planner

    /// The key context its shortcuts are bound in: commands available
    /// anywhere bind in `Workspace`, below text fields.
    public var context: String {
        switch self {
        case .editor: "Editor"
        case .planner: "PlannerList"
        default: "Workspace"
        }
    }
}

/// Where a command was started from (`CommandContext.source`).
public enum PluginCommandSource: String, Sendable {
    case palette, menu, hotkey, api
}

/// A plugin command's place in the menu bar.
public struct PluginMenuPlacement: Sendable, Equatable {
    /// `File`, `Edit`, `Format`, `View`, `Go`, `Window`, `Help` or `Plugins`
    /// (the plugin's submenu of a Plugins menu).
    public var menu: String
    /// Commands with the same group sit together, between separators.
    public var group: String?

    public init(menu: String, group: String?) {
        self.menu = menu
        self.group = group
    }
}

/// A command a plugin registered, with its current state.
public struct PluginCommand: Sendable, Equatable {
    /// The plugin's id.
    public var plugin: String
    /// Its category in the palette and on the Keyboard page.
    public var pluginName: String
    /// The full id, `<plugin>.<id>`.
    public var id: String
    public var name: String
    /// Default shortcuts (Plugin layer).
    public var hotkeys: [String]
    public var when: PluginWhen
    public var menus: [PluginMenuPlacement]
    /// Not in the palette or on the iOS bar, nor offered to Shortcuts: its
    /// menu items and shortcuts only.
    public var hidden: Bool
    /// An SF Symbol for it where commands show as buttons (the iOS bar).
    public var icon: String?
    public var enabled = true
    /// A checkmark in its menu items.
    public var checked = false

    public init(plugin: String, pluginName: String, id: String, name: String, hotkeys: [String] = [], when: PluginWhen = .always,
                menus: [PluginMenuPlacement] = [], hidden: Bool = false, icon: String? = nil, enabled: Bool = true, checked: Bool = false) {
        self.plugin = plugin
        self.pluginName = pluginName
        self.id = id
        self.name = name
        self.hotkeys = hotkeys
        self.when = when
        self.menus = menus
        self.hidden = hidden
        self.icon = icon
        self.enabled = enabled
        self.checked = checked
    }
}

/// A command as `app.commands.list()` shows it.
public struct PluginCommandInfo: Sendable, Equatable {
    public var id: String
    public var name: String
    /// `konijn` for built-in commands, else the plugin's id.
    public var owner: String
    /// Its active shortcuts.
    public var hotkeys: [String]
    /// `always` for built-in commands.
    public var when: String

    public init(id: String, name: String, owner: String, hotkeys: [String], when: String = "always") {
        self.id = id
        self.name = name
        self.owner = owner
        self.hotkeys = hotkeys
        self.when = when
    }

    var json: JSONValue {
        ["id": .string(id), "name": .string(name), "owner": .string(owner), "hotkeys": .strings(hotkeys), "when": .string(when)]
    }
}

/// One row of `app.ui.pick`.
public struct PluginPickItem: Sendable, Equatable {
    public var title: String
    /// Smaller text on the right (`""`: none).
    public var detail: String

    public init(title: String, detail: String = "") {
        self.title = title
        self.detail = detail
    }
}

/// `app.ui.confirm`: a native alert on the main window.
public struct PluginConfirmation: Sendable, Equatable {
    public var title: String
    public var message: String?
    /// The default button's title (`OK`).
    public var confirm: String
    public var cancel: String
    /// Critical style.
    public var destructive: Bool

    public init(title: String, message: String? = nil, confirm: String = "OK", cancel: String = "Cancel", destructive: Bool = false) {
        self.title = title
        self.message = message
        self.confirm = confirm
        self.cancel = cancel
        self.destructive = destructive
    }
}

/// A failure the app reports back to a plugin (`vault.rename`).
public struct PluginAppError: Error, Sendable, Equatable, LocalizedError {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// Everything plugins ask of the app. Implemented by the app on the main
/// actor; `PluginManager` calls it, and after every change it makes it reads
/// the state back (`workspaceState`, `editorState`), so implementations only
/// have to do what each method says.
@MainActor
public protocol PluginHostApp: AnyObject {
    // MARK: App

    /// `CFBundleShortVersionString`, e.g. `0.2.0` (`app.version`).
    var appVersion: String { get }
    /// The effective appearance is dark (`app.system.dark`).
    var isDarkAppearance: Bool { get }

    // MARK: Reading the state

    var workspaceState: PluginWorkspaceState { get }
    var editorState: PluginEditorState { get }
    /// The open note's text as in the editor, unsaved typing included
    /// (`""` without a note). Read only when `editorState.version` or the
    /// note changed.
    var editorText: String { get }

    // MARK: Workspace

    /// Rescan the vault's tree now (after a plugin created files).
    func rescanVault()
    /// Open a note in the main editor, as clicking it in the sidebar does.
    func openNote(_ url: URL)
    /// Reading view on or off.
    func setReadingMode(_ reading: Bool)
    /// Put the caret at the start of `line` (zero-based) and scroll it into view.
    func revealLine(_ line: Int)
    /// Focus the inline title (as File ▸ Rename does).
    func focusTitle()
    func goBack()
    func goForward()
    func setPlannerVisible(_ visible: Bool)
    /// Show the planner with `day` (`YYYY-MM-DD`, valid) among the days it
    /// shows (`app.planner.show(day)`); nothing where there is no planner.
    func showPlanner(day: String)
    func setSidebarVisible(_ visible: Bool)
    /// Select the note or folder in the sidebar, expanding folders above it.
    func revealInSidebar(_ url: URL)
    /// Open another vault (an existing folder).
    func openVault(_ url: URL)
    /// Rename or move a note or folder the way the sidebar does: save the
    /// open note first, create the target's folders, update `[[links]]` when
    /// asked, let an open note follow. Throw `PluginAppError` with the
    /// message for the plugin ("no such file", "a file with that name
    /// already exists").
    func movePath(_ from: URL, to: URL, updateLinks: Bool) throws
    /// Move to the Trash the way File ▸ Move to Trash does (an open note is
    /// saved, closed and the next one shown). Throw `PluginAppError` with
    /// the message for the plugin if it can't be moved.
    func trashPath(_ url: URL) throws
    /// A plugin wrote, created, renamed or trashed these files: refresh the
    /// planner, poke the Reminders sync, tell Dataview, as after a save.
    func pluginChangedFiles(_ urls: [URL])

    // MARK: Editor

    /// Apply edits to the open note as one undo step (in reading view too),
    /// mapping the selection through them. The edits are sorted, don't
    /// overlap and lie within the text. Return false if the note can't be
    /// edited (read-only).
    func applyEdits(_ edits: [PluginTextEdit], reveal: Bool) -> Bool
    /// Replace the open note's whole text as one undo step that keeps the
    /// caret nearby (a plugin wrote the open note). False if it can't.
    func replaceEditorText(_ text: String) -> Bool
    /// Select (UTF-16 offsets, valid in the current text) and, if asked,
    /// scroll the caret into view.
    func setEditorSelection(anchor: Int, head: Int, reveal: Bool)
    /// Scroll an offset into view without moving the caret (centred, or the
    /// nearest edge).
    func scrollEditor(toOffset offset: Int, center: Bool)
    /// Give the editor keyboard focus.
    func focusEditor()
    /// Save the open note now.
    func saveNote()

    // MARK: Interface

    /// A short message at the bottom of the main window.
    func showNotice(_ message: String, timeout: TimeInterval)
    /// The list picker (like ⌘O) with `items`, `selected` highlighted;
    /// the chosen index, or nil if dismissed.
    func pick(_ items: [PluginPickItem], placeholder: String, selected: Int) async -> Int?
    /// One line of text in the same panel; nil if dismissed.
    func prompt(title: String?, placeholder: String, value: String?) async -> String?
    /// A native alert sheet; true for the confirm button.
    func confirm(_ confirmation: PluginConfirmation) async -> Bool

    // MARK: Commands

    /// Add (or replace, by id) a plugin command in the command registry:
    /// category `pluginName`, default shortcuts `hotkeys` in the key context
    /// `when.context`, palette unless `hidden`, menu items at `menus`.
    func addPluginCommand(_ command: PluginCommand)
    /// A plugin command's name, enabled state or checkmark changed.
    func updatePluginCommand(_ command: PluginCommand)
    func removePluginCommand(_ id: String)
    /// Remove every command of a plugin (it stopped).
    func removePluginCommands(plugin: String)
    /// Run a built-in command by id (as the palette does), announcing it
    /// with `PluginManager.commandRan(id, source: .api)` if it runs. False
    /// if there is no such command.
    func runBuiltinCommand(_ id: String) -> Bool
    /// Every command of the registry, built-in and plugin, with its active shortcuts.
    var commandInfos: [PluginCommandInfo] { get }
    /// Every active shortcut, weakest layer first (the registry's resolved
    /// bindings that are active), with its command's key context.
    var activeShortcuts: [PluginShortcut] { get }

    // MARK: System

    /// Open a URL in its default app (`app.system.openUrl`).
    func openExternalURL(_ url: String)
    func revealInFinder(_ url: URL)
    func readClipboard() -> String
    func writeClipboard(_ text: String)
}
