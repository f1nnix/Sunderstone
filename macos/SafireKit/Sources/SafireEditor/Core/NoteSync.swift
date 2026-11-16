// Keeping the open note and its file in sync (docs/spec-editor.md §7).
//
// Invariants:
// * `base` is the last text the editor and the file agreed on.
// * Nothing is written over a version of the file the editor has not seen:
//   every save first compares the file's stamp and, if it changed, merges
//   the new contents in (compare-and-swap).
// * When both sides changed the same lines, the editor keeps the user's
//   text and the other version is saved next to the note before anything
//   is overwritten. If that copy cannot be written, nothing is overwritten.
// * External changes are applied as minimal edits on the undo stack, so the
//   caret stays put and the change can be undone.

public import Foundation
public import SafireCore

/// What the sync needs from the editor holding the text.
@MainActor
public protocol NoteTextHost: AnyObject {
    var noteText: String { get }
    /// Replace the text with `text` as one undoable step touching only the
    /// changed lines.
    func applyExternal(_ text: String)
    var isDirty: Bool { get }
    func markSaved()
}

public enum SyncIssue: Equatable, Sendable {
    /// Both sides changed the same lines. The editor kept the user's text;
    /// the other version was saved as `copy`.
    case conflict(copy: URL)
    /// The file was deleted on disk while the note had unsaved changes.
    case deleted
    case saveFailed(String)
    case readOnly

    /// The banner's text.
    public var message: String {
        switch self {
        case let .conflict(copy):
            "Changed on disk while you were editing. Yours is kept; theirs is in “\(copy.deletingPathExtension().lastPathComponent)”."
        case .deleted:
            "This note was deleted on disk. Your unsaved text is still here."
        case let .saveFailed(why):
            "Couldn't save: \(why)"
        case .readOnly:
            "This file isn't UTF-8 text, so it's read-only to avoid damaging it."
        }
    }
}

public enum DiskStatus: Equatable, Sendable {
    case unchanged
    /// The disk's text was taken (no local changes).
    case updated
    /// Both sides changed different lines; the editor now holds the merge.
    case merged
    /// Both sides changed the same lines; see `SyncIssue.conflict`.
    case conflict
    /// The other version could not be preserved, so nothing may be written.
    case blocked
    /// The file no longer exists at the note's path.
    case missing
}

@MainActor
public final class NoteSync {
    public var url: URL
    /// The last text the editor and the file agreed on (the merge base).
    public private(set) var base: String
    /// The file's stamp when `base` was read or written; nil until the file exists.
    public private(set) var stamp: Stamp?
    public private(set) var format: TextFormat
    /// Not valid UTF-8: shown, but never written back.
    public private(set) var readOnly: Bool
    public var issue: SyncIssue? {
        didSet { if issue != oldValue { onIssue?(issue) } }
    }
    public weak var host: (any NoteTextHost)?
    public var onIssue: ((SyncIssue?) -> Void)?
    /// After a successful write.
    public var onSaved: (() -> Void)?

    public init(url: URL, file: NoteFile) {
        self.url = url
        base = file.text
        stamp = file.stamp
        format = file.format
        readOnly = file.lossy
        issue = file.lossy ? .readOnly : nil
    }

    /// Identity of the open file (survives renames and moves).
    public var fileID: FileID? { stamp?.id }

    /// Bring in changes other programs made to the file, merging them with
    /// unsaved edits. Cheap when nothing changed (one stat).
    @discardableResult
    public func syncWithDisk() -> DiskStatus {
        let status = check()
        if status == .merged || status == .conflict {
            // Put the combined (or our) text on disk right away; the other
            // version is already safe in the base / conflict copy.
            write()
        }
        return status
    }

    public func check() -> DiskStatus {
        guard let host else { return .unchanged }
        let now: Stamp
        do {
            now = try Stamp.of(url)
        } catch {
            return FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) ? .unchanged : .missing
        }
        if stamp == now { return .unchanged }
        let file: NoteFile
        do {
            file = try Disk.readNote(url)
        } catch {
            return FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) ? .unchanged : .missing
        }
        stamp = file.stamp
        format = file.format
        if file.lossy && !readOnly {
            readOnly = true
            issue = .readOnly
        }
        if issue == .deleted { issue = nil }  // The file came back.
        if file.text == base { return .unchanged }
        switch Merge.reconcile(base: base, ours: host.noteText, theirs: file.text) {
        case .nothing:
            base = file.text
            if host.noteText == base { host.markSaved() }
            return .unchanged
        case .takeTheirs:
            host.applyExternal(file.text)
            base = file.text
            host.markSaved()
            return .updated
        case let .merged(text):
            host.applyExternal(text)
            base = file.text
            return .merged
        case .conflict:
            let copy = Disk.conflictCopy(of: url)
            do {
                try Disk.writeNote(copy, text: file.text, format: file.format)
                base = file.text
                issue = .conflict(copy: copy)
                return .conflict
            } catch {
                // Can't preserve their version: keep both untouched.
                stamp = nil
                issue = .saveFailed("The note changed on disk and the other version couldn't be kept (\(error.localizedDescription)). Not saving.")
                return .blocked
            }
        }
    }

    /// Save unsaved changes, merging in anything new on disk first. Returns
    /// whether the file is missing (deleted elsewhere).
    @discardableResult
    public func save() -> DiskStatus? {
        guard let host, host.isDirty, !readOnly else { return nil }
        // Don't silently undo someone else's delete; the banner asks.
        if issue == .deleted { return nil }
        let status = check()
        if status == .missing, stamp != nil {
            issue = .deleted
            return .missing
        }
        if status == .blocked { return .blocked }
        if host.isDirty { write() }
        return status
    }

    public func write() {
        guard let host, !readOnly else { return }
        let text = host.noteText
        do {
            stamp = try Disk.writeNote(url, text: text, format: format)
            base = text
            host.markSaved()
            if case .saveFailed = issue { issue = nil }
            onSaved?()
        } catch {
            issue = .saveFailed(error.localizedDescription)
        }
    }

    /// The file is gone and could not be found elsewhere in the vault.
    public func markDeleted() {
        issue = .deleted
    }

    /// Banner ▸ Save again.
    public func restoreDeleted() {
        issue = nil
        stamp = nil
        write()
    }

    /// Banner ▸ Use other: take the conflict copy's text, save, and trash the
    /// copy once its text is safely in the note.
    public func useOtherVersion(_ copy: URL) {
        guard let host else { return }
        guard let file = try? Disk.readNote(copy) else {
            issue = .saveFailed("Couldn't read \(copy.path(percentEncoded: false))")
            return
        }
        host.applyExternal(file.text)
        issue = nil
        write()
        if !host.isDirty { try? Disk.moveToTrash(copy) }
    }
}
