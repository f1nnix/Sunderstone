// The settings the editors work with, and the support folder the iOS
// editor reads the user's shortcuts from.
//
// The settings themselves are the core's (`konijn-app` `settings.rs`:
// settings.json, state.json, keymap.json in the support folder, which the
// runtime also carries over from the app's old names): the shells copy
// what the editors need into `Settings` whenever the core's change.

public import Foundation

/// The folder Konijn keeps its files in.
public enum SupportFolder {
    /// Overridden in tests.
    nonisolated(unsafe) public static var root: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "Konijn", directoryHint: .isDirectory)

    public static func file(_ name: String) -> URL {
        root.appending(path: name, directoryHint: .notDirectory)
    }

    /// Read a JSON file, or nil if it is missing or unreadable.
    public static func load<T: Decodable>(_ type: T.Type, from name: String) -> T? {
        guard let data = try? Data(contentsOf: file(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

/// The core's settings as the editors take them (`SettingsSnapshot`).
public struct Settings: Equatable, Sendable {
    /// The vault opened at launch.
    public var vault: String?
    /// "system" | "light" | "dark"
    public var theme: String = "system"
    /// Text zoom, 1.0 = actual size.
    public var textScale: Double = 1.0
    /// Limit the text column to a comfortable reading width.
    public var readableLineLength = true
    /// "editing" | "reading": the view notes open in.
    public var defaultView = "editing"
    public var autoPair = true
    /// "tab" | "2" | "4"
    public var indent = "tab"
    /// "current" (the open note's folder) | "root"
    public var newNoteLocation = "current"
    /// Where pasted and dropped files go: "note" (the note's own folder),
    /// "folder" (`attachmentsFolder`, relative to the vault) or "subfolder"
    /// (`attachmentsFolder` inside the note's folder), as Obsidian offers.
    public var attachmentLocation = "note"
    /// The folder for "folder" and "subfolder".
    public var attachmentsFolder = "Attachments"
    /// The note's headings 1–3 in New York (the system serif).
    public var serifHeadings = true

    public init() {}

    /// The text one level of indentation inserts.
    public var indentUnit: String {
        switch indent {
        case "2": "  "
        case "4": "    "
        default: "\t"
        }
    }
}
