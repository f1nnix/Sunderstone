// Note metadata the way the Rust plugin host reads it (src/plugins/meta.rs,
// src/plugins/host.rs): the vault listing, properties, headings, links and
// tags, and Obsidian-style link resolution. The Rust Dataview index is built
// on these; they live here because the Swift plugin host is a separate
// module that Dataview doesn't depend on.

import Foundation
import Darwin
import KonijnMarkdown

/// A file in the vault listing (Rust `plugins::host::FileEntry`).
struct FileEntry: Sendable, Equatable {
    /// Vault-relative, `/`-separated.
    var path: String
    var name: String
    var stem: String
    /// The parent folder's path, `""` at the root.
    var folder: String
    /// Lowercased.
    var ext: String
    var size: UInt64
    /// Milliseconds since 1970 (0 if unknown).
    var modified: UInt64
    var created: UInt64
    var ino: UInt64
    // Lowercased forms, computed once (link resolution compares them a lot).
    var pathLower: String
    var nameLower: String
    var stemLower: String

    init(path: String, size: UInt64 = 0, modified: UInt64 = 0, created: UInt64 = 0, ino: UInt64 = 0) {
        self.path = path
        let name = path.rustRSplitOnce("/")?.1 ?? path
        self.name = name
        if let (stem, ext) = name.rustRSplitOnce("."), !stem.isEmpty {
            self.stem = stem
            self.ext = ext.lowercased()
        } else {
            self.stem = name
            self.ext = ""
        }
        folder = path.rustRSplitOnce("/")?.0 ?? ""
        self.size = size
        self.modified = modified
        self.created = created
        self.ino = ino
        pathLower = path.lowercased()
        nameLower = name.lowercased()
        stemLower = stem.lowercased()
    }
}

/// Every file and folder of a vault (Rust `list_vault`).
struct VaultListing: Sendable {
    var files: [FileEntry]
    var folders: [String]
}

/// Bytewise UTF-8 order (Rust `String` ordering).
func utf8Less(_ a: String, _ b: String) -> Bool {
    a.utf8.lexicographicallyPrecedes(b.utf8)
}

/// Milliseconds since 1970 of a `timespec` (0 before 1970, as Rust's
/// `duration_since(UNIX_EPOCH)` fails then).
func millis(_ t: timespec) -> UInt64 {
    guard t.tv_sec >= 0 else { return 0 }
    return UInt64(t.tv_sec) * 1000 + UInt64(t.tv_nsec) / 1_000_000
}

/// Every file and folder of the vault, hidden ones (`.git`, `.konijn`) and
/// `node_modules` left out. Symlinked files are listed (with their target's
/// stat); symlinked folders are not followed.
func listVault(_ root: URL) -> VaultListing {
    var files: [FileEntry] = []
    var folders: [String] = []
    func walk(_ dir: String, _ prefix: String) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return }
        for name in names {
            if name.rustStarts(with: ".") || name == "node_modules" { continue }
            let rel = prefix.isEmpty ? name : "\(prefix)/\(name)"
            let full = dir.hasSuffix("/") ? dir + name : "\(dir)/\(name)"
            var lst = stat()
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
                files.append(FileEntry(
                    path: rel, size: UInt64(st.st_size), modified: millis(st.st_mtimespec),
                    created: millis(st.st_birthtimespec), ino: st.st_ino))
            default:
                continue
            }
        }
    }
    walk(root.path(percentEncoded: false), "")
    files.sort { utf8Less($0.path, $1.path) }
    folders.sort(by: utf8Less)
    return VaultListing(files: files, folders: folders)
}

/// A vault-relative path as a URL in the vault, or `nil` for one that would
/// leave it (`..`, a leading `.`) or is empty (Rust `host::vault_path`).
func vaultPath(_ root: URL, _ rel: String) -> URL? {
    let rel = rel.rustTrimmingStart("/")
    if rel.isEmpty { return nil }
    // Rust's `Path::components`: repeated and trailing separators and inner
    // `.` vanish; a leading `.` and any `..` are not "normal" components.
    let pieces = rel.rustSplit("/")
    if pieces.first == "." { return nil }
    var normal: [String] = []
    for p in pieces where !p.isEmpty && p != "." {
        if p == ".." { return nil }
        normal.append(p)
    }
    if normal.isEmpty { return nil }
    return root.appending(path: normal.joined(separator: "/"))
}

