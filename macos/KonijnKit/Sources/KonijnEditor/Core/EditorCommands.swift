// The editor's own commands, for both platforms: their ids, names, default
// shortcuts and the edit each one makes. The Mac's command registry lists
// them (with `action`, the selector the text view implements); on iOS they
// become key commands and the keyboard bar's buttons.

import Foundation

public struct EditorCommand: Sendable {
    public var id: String
    public var name: String
    /// "Format", "Edit" or "Table": the palette prefix and the menu.
    public var category: String
    public var defaults: [String]
    /// The text view's action on the Mac (`toggleBold:`).
    public var action: String
    /// Only in a table (the Mac's context menu, iOS's edit menu).
    public var inTable: Bool
    public var make: @Sendable (TextModel, EditOptions) -> EditPlan

    init(_ id: String, _ name: String, _ category: String, _ action: String, _ defaults: [String] = [],
         inTable: Bool = false, _ make: @escaping @Sendable (TextModel, EditOptions) -> EditPlan) {
        self.id = id
        self.name = name
        self.category = category
        self.defaults = defaults
        self.action = action
        self.inTable = inTable
        self.make = make
    }
}

public enum EditorCommands {
    /// Edit ▸ the line commands.
    public static let edit: [EditorCommand] = [
        EditorCommand("edit.move-line-up", "Move Line Up", "Edit", "moveLineUp:", ["alt-up"]) { m, _ in m.moveLineUp() },
        EditorCommand("edit.move-line-down", "Move Line Down", "Edit", "moveLineDown:", ["alt-down"]) { m, _ in m.moveLineDown() },
        EditorCommand("edit.duplicate-line", "Duplicate Line", "Edit", "duplicateLine:", ["cmd-shift-d"]) { m, _ in m.duplicateLine() },
        EditorCommand("edit.delete-line", "Delete Line", "Edit", "deleteLine:", ["cmd-shift-k"]) { m, _ in m.deleteLine() },
        EditorCommand("outline.move-up", "Move Block Up", "Edit", "moveBlockUp:", ["alt-cmd-up"]) { m, _ in m.moveBlockUp() },
        EditorCommand("outline.move-down", "Move Block Down", "Edit", "moveBlockDown:", ["alt-cmd-down"]) { m, _ in m.moveBlockDown() },
        EditorCommand("outline.previous-block", "Previous Block", "Outline", "selectPreviousBlock:") { m, _ in m.stepBlock(-1) },
        EditorCommand("outline.next-block", "Next Block", "Outline", "selectNextBlock:") { m, _ in m.stepBlock(1) },
    ]

    /// The Format menu.
    public static let format: [EditorCommand] = [
        EditorCommand("format.bold", "Bold", "Format", "toggleBold:", ["cmd-b"]) { m, _ in m.bold() },
        EditorCommand("format.italic", "Italic", "Format", "toggleItalic:", ["cmd-i"]) { m, _ in m.italic() },
        EditorCommand("format.strikethrough", "Strikethrough", "Format", "toggleStrikethrough:", ["cmd-shift-x"]) { m, _ in m.strikethrough() },
        EditorCommand("format.highlight", "Highlight", "Format", "toggleHighlight:", ["cmd-shift-h"]) { m, _ in m.highlight() },
        EditorCommand("format.code", "Inline Code", "Format", "toggleInlineCode:", ["cmd-shift-c"]) { m, _ in m.inlineCode() },
        EditorCommand("format.link", "Link", "Format", "insertMarkdownLink:", ["cmd-k"]) { m, _ in m.insertLink() },
        EditorCommand("format.toggle-task", "Toggle Checklist", "Format", "toggleChecklist:", ["cmd-l", "cmd-enter"]) { m, o in m.toggleTask(options: o) },
        EditorCommand("format.list", "Bulleted List", "Format", "toggleBulletList:") { m, _ in m.toggleList() },
        EditorCommand("format.insert-table", "Insert Table", "Format", "insertMarkdownTable:") { m, _ in m.insertTable() },
        EditorCommand("outline.convert", "Convert to Outline", "Format", "convertToOutline:") { m, _ in m.convertToOutline() },
        EditorCommand("format.body", "Body Text", "Format", "setBodyText:") { m, _ in m.setHeading(0) },
    ] + (1...6).map { n in
        EditorCommand("format.heading-\(n)", "Heading \(n)", "Format", "setHeading\(n):", ["cmd-\(n)"]) { m, _ in m.setHeading(n) }
    }

    /// Table editing, offered in a table.
    public static let table: [EditorCommand] = [
        EditorCommand("table.add-row", "Add Row Below", "Table", "tableAddRow:", inTable: true) { m, _ in m.tableAddRow() },
        EditorCommand("table.delete-row", "Delete Row", "Table", "tableDeleteRow:", inTable: true) { m, _ in m.tableDeleteRow() },
        EditorCommand("table.add-column", "Add Column After", "Table", "tableAddColumn:", inTable: true) { m, _ in m.tableAddColumn() },
        EditorCommand("table.delete-column", "Delete Column", "Table", "tableDeleteColumn:", inTable: true) { m, _ in m.tableDeleteColumn() },
    ]

    public static let all: [EditorCommand] = edit + format + table

    public static func command(_ id: String) -> EditorCommand? { all.first { $0.id == id } }

    /// Folding and focus: they change what shows, not the text.
    public static let view: [ViewCommand] = [
        ViewCommand("outline.fold", "Fold", "foldBlock:", ["ctrl-cmd-left"], .fold),
        ViewCommand("outline.unfold", "Unfold", "unfoldBlock:", ["ctrl-cmd-right"], .unfold),
        ViewCommand("outline.fold-all", "Fold All", "foldAllBlocks:", [], .foldAll),
        ViewCommand("outline.unfold-all", "Unfold All", "unfoldAllBlocks:", [], .unfoldAll),
        ViewCommand("outline.focus", "Focus In", "focusInBlock:", ["ctrl-cmd-down"], .focusIn),
        ViewCommand("outline.unfocus", "Focus Out", "focusOutBlock:", ["ctrl-cmd-up"], .focusOut),
    ]

    public static func viewCommand(_ id: String) -> ViewCommand? { view.first { $0.id == id } }
}

/// A command that changes what the editor shows (folding, focus).
public struct ViewCommand: Sendable {
    public enum Kind: Sendable { case fold, unfold, foldAll, unfoldAll, focusIn, focusOut }
    public var id: String
    public var name: String
    /// The text view's action on the Mac.
    public var action: String
    public var defaults: [String]
    public var kind: Kind

    init(_ id: String, _ name: String, _ action: String, _ defaults: [String], _ kind: Kind) {
        self.id = id
        self.name = name
        self.action = action
        self.defaults = defaults
        self.kind = kind
    }
}
