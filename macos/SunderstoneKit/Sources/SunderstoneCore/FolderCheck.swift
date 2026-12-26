// Trying a folder before it becomes a vault. A folder from Files can be
// anywhere: iCloud Drive, On My iPhone, or a File Provider (OpenCloud and
// the like), and some providers can't keep notes: read-only ones, ones that
// can't remove a file, ones whose server is far away. So the app does what
// it will do with notes, once, with a small hidden file: lists the folder,
// saves the file, reads it back and removes it. A provider that fails shows
// up before any note is at stake.

public import Foundation

public enum FolderCheck {
    public enum Problem: Error, Equatable, Sendable {
        /// What's in the folder can't be listed.
        case unreadable(String)
        /// A note can't be saved there.
        case readOnly(String)
        /// A note saved there came back different, or not at all.
        case unfaithful
        /// A file saved there can't be removed.
        case undeletable(String)
        /// It works, slowly: saving, reading back and removing took this long.
        case slow(TimeInterval)

        /// The folder can't be a vault at all.
        public var blocks: Bool {
            if case .unreadable = self { true } else { false }
        }
    }

    /// The file the check saves (hidden, so nothing shows it).
    static let probeName = ".sunderstone-check"
    /// Slower than this, and the user hears about it.
    public static let slowAfter: TimeInterval = 5

    /// What's wrong with `folder` as a vault, nil if nothing. Blocks (the
    /// provider may be slow): call it off the main thread, with access to
    /// the folder started.
    public static func run(_ folder: URL) -> Problem? {
        let start = Date()
        let fm = FileManager.default
        do {
            _ = try fm.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        } catch {
            return .unreadable(error.localizedDescription)
        }
        let probe = folder.appending(path: probeName)
        let text = "Sunderstone checks that it can keep notes here. \(UUID().uuidString)\n"
        do {
            _ = try Disk.writeNote(probe, text: text, format: TextFormat())
        } catch {
            return .readOnly(error.localizedDescription)
        }
        let back = try? Disk.readNote(probe).text
        var removal: (any Error)?
        do { try fm.removeItem(at: probe) } catch { removal = error }
        if back != text { return .unfaithful }
        if let removal { return .undeletable(removal.localizedDescription) }
        let took = Date().timeIntervalSince(start)
        return took > slowAfter ? .slow(took) : nil
    }
}