/// Lines outside the frontmatter and fenced code, with their numbers.
func proseLines(_ text: String) -> [(Int, String)] {
    var out: [(Int, String)] = []
    var inFront = text.rustStarts(with: "---\n") || text.rustStarts(with: "---\r\n")
    var fence: String?
    for (i, line) in rustLines(text).enumerated() {
        if inFront {
            let t = line.rustTrimmedEnd
            if i > 0 && (t == "---" || t == "...") { inFront = false }
            continue
        }
        let trimmed = line.rustTrimmedStart
        if let f = fence {
            if trimmed.rustStarts(with: f) { fence = nil }
            continue
        }
        if trimmed.rustStarts(with: "```") {
            fence = "```"
            continue
        }
        if trimmed.rustStarts(with: "~~~") {
            fence = "~~~"
            continue
        }
        out.append((i, line))
    }
    return out
}

/// The frontmatter as a JSON object (Rust `meta::properties_json`).
func propertiesJSON(_ text: String) -> JSON {
    var map = JSON.Object()
    for entry in parseProperties(text).entries {
        let v: JSON
        switch entry.value {
        case .empty: v = .null
        case .bool(let b): v = .bool(b)
        case .number(let n): v = .double(n)
        case .date(let d): v = .string(d.description)
        case .text(let t): v = .string(t)
        case .list(let items): v = .strings(items)
        }
        map[entry.key] = v
    }
    return JSON(.object(map))
}

/// `# Heading` lines outside code: `[{level, text, line}]`.
func headings(_ text: String) -> JSON {
    var out: [JSON] = []
    for (lineNo, line) in proseLines(text) {
        let level = line.utf8.prefix { $0 == UInt8(ascii: "#") }.count
        guard (1...6).contains(level) else { continue }
        let rest = String(String.UnicodeScalarView(line.unicodeScalars.dropFirst(level)))
        guard let next = rest.unicodeScalars.first, next == " " || next == "\t" else { continue }
        let title = rest.rustTrimmed.rustTrimmingEnd("#").rustTrimmedEnd
        out.append(.object([("level", .int(level)), ("text", .string(title)), ("line", .int(lineNo))]))
    }
    return .array(out)
}

private let wikiPattern = Pattern(#"(!?)\[\[([^\]\n]+?)\]\]"#)
private let mdLinkPattern = Pattern(#"(!?)\[([^\]\n]*)\]\(([^)\p{White_Space}]+\.md)(?:#[^)\p{White_Space}]*)?\)"#)
/// `#tag` after the start, whitespace or `(`.
let tagPattern = Pattern(#"(?:^|[\p{White_Space}(])#([\p{L}\p{N}_/\-]+)"#)

/// A link found in a note.
struct RawLink: Sendable, Equatable {
    var target: String
    var display: String
    var line: Int
    var embed: Bool
}

/// `[[target|display]]` and `[display](target.md)` links outside code.
func rawLinks(_ text: String) -> [RawLink] {
    var out: [RawLink] = []
    for (lineNo, line) in proseLines(text) {
        if line.rustContains("[[") {
            for c in wikiPattern.captures(in: line) {
                let inner = c.groups[2] ?? ""
                let target: String
                let display: String
                if let (t, d) = inner.rustSplitOnce("|") {
                    (target, display) = (t.rustTrimmed, d.rustTrimmed)
                } else {
                    (target, display) = (inner.rustTrimmed, inner.rustTrimmed)
                }
                out.append(RawLink(target: target, display: display, line: lineNo, embed: c.groups[1] == "!"))
            }
        }
        if line.rustContains("](") {
            for c in mdLinkPattern.captures(in: line) {
                let target = (c.groups[3] ?? "").rustReplacing("%20", with: " ")
                if target.rustContains("://") { continue }
                out.append(RawLink(target: target, display: c.groups[2] ?? "", line: lineNo, embed: c.groups[1] == "!"))
            }
        }
    }
    return out
}

/// A note's links, resolved: `[{target, path, display, line, embed}]`.
func linksJSON(_ files: [FileEntry], _ text: String, from: String) -> JSON {
    linksJSON(FileTable(files), text, from: from)
}

/// A note's links, resolved against a listing table.
func linksJSON(_ files: FileTable, _ text: String, from: String) -> JSON {
    .array(rawLinks(text).map { l in
        .object([
            ("target", .string(l.target)), ("path", .string(resolveLink(files, l.target, from: from))),
            ("display", .string(l.display)), ("line", .int(l.line)), ("embed", .bool(l.embed)),
        ])
    })
}

/// Tags of a note, from its `tags` property and its text, without `#`
/// (each once, compared ASCII-case-insensitively; all-digit ones skipped).
func tags(_ text: String) -> [String] {
    var out: [String] = []
    func add(_ raw: String) {
        let t = raw.rustTrimmed.rustTrimmingStart("#")
        if t.isEmpty || t.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }) { return }
        if out.contains(where: { equalASCIIInsensitive($0, t) }) { return }
        out.append(t)
    }
    switch parseProperties(text).get("tags") {
    case .list(let items)?: items.forEach(add)
    case .text(let t)?:
        for piece in t.unicodeScalars.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "," || $0 == " " }) {
            add(String(String.UnicodeScalarView(piece)))
        }
    default: break
    }
    for (_, line) in proseLines(text) where line.rustContains("#") {
        // Not inside inline code.
        var outside = ""
        for (i, part) in line.rustSplit("`").enumerated() where i % 2 == 0 {
            outside += part
            outside += " "
        }
        for c in tagPattern.captures(in: outside) {
            add(c.groups[1] ?? "")
        }
    }
    return out
}

