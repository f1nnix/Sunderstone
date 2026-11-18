// The vault: a folder of Markdown notes.

public import Foundation
import Darwin

public let noteExtension = "md"

/// A file or folder in the sidebar tree.
public struct VaultNode: Identifiable, Hashable, Sendable {
    public var url: URL
    /// Display name: a note's name without ".md", a folder's name.
    public var name: String
    public var isFolder: Bool
    public var children: [VaultNode]
    /// Survives renames and moves, so folder state can follow them.
    public var fileID: FileID

    public var id: URL { url }
}

public struct NoteEntry: Hashable, Sendable {
    public var stem: String
    public var stemLower: String
    /// Path relative to the vault without extension, with "/" separators.
    public var rel: String
    public var url: URL
}

/// What links resolve against: notes and files of the vault.
public protocol LinkResolver: Sendable {
    func noteExists(_ target: String) -> Bool
    func resolveFile(_ target: String) -> URL?
}

/// Everything the editor needs to know about the vault: link resolution,
/// completion and attachment storage.
public struct VaultIndex: LinkResolver, Sendable {
    public var root: URL
    /// Where pasted and dropped files go (Settings: "note", "folder",
    /// "subfolder") and the folder for the last two.
    public var attachmentLocation = "note"
    public var attachmentsFolder = "Attachments"
    public var notes: [NoteEntry] = []
    /// Lowercase file name → file, for every file (notes and attachments).
    var files: [String: URL] = [:]
    /// File identity → current location, for notes and folders. Lets an open
    /// note follow external renames and moves (including of its folder).
    public var byID: [FileID: URL] = [:]

    public init(root: URL) {
        self.root = root
    }

    public func noteExists(_ target: String) -> Bool {
        resolveNote(target) != nil
    }

