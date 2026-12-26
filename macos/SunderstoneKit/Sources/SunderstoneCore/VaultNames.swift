// What the Swift side still needs to know of a vault's files (the Rust core
// does the rest: scans, the link index, renames, the Trash): which names
// are notes and which are hidden, and how the editors ask the core's index
// about links.

public import Foundation

/// A note's file extension.
public let noteExtension = "md"

/// What links resolve against: notes and files of the vault (the core's
/// index, `CoreLinks` in each app).
public protocol LinkResolver: Sendable {
    func noteExists(_ target: String) -> Bool
    func resolveFile(_ target: String) -> URL?
}

/// Names a vault does not show: dot files and folders (`.git`, `.obsidian`,
/// `.trash`, temporary files) and `node_modules`.
func isHidden(_ name: String) -> Bool {
    name.hasPrefix(".") || name == "node_modules"
}
