// The app's commands that both platforms have: ids, names and default
// shortcuts, written once. (The editor's own are KonijnEditor's
// EditorCommands.) The Mac's registry adds its menus' actions; iOS runs
// them from the palette, its keyboard shortcuts and the iPad menu bar.

public struct CommandSpec: Sendable {
    public var id: String
    public var name: String
    public var category: String
    public var defaults: [String]
    /// Its SF Symbol, for buttons (iOS's toolbar).
    public var icon: String?

    public init(_ id: String, _ name: String, _ category: String, _ defaults: [String] = [], icon: String? = nil) {
        self.id = id
        self.name = name
        self.category = category
        self.defaults = defaults
        self.icon = icon
    }

    /// "File: New Note", as the palette lists it.
    public var title: String { "\(category): \(name)" }
}

public enum AppCommands {
    public static let all: [CommandSpec] = [
        CommandSpec("file.new-note", "New Note", "File", ["cmd-n"], icon: "square.and.pencil"),
        CommandSpec("file.new-folder", "New Folder", "File", ["cmd-shift-n"], icon: "folder.badge.plus"),
        CommandSpec("file.open-note", "Open Note…", "File", ["cmd-o"], icon: "doc.text.magnifyingglass"),
        CommandSpec("file.command-palette", "Command Palette…", "File", ["cmd-p", "cmd-shift-p"], icon: "command"),
        CommandSpec("file.rename", "Rename…", "File", ["f2"], icon: "pencil"),
        CommandSpec("file.move-to-trash", "Move to Trash", "File", icon: "trash"),
        CommandSpec("edit.find", "Find…", "Edit", ["cmd-f"], icon: "text.magnifyingglass"),
        CommandSpec("go.back", "Back", "Go", ["cmd-["], icon: "chevron.backward"),
        CommandSpec("go.forward", "Forward", "Go", ["cmd-]"], icon: "chevron.forward"),
    ]

    public static func spec(_ id: String) -> CommandSpec? { all.first { $0.id == id } }
}

/// The palette's order: with no query, recently run commands first, then
/// as listed; with one, the best fuzzy match of the name (or of
/// "Category: Name"), recent ones a little ahead.
public func rankCommands<T>(_ items: [T], query: String, recent: [String],
                            id: (T) -> String, name: (T) -> String, title: (T) -> String) -> [T] {
    var scored: [(Int, Int, T)] = []
    for (order, item) in items.enumerated() {
        let boost = recent.firstIndex(of: id(item)).map { 1000 - 10 * $0 } ?? 0
        if query.isEmpty {
            scored.append((boost, order, item))
        } else if let s = [fuzzyScore(query, name(item)).map { $0 + 10 }, fuzzyScore(query, title(item))].compactMap({ $0 }).max() {
            scored.append((s + boost / 20, order, item))
        }
    }
    scored.sort { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 < $1.1 }
    return scored.map(\.2)
}
