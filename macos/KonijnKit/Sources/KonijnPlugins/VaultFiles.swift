// The vault's files as plugins see them (`app.vault.files`, FileInfo), the
// diff that turns two listings into `vault:*` events, and the small file
// helpers of the plugin host (src/plugins/host.rs:150-180, 336-365, 501-599).

public import Foundation
import Darwin

/// A file of the vault (`FileInfo` in safire.d.ts).
public struct FileEntry: Sendable, Equatable {
    /// Vault-relative, `/`-separated.
    public var path: String
    public var name: String
    public var stem: String
    /// Parent folder, `""` at the root.
    public var folder: String
    /// Lowercase, without the dot.
    public var ext: String
    public var size: UInt64
    /// Milliseconds since 1970.
    public var modified: UInt64
    public var created: UInt64
    /// Inode, to tell a rename from a delete and a create.
    public var ino: UInt64

    public init(path: String, size: UInt64 = 0, modified: UInt64 = 0, created: UInt64 = 0, ino: UInt64 = 0) {
        self.path = path
        let name = path.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? path
        self.name = name
        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            stem = String(name[..<dot])
            ext = name[name.index(after: dot)...].lowercased()
        } else {
            stem = name
            ext = ""
        }
        folder = path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
        self.size = size
        self.modified = modified
        self.created = created
        self.ino = ino
    }

    init(path: String, stat st: stat) {
        func ms(_ t: timespec) -> UInt64 {
            t.tv_sec < 0 ? 0 : UInt64(t.tv_sec) * 1000 + UInt64(t.tv_nsec) / 1_000_000
        }
        self.init(path: path, size: UInt64(max(0, st.st_size)), modified: ms(st.st_mtimespec), created: ms(st.st_birthtimespec), ino: st.st_ino)
    }

    var json: JSONValue {
        [
            "path": .string(path), "name": .string(name), "stem": .string(stem), "folder": .string(folder), "ext": .string(ext),
            "size": .number(Double(size)), "modified": .number(Double(modified)), "created": .number(Double(created)),
        ]
    }
}

/// A listing of the vault.
struct VaultFiles: Sendable {
    var files: [FileEntry]
    var folders: [String]
    var listed: Date
}

/// Byte-wise string order (Rust's `str` ordering).
func byteOrder(_ a: String, _ b: String) -> Bool {
    a.utf8.lexicographicallyPrecedes(b.utf8)
}

/// Every file and folder of the vault, hidden ones (`.git`, `.konijn`) and
/// `node_modules` left out. Symlinks to files are followed; symlinked
/// folders are not descended into. Sorted by path.
func listVault(_ root: URL) -> VaultFiles {
    var files: [FileEntry] = []
    var folders: [String] = []
    func walk(_ dir: String, _ prefix: String) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return }
        for name in names {
            if name.hasPrefix(".") || name == "node_modules" { continue }
            let rel = prefix.isEmpty ? name : "\(prefix)/\(name)"
            let full = dir + "/" + name
            var lst = Darwin.stat()
            guard lstat(full, &lst) == 0 else { continue }
            let isLink = (lst.st_mode & S_IFMT) == S_IFLNK
            var st = lst
            if isLink, stat(full, &st) != 0 { continue }
            switch st.st_mode & S_IFMT {
            case S_IFDIR:
                if !isLink {
                    folders.append(rel)
                    walk(full, rel)
                }
            case S_IFREG:
                files.append(FileEntry(path: rel, stat: st))
            default:
                continue
            }
        }
    }
    var path = root.path(percentEncoded: false)
    while path.count > 1, path.hasSuffix("/") { path.removeLast() }
    walk(path, "")
    files.sort { byteOrder($0.path, $1.path) }
    folders.sort(by: byteOrder)
    return VaultFiles(files: files, folders: folders, listed: Date())
}

