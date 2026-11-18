// What Dataview knows about every note: a record per Markdown file with its
// frontmatter, inline fields (`key:: value`), tags, links, headings and
// list items (tasks included), kept up to date by file stamp. The engine
// hands records to the JavaScript runtime, which turns them into Dataview
// pages; it asks only for what changed since it last asked.
// (Rust: src/dataview/index.rs.)

import Foundation
import Darwin
import KonijnCore
import KonijnMarkdown

/// `[key:: value]` and `(key:: value)`.
private let bracketedPattern = Pattern(#"\[([^\[\]():]+?)::[ \t]*([^\]]*)\]|\(([^\[\]():]+?)::[ \t]*([^)]*)\)"#)
/// `key:: value` taking the whole line (after a quote, list marker or task box).
private let fullLinePattern = Pattern(#"^(?:[ \t]*>)*[ \t]*(?:(?:[-*+]|\d+[.)])[ \t]+(?:\[.\][ \t]+)?)?([^\[\]():`]+?)::[ \t]*(.*)\z"#)
private let blockIDPattern = Pattern(#"(?:^|\p{White_Space})\^([A-Za-z0-9-]+)\p{White_Space}*\z"#)

/// Inline fields of one line: `(key, raw value)`.
func inlineFields(_ line: String) -> [(String, String)] {
    var out: [(String, String)] = []
    let codeFree = stripCode(line)
    // Both patterns need a `::`.
    guard codeFree.rustContains("::") else { return out }
    for c in bracketedPattern.captures(in: codeFree) {
        let k: String
        let v: String
        if let a = c.groups[1], let b = c.groups[2] {
            (k, v) = (a, b)
        } else if let a = c.groups[3], let b = c.groups[4] {
            (k, v) = (a, b)
        } else {
            continue
        }
        if let key = cleanKey(k) { out.append((key, v.rustTrimmed)) }
    }
    if out.isEmpty, let c = fullLinePattern.firstCapture(in: codeFree), let key = cleanKey(c.groups[1] ?? "") {
        out.append((key, (c.groups[2] ?? "").rustTrimmed))
    }
    return out
}

/// A field name as written, without the markup around it (`**Due**`).
func cleanKey(_ raw: String) -> String? {
    let key = raw.rustTrimmed.rustTrimming { $0 == "*" || $0 == "_" || $0 == "~" || $0 == "=" }.rustTrimmed
    let plausible = !key.isEmpty && key.scalarCount <= 64 && !key.rustContains("://") && !key.rustStarts(with: "#")
    return plausible ? key : nil
}

/// The line with inline code blanked out (fields and tags in it don't
/// count): each backtick becomes a space, code one space per UTF-8 byte.
func stripCode(_ line: String) -> String {
    guard line.utf8.contains(UInt8(ascii: "`")) else { return line }
    var out = ""
    for (i, part) in line.rustSplit("`").enumerated() {
        if i > 0 { out += " " }
        if i % 2 == 0 {
            out += part
        } else {
            out += String(repeating: " ", count: part.utf8.count)
        }
    }
    return out
}

/// `#tags` of a line, outside inline code (all-digit ones skipped).
func lineTags(_ text: String) -> [String] {
    guard text.utf8.contains(UInt8(ascii: "#")) else { return [] }
    return tagPattern.captures(in: stripCode(text))
        .map { $0.groups[1] ?? "" }
        .filter { !$0.unicodeScalars.allSatisfy { ("0"..."9").contains($0) } }
        .map { "#\($0)" }
}

/// The list items of a note: tasks and plain items, with their nesting.
func lists(_ text: String, _ files: [FileEntry], path: String) -> [JSON] {
    lists(text, FileTable(files), path: path)
}

func lists(_ text: String, _ files: FileTable, path: String) -> [JSON] {
    let u = Array(text.utf16)
    let doc = Markdown.parse(utf16: u)
    var out: [JSON.Object] = []
    // (level, line) of the items above, to find each item's parent.
    var stack: [(level: Int, line: Int)] = []
    var section: String?
    var previousWasItem = false
    for (ix, line) in doc.lines.enumerated() {
        if case .heading = line.kind {
            section = string(u, line.content).rustTrimmed
        }
        let inCode: Bool = line.block.map { b in
            switch doc.blocks[b].kind {
            case .code, .comment, .frontmatter: true
            default: false
            }
        } ?? false
        guard let list = line.list, !inCode else {
            // A blank line or a paragraph ends a list (indented text continues it).
            let blank = line.kind == .blank
            if line.indentLevel == 0 && !blank {
                stack.removeAll()
            }
            if !blank && line.indentLevel > 0 && previousWasItem && !out.isEmpty {
                let count = out[out.count - 1]["lineCount"]?.number ?? 1
                out[out.count - 1]["lineCount"] = .int(Int(count) + 1)
                continue
            }
            previousWasItem = false
            continue
        }
        previousWasItem = true
        while let last = stack.last, last.level >= list.level {
            stack.removeLast()
        }
        let parent = stack.last?.line
        stack.append((list.level, ix))
        let raw = string(u, line.range)
        var content = string(u, line.content)
        let blockMatch = content.utf8.contains(UInt8(ascii: "^")) ? blockIDPattern.firstCapture(in: content) : nil
        let block = blockMatch?.groups[1]
        if let m = blockMatch {
            content = (content as NSString).substring(to: m.range.location)
        }
        let links: [JSON] = rawLinks(content).map { l in
            .object([
                ("target", .string(l.target)), ("path", .string(resolveLink(files, l.target, from: path))),
                ("display", .string(l.display)), ("embed", .bool(l.embed)),
            ])
        }
        let fields: [JSON] = inlineFields(content).map { .strings([$0.0, $0.1]) }
        var item = JSON.Object([
            ("line", .int(ix)),
            ("level", .int(list.level)),
            ("parent", parent.map { .int($0) } ?? .null),
            ("symbol", .string(string(u, list.marker))),
            ("text", .string(content.rustTrimmedEnd)),
            ("raw", .string(raw)),
            ("section", .string(section)),
            ("tags", .strings(lineTags(content))),
            ("links", .array(links)),
            ("fields", .array(fields)),
            ("block", .string(block)),
            ("lineCount", .int(1)),
            ("status", .null),
        ])
        if let box = list.task {
            item["status"] = .string(String(box.state))
            if let t = Tasks.parseTask(raw) {
                func day(_ d: LocalDate?) -> JSON { .string(d?.description) }
                item["dates"] = .object([
                    ("due", day(t.due)), ("scheduled", day(t.scheduled)), ("start", day(t.start)),
                    ("created", day(t.created)), ("completion", day(t.done)), ("cancelled", day(t.cancelled)),
                ])
                item["priority"] = .string(String(describing: t.priority).lowercased())
                item["recurrence"] = .string(t.recurrence)
            }
        }
        out.append(item)
    }
    return out.map { JSON(.object($0)) }
}

/// A note's record for the runtime (see `runtime.js`, `pageOf`).
func record(_ entry: FileEntry, _ text: String, _ files: [FileEntry]) -> JSON {
    record(entry, text, FileTable(files))
}

func record(_ entry: FileEntry, _ text: String, _ files: FileTable) -> JSON {
    let hasFront = text.rustStarts(with: "---\n") || text.rustStarts(with: "---\r\n")
    let frontmatter = hasFront ? propertiesJSON(text) : .null
    var fields: [JSON] = []
    for (lineNo, line) in proseLines(text) {
        for (k, v) in inlineFields(line) {
            fields.append(.array([.string(k), .string(v), .int(lineNo)]))
        }
    }
    return .object([
        ("path", .string(entry.path)),
        ("ctime", .int(entry.created)),
        ("mtime", .int(entry.modified)),
        ("size", .int(entry.size)),
        ("frontmatter", frontmatter),
        ("fields", .array(fields)),
        ("tags", .strings(tags(text).map { "#\($0)" })),
        ("links", linksJSON(files, text, from: entry.path)),
        ("headings", headings(text)),
        ("lists", .array(lists(text, files, path: entry.path))),
    ])
}

/// Every note's record, and what changed when. Lives on the Dataview
/// thread.
final class Index {
    private struct Rec {
        var stamp: (modified: UInt64, size: UInt64)
        /// The index generation at which this record last changed.
        var generation: UInt64
        /// The record as JSON text.
        var json: String
    }

    let root: URL
    /// The vault's files (the last listing), indexed for link resolution.
    private(set) var table = FileTable([])
    var files: [FileEntry] { table.files }
    private(set) var folders: [String] = []
    private var records: [String: Rec] = [:]
    /// Notes gone, with the generation they went at.
    private var removed: [(generation: UInt64, path: String)] = []
    /// Removals at or before this generation may be missing from `removed`.
    private var logStart: UInt64 = 0
    private(set) var generation: UInt64 = 0
    /// Files may have changed since the last refresh.
    var dirty = true

    init(root: URL) {
        self.root = root
    }

    /// List the vault again and re-read the notes whose stamp changed.
    func refresh() {
        guard dirty else { return }
        dirty = false
        let listing = listVault(root)
        let next = generation + 1
        var changed = false
        var seen = Set<String>()
        // Records are built with the new listing (links resolve against it).
        let files = FileTable(listing.files)
        for f in listing.files where f.ext == "md" {
            seen.insert(f.path)
            let stamp = (modified: f.modified, size: f.size)
            if let r = records[f.path], r.stamp == stamp { continue }
            guard let data = try? Data(contentsOf: root.appending(path: f.path)) else { continue }
            let text = Disk.decode(data).text
            records[f.path] = Rec(stamp: stamp, generation: next, json: record(f, text, files).text)
            changed = true
        }
        let gone = records.keys.filter { !seen.contains($0) }.sorted(by: utf8Less)
        for p in gone {
            records.removeValue(forKey: p)
            removed.append((next, p))
            changed = true
        }
        let structure = self.files.count != listing.files.count || self.folders != listing.folders
        table = files
        self.folders = listing.folders
        if changed || structure {
            generation = next
        }
        // Keep the removal log short: a runtime that is far behind gets everything.
        if removed.count > 4096 {
            logStart = removed[2047].generation
            removed.removeFirst(2048)
        }
    }

    /// Records changed after generation `since` (all of them for 0 or when
    /// the log doesn't reach back that far), as JSON text:
    /// `{gen, full, pages, removed, folders, files}`.
    func since(_ since: UInt64) -> String {
        let full = since == 0 || since > generation || since < logStart
        var out = "{\"gen\":\(generation),\"full\":\(full),\"pages\":["
        // Sorted, so the runtime sees pages in the same order every time
        // (the Rust index hands them out in hash order).
        let pages = records.filter { full || $0.value.generation > since }.sorted { utf8Less($0.key, $1.key) }
        for (i, page) in pages.enumerated() {
            if i > 0 { out += "," }
            out += page.value.json
        }
        out += "],\"removed\":"
        let gone = full ? [] : removed.filter { $0.generation > since }.map(\.path)
        JSON.strings(gone).write(into: &out)
        out += ",\"folders\":"
        JSON.strings(folders).write(into: &out)
        out += ",\"files\":"
        JSON.array(files.filter { $0.ext != "md" }.map { f in
            .object([("path", .string(f.path)), ("ctime", .int(f.created)), ("mtime", .int(f.modified)), ("size", .int(f.size))])
        }).write(into: &out)
        out += "}"
        return out
    }

    /// The text of a file in the vault (`nil` outside it or if unreadable).
    func read(_ rel: String) -> String? {
        guard let url = vaultPath(root, rel) else { return nil }
        var st = stat()
        guard stat(url.path(percentEncoded: false), &st) == 0, st.st_mode & S_IFMT != S_IFDIR,
              let data = try? Data(contentsOf: url)
        else { return nil }
        return Disk.decode(data).text
    }

    /// Re-read one note now if it changed (the note a block runs in).
    func touch(_ rel: String) {
        guard let rec = records[rel] else {
            dirty = true
            return
        }
        var st = stat()
        guard stat(root.appending(path: rel).path(percentEncoded: false), &st) == 0 else {
            dirty = true
            return
        }
        if millis(st.st_mtimespec) != rec.stamp.modified || UInt64(st.st_size) != rec.stamp.size {
            dirty = true
        }
    }
}
