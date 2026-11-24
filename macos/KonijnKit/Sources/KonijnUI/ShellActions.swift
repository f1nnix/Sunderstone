#if os(macOS)
// The shell's commands: the core lists them (menus, palette, keys) and the
// Mac carries them out natively, as AppKit actions sent down the responder
// chain — the text view's editing, the clipboard, find, the window's and
// the app's own actions.

public import AppKit
import KonijnEditor

/// Actions the app delegate implements; declared so menus can name them.
@MainActor @objc public protocol AppActions {
    @objc optional func showSettings(_ sender: Any?)
    @objc optional func openFolder(_ sender: Any?)
    @objc optional func showKonijnHelp(_ sender: Any?)
    @objc optional func runCoreCommand(_ sender: Any?)
}

@MainActor
enum ShellActions {
    struct Action {
        var selector: Selector
        var tag = 0
    }

    /// The action of a shell-owned command id.
    static func action(_ id: String) -> Action? {
        if let a = table[id] { return a }
        if let c = EditorCommands.command(id) { return Action(selector: Selector((c.action))) }
        if let v = EditorCommands.viewCommand(id) { return Action(selector: Selector((v.action))) }
        if id.hasPrefix("text."), let sel = text[String(id.dropFirst(5))] { return Action(selector: Selector((sel))) }
        return nil
    }

    /// Run a shell command: through the key window's responder chain, else
    /// the main window's (a link or an intent while another app is in front).
    @discardableResult
    static func perform(_ id: String) -> Bool {
        guard let a = action(id) else { return false }
        if a.selector == #selector(NSApplication.terminate(_:)) {
            AppDelegate.terminateSoon()
            return true
        }
        let item = NSMenuItem()
        item.tag = a.tag
        if NSApp.sendAction(a.selector, to: nil, from: item) { return true }
        let window = NSApp.mainWindow ?? NSApp.orderedWindows.first { $0.windowController is NoteWindowController }
        if let r = window?.firstResponder, r.tryToPerform(a.selector, with: item) { return true }
        if let w = window, w.tryToPerform(a.selector, with: item) { return true }
        return NSApp.tryToPerform(a.selector, with: item)
    }

    static let table: [String: Action] = [
        "app.about": Action(selector: #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
        "app.settings": Action(selector: #selector((any AppActions).showSettings(_:))),
        "app.hide": Action(selector: #selector(NSApplication.hide(_:))),
        "app.hide-others": Action(selector: #selector(NSApplication.hideOtherApplications(_:))),
        "app.show-all": Action(selector: #selector(NSApplication.unhideAllApplications(_:))),
        "app.quit": Action(selector: #selector(NSApplication.terminate(_:))),
        "file.open-folder": Action(selector: #selector((any AppActions).openFolder(_:))),
        "edit.undo": Action(selector: Selector(("undo:"))),
        "edit.redo": Action(selector: Selector(("redo:"))),
        "edit.cut": Action(selector: #selector(NSText.cut(_:))),
        "edit.copy": Action(selector: #selector(NSText.copy(_:))),
        "edit.paste": Action(selector: #selector(NSText.paste(_:))),
        "edit.paste-plain": Action(selector: #selector(NSTextView.pasteAsPlainText(_:))),
        "edit.delete": Action(selector: #selector(NSText.delete(_:))),
        "edit.select-all": Action(selector: #selector(NSText.selectAll(_:))),
        "edit.find": Action(selector: #selector(NSTextView.performTextFinderAction(_:)), tag: NSTextFinder.Action.showFindInterface.rawValue),
        "edit.find-replace": Action(selector: #selector(NSTextView.performTextFinderAction(_:)), tag: NSTextFinder.Action.showReplaceInterface.rawValue),
        "edit.find-next": Action(selector: #selector(NSTextView.performTextFinderAction(_:)), tag: NSTextFinder.Action.nextMatch.rawValue),
        "edit.find-previous": Action(selector: #selector(NSTextView.performTextFinderAction(_:)), tag: NSTextFinder.Action.previousMatch.rawValue),
        "edit.use-selection-for-find": Action(selector: #selector(NSTextView.performTextFinderAction(_:)), tag: NSTextFinder.Action.setSearchString.rawValue),
        "edit.jump-to-selection": Action(selector: #selector(NSTextView.centerSelectionInVisibleArea(_:))),
        "edit.upper-case": Action(selector: #selector(NSTextView.uppercaseWord(_:))),
        "edit.lower-case": Action(selector: #selector(NSTextView.lowercaseWord(_:))),
        "edit.capitalize": Action(selector: #selector(NSTextView.capitalizeWord(_:))),
        "edit.start-speaking": Action(selector: #selector(NSTextView.startSpeaking(_:))),
        "edit.stop-speaking": Action(selector: #selector(NSTextView.stopSpeaking(_:))),
        "edit.emoji": Action(selector: #selector(NSApplication.orderFrontCharacterPalette(_:))),
        "view.full-screen": Action(selector: #selector(NSWindow.toggleFullScreen(_:))),
        "window.minimize": Action(selector: #selector(NSWindow.performMiniaturize(_:))),
        "window.zoom": Action(selector: #selector(NSWindow.performZoom(_:))),
        "window.bring-all-to-front": Action(selector: #selector(NSApplication.arrangeInFront(_:))),
        "help.konijn-help": Action(selector: #selector((any AppActions).showKonijnHelp(_:))),
    ]

    /// Core commands whose menu items are AppKit's own: the native tab bar
    /// switches tabs itself (and AppKit adds no second pair of items), the
    /// core hears it as the new key window.
    static let nativeMenuActions: [String: Selector] = [
        "window.previous-tab": #selector(NSWindow.selectPreviousTab(_:)),
        "window.next-tab": #selector(NSWindow.selectNextTab(_:)),
    ]

    /// `text.<id>`: the text system's own actions.
    static let text: [String: String] = [
        "move-left": "moveLeft:", "move-right": "moveRight:", "move-up": "moveUp:", "move-down": "moveDown:",
        "move-word-left": "moveWordLeft:", "move-word-right": "moveWordRight:",
        "move-line-start": "moveToBeginningOfLine:", "move-line-end": "moveToEndOfLine:",
        "move-doc-start": "moveToBeginningOfDocument:", "move-doc-end": "moveToEndOfDocument:",
        "page-up": "pageUp:", "page-down": "pageDown:",
        "select-left": "moveLeftAndModifySelection:", "select-right": "moveRightAndModifySelection:",
        "select-up": "moveUpAndModifySelection:", "select-down": "moveDownAndModifySelection:",
        "select-word-left": "moveWordLeftAndModifySelection:", "select-word-right": "moveWordRightAndModifySelection:",
        "select-line-start": "moveToBeginningOfLineAndModifySelection:", "select-line-end": "moveToEndOfLineAndModifySelection:",
        "select-doc-start": "moveToBeginningOfDocumentAndModifySelection:", "select-doc-end": "moveToEndOfDocumentAndModifySelection:",
        "select-page-up": "pageUpAndModifySelection:", "select-page-down": "pageDownAndModifySelection:",
        "delete-backward": "deleteBackward:", "delete-forward": "deleteForward:",
        "delete-word-left": "deleteWordBackward:", "delete-word-right": "deleteWordForward:",
        "delete-to-line-start": "deleteToBeginningOfLine:", "delete-to-line-end": "deleteToEndOfLine:",
        "newline": "insertNewline:", "soft-newline": "insertLineBreak:",
        "indent": "insertTab:", "outdent": "insertBacktab:", "cancel": "cancelOperation:",
    ]
}
#endif