    public func resolveFile(_ target: String) -> URL? {
        let target = target.trimmingCharacters(in: .whitespaces).replacing("%20", with: " ")
        if target.isEmpty { return nil }
        let direct = root.appending(path: target)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: direct.path(percentEncoded: false), isDirectory: &isDir), !isDir.boolValue {
            return direct
        }
        let name = (target as NSString).lastPathComponent.lowercased()
        return files[name]
    }

    public func resolveNote(_ target: String) -> URL? {
        var target = target.trimmingCharacters(in: .whitespaces)
        while target.hasSuffix(".md") { target.removeLast(3) }
        if target.isEmpty { return nil }
        let lower = target.lowercased()
        if lower.contains("/") {
            return notes.first { $0.rel.lowercased() == lower }?.url
        }
        return notes.filter { $0.stemLower == lower }.min { $0.rel.count < $1.rel.count }?.url
    }

    /// Fuzzy-matched note names for "[[" completion.
    public func complete(_ query: String, limit: Int) -> [String] {
        search(query, limit: limit).map(linkName)
    }

    /// Notes matching `query`, best first.
    public func search(_ query: String, limit: Int) -> [NoteEntry] {
        var scored: [(score: Int, order: Int, note: NoteEntry)] = []
        for (order, n) in notes.enumerated() {
            let stem = fuzzyScore(query, n.stem)
            let rel = fuzzyScore(query, n.rel).map { $0 - 5 }
            if let s = [stem, rel].compactMap({ $0 }).max() { scored.append((s, order, n)) }
        }
        // Stable, like the Rust app: ties keep the index's order.
        scored.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            if a.note.rel.count != b.note.rel.count { return a.note.rel.count < b.note.rel.count }
            return a.order < b.order
        }
        return scored.prefix(limit).map(\.note)
    }

    /// Shortest unambiguous link text for a note.
    public func linkName(_ note: NoteEntry) -> String {
        notes.lazy.filter { $0.stemLower == note.stemLower }.count > 1 ? note.rel : note.stem
    }

    /// The folder new attachments of the note at `note` go to (the vault's
    /// root for "note" without a note).
    public func attachmentsURL(for note: URL?) -> URL {
        let folder = attachmentsFolder.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let noteDir = note?.deletingLastPathComponent() ?? root
        switch attachmentLocation {
        case "folder": return folder.isEmpty ? root : root.appending(path: folder, directoryHint: .isDirectory)
        case "subfolder": return folder.isEmpty ? noteDir : noteDir.appending(path: folder, directoryHint: .isDirectory)
        default: return noteDir
        }
    }

    /// Make a dropped or pasted file available to the note at `note`: a file
    /// already in the vault is linked where it is; one from outside is
    /// copied to the attachments location. Returns the name to link.
    public func importFile(_ url: URL, for note: URL?) -> String? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDir), !isDir.boolValue else { return nil }
        func real(_ u: URL) -> String {
            var p = u.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
            while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
            return p
        }
        if real(url).hasPrefix(real(root) + "/") {
            return url.lastPathComponent
        }
        guard let target = newAttachmentURL(named: url.lastPathComponent, for: note),
              (try? FileManager.default.copyItem(at: url, to: target)) != nil else { return nil }
        return target.lastPathComponent
    }

    /// Store pasted image bytes for the note at `note`; returns the file name
    /// to embed ("Pasted image 20261117183045.png", as Obsidian names them).
    public func saveAttachment(_ data: Data, ext: String, for note: URL?) -> String? {
        let stamp = Disk.localTimestamp().filter { !"- .".contains($0) }
        guard let target = newAttachmentURL(named: "Pasted image \(stamp).\(ext)", for: note),
              (try? data.write(to: target, options: .withoutOverwriting)) != nil else { return nil }
        return target.lastPathComponent
    }

    /// Where a new attachment called `name` goes, its folder made: `name` as
    /// is, or with a random suffix ("photo-k3x9qa.jpg") when a file of that
    /// name is already there or anywhere in the vault, so `![[name]]`
    /// links to this one and no other.
    public func newAttachmentURL(named name: String, for note: URL?) -> URL? {
        let dir = attachmentsURL(for: note)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ns = name as NSString
        let stem = ns.deletingPathExtension, ext = ns.pathExtension
        func taken(_ candidate: String) -> Bool {
            files[candidate.lowercased()] != nil
                || FileManager.default.fileExists(atPath: dir.appending(path: candidate).path(percentEncoded: false))
        }
        var candidate = name
        for _ in 0..<50 where taken(candidate) {
            let suffix = String((0..<6).map { _ in "abcdefghijklmnopqrstuvwxyz0123456789".randomElement()! })
            candidate = ext.isEmpty ? "\(stem)-\(suffix)" : "\(stem)-\(suffix).\(ext)"
        }
        return taken(candidate) ? nil : dir.appending(path: candidate)
    }
}

/// Subsequence match, case-insensitive. Higher is better; nil if `query`
/// is not a subsequence of `candidate`.
public func fuzzyScore(_ query: String, _ candidate: String) -> Int? {
    if query.isEmpty { return 0 }
    let q = Array(query.lowercased().filter { !$0.isWhitespace })
    let c = Array(candidate.lowercased())
    var score = 0, qi = 0
    var last: Int?
    for (ci, ch) in c.enumerated() where qi < q.count && ch == q[qi] {
        score += 10
        if let last, last == ci - 1 { score += 15 }
        if ci == 0 || " -_/.".contains(c[ci - 1]) { score += 20 }
        last = ci
        qi += 1
    }
    if qi < q.count { return nil }
    if candidate.lowercased().hasPrefix(query.lowercased()) { score += 50 }
    return score - c.count / 4
}

public struct Vault: Sendable {
    public var root: URL
    public var name: String
    public var tree: [VaultNode] = []

    /// The vault's own folder for Konijn (plugins and their settings):
    /// `.konijn`, or, in a vault set up under an older name of the app (and
    /// without `.konijn` since), the newest of `.larch` and `.safire` there
    /// is, so it keeps working as it was.
    public static func configFolder(_ root: URL) -> URL {
        let current = root.appending(path: ".konijn", directoryHint: .isDirectory)
        let fm = FileManager.default
        guard !fm.fileExists(atPath: current.path(percentEncoded: false)) else { return current }
        for name in [".larch", ".safire"] {
            let legacy = root.appending(path: name, directoryHint: .isDirectory)
            if fm.fileExists(atPath: legacy.path(percentEncoded: false)) { return legacy }
        }
        return current
    }