/// The FileEntry of one file (nil for folders and missing files).
func statFile(_ url: URL, rel: String) -> FileEntry? {
    var st = Darwin.stat()
    guard stat(url.path(percentEncoded: false), &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
    return FileEntry(path: rel, stat: st)
}

/// What changed between two listings, as plugin events (name, args): same
/// inode = rename, mtime or size changed = modify; `metadata:change` for notes.
func diffListings(_ old: [FileEntry], _ new: [FileEntry]) -> [(String, JSONValue)] {
    let oldBy = Dictionary(old.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
    let newBy = Dictionary(new.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
    var events: [(String, JSONValue)] = []
    let gone = old.filter { newBy[$0.path] == nil }
    var renamedFrom: Set<String> = []
    for f in new where oldBy[f.path] == nil {
        if let o = gone.first(where: { $0.ino == f.ino && $0.ino != 0 }) {
            renamedFrom.insert(o.path)
            events.append(("vault:rename", [f.json, .string(o.path)]))
        } else {
            events.append(("vault:create", [f.json]))
        }
        if f.ext == "md" { events.append(("metadata:change", [.string(f.path)])) }
    }
    for o in gone where !renamedFrom.contains(o.path) {
        events.append(("vault:delete", [o.json]))
    }
    for f in new {
        if let o = oldBy[f.path], o.modified != f.modified || o.size != f.size {
            events.append(("vault:modify", [f.json]))
            if f.ext == "md" { events.append(("metadata:change", [.string(f.path)])) }
        }
    }
    return events
}

/// Errors of the plugin API: a message, or a missing permission.
public enum PluginAPIError: Error, Sendable, Equatable {
    case failed(String)
    case permission(String)

    /// What JavaScript sees as the error's message.
    var message: String {
        switch self {
        case .failed(let m): m
        case .permission(let p): "needs the \"\(p)\" permission"
        }
    }
}

/// A vault path from a plugin, checked to stay inside the vault: leading
/// slashes are dropped (`/A.md` is the vault's `A.md`); empty paths, `..`, a
/// leading `.` and hidden names (`.konijn`, `.git`: not part of the vault
/// plugins see, and where other plugins keep their data) are refused.
func vaultPath(_ root: URL, _ rel: String) -> Result<URL, PluginAPIError> {
    let trimmed = String(rel.drop { $0 == "/" })
    var parts: [Substring] = []
    var bad = trimmed.isEmpty
    for (i, part) in trimmed.split(separator: "/", omittingEmptySubsequences: false).enumerated() {
        if part.isEmpty { continue }
        if part == ".." || (part == "." && i == 0) || (part.hasPrefix(".") && part != ".") {
            bad = true
            break
        }
        if part != "." { parts.append(part) }
    }
    if bad || parts.isEmpty {
        return .failure(.failed("not a path in the vault: \(JSONValue.quoted(trimmed))"))
    }
    return .success(root.appending(path: parts.joined(separator: "/")))
}

/// `rel` with its leading slashes dropped (how requests name notes).
func trimmedPath(_ rel: String) -> String {
    String(rel.drop { $0 == "/" })
}

/// `path` relative to `root`, `/`-separated; nil outside it.
func relativePath(_ root: URL, _ url: URL) -> String? {
    var base = root.standardizedFileURL.path(percentEncoded: false)
    while base.count > 1, base.hasSuffix("/") { base.removeLast() }
    let path = url.standardizedFileURL.path(percentEncoded: false)
    if path == base { return "" }
    let prefix = base == "/" ? "/" : base + "/"
    guard path.hasPrefix(prefix) else { return nil }
    var rel = String(path.dropFirst(prefix.count))
    while rel.hasSuffix("/") { rel.removeLast() }
    return rel
}

/// Write a text file atomically: `name.tmp~` next to it, then rename (the
/// Rust host's `write_atomic`). Creates the folder.
func writeAtomic(_ url: URL, _ text: String) throws {
    let dir = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let tmp = url.deletingPathExtension().appendingPathExtension("tmp~")
    try Data(text.utf8).write(to: tmp)
    guard rename(tmp.path(percentEncoded: false), url.path(percentEncoded: false)) == 0 else {
        let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        try? FileManager.default.removeItem(at: tmp)
        throw err
    }
}

/// Where plugin logs go.
public enum PluginLogs {
    /// `~/Library/Logs/Konijn/Plugins` (in the app's container on iOS), or a
    /// temporary folder for scripted runs (`SupportFolder.ephemeral`), which
    /// leave the user's logs alone.
    public static func defaultFolder(ephemeral: Bool) -> URL {
        if ephemeral {
            return FileManager.default.temporaryDirectory.appending(path: "konijn-plugin-logs", directoryHint: .isDirectory)
        }
        return FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appending(path: "Logs/Konijn/Plugins", directoryHint: .isDirectory)
    }
}
