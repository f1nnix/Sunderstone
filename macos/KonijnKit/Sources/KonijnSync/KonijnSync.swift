// KonijnSync: tasks across the vault, the planner's data, and the two-way
// sync with Apple Reminders (Rust `src/tasks`).
//
// * `TaskIndex` — every task line in the vault, refreshed by file stamp.
// * `TaskFile.edit` — compare-and-swap edits of task lines in note files.
// * `KonijnTasks` — block ids, `konijn://task/<id>` links, today.
// * `EventKitBridge` — Reminders and Calendar (one `EKEventStore` on one
//   serial queue).
// * `SyncStore`, `Reconcile`, `SyncPass`, `SyncEngine` — the sync: what was
//   linked, how one pair is merged, one pass, and the background loop.
// * `RemindersSelfTest` — `Konijn --reminders-selftest LOG`.
//
// Threading: everything here is value types and `Sendable`. Nothing is
// main-actor bound except the `SyncEngine` update callback, which is called
// on the main actor. `TaskIndex.refresh`, `TaskFile.edit`, `SyncPass.run` and
// every `EventKitBridge` call block the calling thread (file I/O, EventKit):
// call them off the main thread.

public import Foundation
public import KonijnMarkdown

/// Block ids, task links and the local calendar (Rust `tasks::{new_block_id,
/// task_url, block_id_from_url, today}`).
public enum KonijnTasks {
    /// What every reminder's link back to its task starts with.
    public static let urlPrefix = "konijn://task/"
    /// What the links made under the app's older names (Larch, Safire)
    /// start with. Still read; the reminders that have them keep them.
    public static let legacyURLPrefixes = ["larch://task/", "safire://task/"]

    /// A task link in today's form (a link made before a rename gets
    /// today's prefix), so any of them finds the same reminder.
    public static func canonicalURL(_ url: String) -> String {
        guard let old = legacyURLPrefixes.first(where: url.hasPrefix) else { return url }
        return urlPrefix + url.dropFirst(old.count)
    }

    /// System Settings ▸ Privacy & Security ▸ Reminders, for when access was
    /// denied ("Open Privacy Settings…").
    public static let remindersPrivacySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders")!

    /// The Gregorian calendar in the current time zone: what task days mean,
    /// whatever calendar the user picked in System Settings.
    public static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .current
        return c
    }

    /// Today in the local time zone.
    public static func today() -> LocalDate {
        LocalDate(Date(), calendar: calendar)
    }

    /// The link a reminder carries back to its task (`konijn://task/k3x9qa`).
    public static func url(forBlockID id: String) -> String {
        urlPrefix + id
    }

    /// The block id in a `konijn://task/…` link, or a `larch://` or `safire://` one
    /// (trailing slashes ignored),
    /// or `nil` if it isn't one. Ids are ASCII letters, digits and `-`.
    public static func blockID(fromURL url: String) -> String? {
        let u = Array(canonicalURL(url).utf8)
        let prefix = Array(urlPrefix.utf8)
        guard u.starts(with: prefix) else { return nil }
        var id = u[prefix.count...]
        while id.last == UInt8(ascii: "/") { id = id.dropLast() }
        guard !id.isEmpty, id.allSatisfy(isIDByte) else { return nil }
        return String(decoding: id, as: UTF8.self)
    }

    private static func isIDByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == UInt8(ascii: "-")
    }

    /// A fresh block id like Obsidian makes: six lowercase letters and
    /// digits, at least one of them a letter, for which `taken` is false.
    public static func newBlockID(taken: (String) -> Bool) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789".utf8)
        var rng = SystemRandomNumberGenerator()
        while true {
            var n: UInt64 = rng.next()
            var bytes: [UInt8] = []
            for _ in 0..<6 {
                bytes.append(alphabet[Int(n % UInt64(alphabet.count))])
                n /= UInt64(alphabet.count)
            }
            let id = String(decoding: bytes, as: UTF8.self)
            if bytes.contains(where: { $0 >= 0x61 }) && !taken(id) {
                return id
            }
        }
    }
}

// ----- internal helpers ------------------------------------------------------

/// A file URL as a path string without a trailing slash: how the index and
/// the store key files (Rust compares `PathBuf`s).
func pathKey(_ url: URL) -> String {
    var p = url.path(percentEncoded: false)
    while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
    return p
}

/// `PathBuf` order: component by component, bytewise.
func pathPrecedes(_ a: String, _ b: String) -> Bool {
    let slash = UInt8(ascii: "/")
    let ca = a.utf8.split(separator: slash)
    let cb = b.utf8.split(separator: slash)
    for (x, y) in zip(ca, cb) where !x.elementsEqual(y) {
        return x.lexicographicallyPrecedes(y)
    }
    return ca.count < cb.count
}

/// `path` relative to `root` (both path keys), or `path` itself outside it
/// (Rust `strip_prefix(..).unwrap_or(path)`).
func relativePath(_ root: String, _ path: String) -> String {
    if root == "/" { return path.hasPrefix("/") ? String(path.dropFirst()) : path }
    if path == root { return "" }
    if path.hasPrefix(root + "/") { return String(path.dropFirst(root.count + 1)) }
    return path
}

/// `rel` inside `root` (an absolute `rel` stays as it is; Rust `Path::join`).
func joinPath(_ root: String, _ rel: String) -> String {
    if rel.hasPrefix("/") || rel.isEmpty { return rel.isEmpty ? root : rel }
    return root == "/" ? "/" + rel : root + "/" + rel
}

/// Rust `Path::parent` for absolute paths.
func parentPath(_ path: String) -> String? {
    if path == "/" || path.isEmpty { return nil }
    guard let slash = path.lastIndex(of: "/") else { return "" }
    return slash == path.startIndex ? "/" : String(path[..<slash])
}

/// A message for the UI and the log.
func describe(_ error: any Error) -> String {
    if let e = error as? SyncError { return e.message }
    if let e = error as? TaskEditError { return e.description }
    return error.localizedDescription
}

func logError(_ message: String) {
    FileHandle.standardError.write(Data("konijn: reminders sync: \(message)\n".utf8))
}