    /// Open the vault at `root` (resolving symlinks) and scan it.
    public static func open(_ root: URL) throws -> (Vault, VaultIndex) {
        let resolved = root.resolvingSymlinksInPath().standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path(percentEncoded: false), isDirectory: &isDir), isDir.boolValue else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: root.path(percentEncoded: false)])
        }
        var vault = Vault(root: resolved, name: resolved.lastPathComponent)
        let index = vault.rescan()
        return (vault, index)
    }

    public mutating func rescan() -> VaultIndex {
        if let (tree, index) = try? Vault.scan(root) {
            self.tree = tree
            return index
        }
        return VaultIndex(root: root)
    }

    public var firstNote: URL? {
        func walk(_ nodes: [VaultNode]) -> URL? {
            if let n = nodes.first(where: { !$0.isFolder }) { return n.url }
            for n in nodes where n.isFolder {
                if let u = walk(n.children) { return u }
            }
            return nil
        }
        return walk(tree)
    }

    public func createNote(in dir: URL, base: String) throws -> URL {
        let url = uniqueURL(in: dir, base: base, ext: noteExtension)
        try Data().write(to: url, options: .withoutOverwriting)
        return url
    }

    public func createFolder(in dir: URL) throws -> URL {
        let url = uniqueURL(in: dir, base: "Untitled folder", ext: nil)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    public enum RenameError: Error, Equatable {
        case emptyName
        case exists
    }

    /// Rename a note or folder. `newName` is the display name (no extension).
    public func rename(_ url: URL, to newName: String) throws -> URL {
        let newName = sanitize(newName)
        if newName.isEmpty { throw RenameError.emptyName }
        let parent = url.deletingLastPathComponent()
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDir)
        let target: URL
        if isDir.boolValue {
            target = parent.appending(path: newName, directoryHint: .isDirectory)
        } else {
            let ext = url.pathExtension.isEmpty ? noteExtension : url.pathExtension
            target = parent.appending(path: "\(newName).\(ext)")
        }
        let from = url.path(percentEncoded: false), to = target.path(percentEncoded: false)
        if from == to || from + "/" == to || from == to + "/" { return target }
        let caseOnly = from.lowercased().trimmingCharacters(in: ["/"]) == to.lowercased().trimmingCharacters(in: ["/"])
        if FileManager.default.fileExists(atPath: to), !caseOnly { throw RenameError.exists }
        guard Darwin.rename(from, to) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return target
    }

    /// Move a note or folder to the Trash; where the volume has none (On
    /// My iPhone, some file providers), to the vault's own `.trash` folder,
    /// as Obsidian does.
    public func trash(_ url: URL) throws {
        do {
            try Disk.moveToTrash(url)
        } catch {
            try moveToVaultTrash(url)
        }
    }

    /// `.trash` in the vault (hidden, so not listed), the name numbered when
    /// taken. Returns where the item went.
    @discardableResult
    func moveToVaultTrash(_ url: URL) throws -> URL {
        let dir = root.appending(path: ".trash", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ext = url.pathExtension
        let base = ext.isEmpty ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        let target = uniqueURL(in: dir, base: base, ext: ext.isEmpty ? nil : ext)
        try FileManager.default.moveItem(at: url, to: target)
        return target
    }

    /// Rewrite `[[old]]`-style links in every note after a rename.
    /// Returns the notes that were changed.
    public func updateLinks(_ index: VaultIndex, from oldStem: String, to newStem: String) -> [URL] {
        if oldStem == newStem { return [] }
        let escaped = NSRegularExpression.escapedPattern(for: oldStem)
        guard let re = try? NSRegularExpression(pattern: #"(!?\[\[)"# + escaped + #"(\s*(?:[#|][^\]]*)?\]\])"#, options: [.caseInsensitive]) else { return [] }
        let template = "$1" + NSRegularExpression.escapedTemplate(for: newStem) + "$2"
        var changed: [URL] = []
        for note in index.notes {
            guard let file = try? Disk.readNote(note.url), !file.lossy else { continue }
            let ns = file.text as NSString
            let all = NSRange(location: 0, length: ns.length)
            guard re.firstMatch(in: file.text, range: all) != nil else { continue }
            let replaced = re.stringByReplacingMatches(in: file.text, range: all, withTemplate: template)
            if replaced != file.text, (try? Disk.writeNote(note.url, text: replaced, format: file.format)) != nil {
                changed.append(note.url)
            }
        }
        return changed
    }

    /// Scan a vault folder into the sidebar tree and the link index. Only an
    /// unreadable root is an error.
    public static func scan(_ root: URL) throws -> ([VaultNode], VaultIndex) {
        var index = VaultIndex(root: root)
        _ = try FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false))
        let tree = scanDir(root, root: root, index: &index)
        index.notes.sort { $0.rel.lowercased() < $1.rel.lowercased() }
        return (tree, index)
    }

    static func scanDir(_ dir: URL, root: URL, index: inout VaultIndex) -> [VaultNode] {
        var nodes: [VaultNode] = []
        // Unreadable folder (permissions, vanished mid-scan): skip it, keep the rest.
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path(percentEncoded: false)) else { return nodes }
        let rootPath = root.path(percentEncoded: false)
        for name in names where !isHidden(name) {
            let url = dir.appending(path: name)
            let path = url.path(percentEncoded: false)
            var lst = stat()
            guard lstat(path, &lst) == 0 else { continue }
            let isLink = (lst.st_mode & S_IFMT) == S_IFLNK
            // Follow symlinks to files; never descend into symlinked folders (cycles).
            var st = lst
            if isLink, stat(path, &st) != 0 { continue }
            let id = Stamp(st).id
            switch st.st_mode & S_IFMT {
            case S_IFDIR:
                if isLink { continue }
                let folder = dir.appending(path: name, directoryHint: .isDirectory)
                let children = scanDir(folder, root: root, index: &index)
                index.byID[id] = folder
                nodes.append(VaultNode(url: folder, name: name, isFolder: true, children: children, fileID: id))
            case S_IFREG:
                if index.files[name.lowercased()] == nil { index.files[name.lowercased()] = url }
                if (name as NSString).pathExtension.lowercased() == noteExtension {
                    let stem = (name as NSString).deletingPathExtension
                    var rel = String(path.dropFirst(rootPath.hasSuffix("/") ? rootPath.count : rootPath.count + 1))
                    rel = (rel as NSString).deletingPathExtension
                    index.byID[id] = url
                    index.notes.append(NoteEntry(stem: stem, stemLower: stem.lowercased(), rel: rel, url: url))
                    nodes.append(VaultNode(url: url, name: stem, isFolder: false, children: [], fileID: id))
                }
            default:
                continue
            }
        }
        nodes.sort { a, b in
            a.isFolder != b.isFolder ? a.isFolder : a.name.lowercased() < b.name.lowercased()
        }
        return nodes
    }
}

func isHidden(_ name: String) -> Bool {
    name.hasPrefix(".") || name == "node_modules"
}

func sanitize(_ name: String) -> String {
    var s = name.trimmingCharacters(in: .whitespacesAndNewlines)
    s = String(s.map { "/\\:".contains($0) ? "-" : $0 })
    return s.trimmingCharacters(in: CharacterSet(charactersIn: "."))
}

/// `dir/base.ext`, or `dir/base 1.ext`, `dir/base 2.ext`… whichever is free.
public func uniqueURL(in dir: URL, base: String, ext: String?) -> URL {
    func make(_ n: Int) -> URL {
        let stem = n == 0 ? base : "\(base) \(n)"
        return ext.map { dir.appending(path: "\(stem).\($0)") } ?? dir.appending(path: stem, directoryHint: .isDirectory)
    }
    var n = 0
    while FileManager.default.fileExists(atPath: make(n).path(percentEncoded: false)) { n += 1 }
    return make(n)
}