/// Rust `str::eq_ignore_ascii_case`.
func equalASCIIInsensitive(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8), y = Array(b.utf8)
    guard x.count == y.count else { return false }
    for (p, q) in zip(x, y) {
        let lp = (65...90).contains(p) ? p + 32 : p
        let lq = (65...90).contains(q) ? q + 32 : q
        if lp != lq { return false }
    }
    return true
}

/// The vault listing, indexed for link resolution (built once per listing;
/// the Rust code scans the list for every link).
struct FileTable: Sendable {
    let files: [FileEntry]
    /// Lowercased path → the first file with it.
    private let byPath: [String: Int]
    /// Lowercased name, and lowercased stem of notes → files, in listing order.
    private let byName: [String: [Int]]

    init(_ files: [FileEntry]) {
        self.files = files
        var byPath: [String: Int] = [:]
        var byName: [String: [Int]] = [:]
        for (i, f) in files.enumerated() {
            if byPath[f.pathLower] == nil { byPath[f.pathLower] = i }
            byName[f.nameLower, default: []].append(i)
            if f.ext == "md" && f.stemLower != f.nameLower {
                byName[f.stemLower, default: []].append(i)
            }
        }
        for (k, v) in byName where v.count > 1 { byName[k] = Array(Set(v)).sorted() }
        self.byPath = byPath
        self.byName = byName
    }

    /// The first file whose lowercased path is one of these.
    func first(path a: String, _ b: String) -> FileEntry? {
        let i = [byPath[a], byPath[b]].compactMap { $0 }.min()
        return i.map { files[$0] }
    }

    /// Files called `name` (lowercased): notes by stem, any file by full name.
    func named(_ name: String) -> [FileEntry] {
        (byName[name] ?? []).map { files[$0] }
    }
}

/// The file a link points to: an exact vault path (with or without `.md`),
/// else a note with that name, preferring one next to `from`, then the
/// shortest path.
func resolveLink(_ table: FileTable, _ link: String, from: String?) -> String? {
    let link = link.rustFirstPiece(before: ["#", "|"]).rustTrimmed.rustTrimmingStart("/")
    if link.isEmpty { return nil }
    let lower = link.lowercased()
    let withMD = lower.rustEnds(with: ".md") ? lower : "\(lower).md"
    if let f = table.first(path: withMD, lower) {
        return f.path
    }
    let name = lower.rustRSplitOnce("/")?.1 ?? lower
    let hasSlash = link.rustContains("/")
    let candidates = table.named(name).filter { f in
        ((f.ext == "md" && f.stemLower == name) || f.nameLower == name)
            && (!hasSlash || f.pathLower.rustEnds(with: withMD) || f.pathLower.rustEnds(with: lower))
    }
    let fromFolder = from.map { $0.rustRSplitOnce("/")?.0 ?? "" }
    if let f = candidates.first(where: { $0.folder == fromFolder }) {
        return f.path
    }
    // `min_by_key` keeps the first of equal keys.
    var best: FileEntry?
    var bestKey = (Int.max, Int.max)
    for f in candidates {
        let key = (f.path.utf8.count(where: { $0 == UInt8(ascii: "/") }), f.path.utf8.count)
        if key < bestKey {
            best = f
            bestKey = key
        }
    }
    return best?.path
}

/// `resolveLink` over a plain list (tests, one-off calls).
func resolveLink(_ files: [FileEntry], _ link: String, from: String?) -> String? {
    resolveLink(FileTable(files), link, from: from)
}
