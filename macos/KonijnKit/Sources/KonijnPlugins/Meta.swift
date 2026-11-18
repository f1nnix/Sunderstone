// Note metadata for plugins (`app.metadata`, `app.vault.resolveLink`):
// properties, headings, links and tags, read the way Obsidian reads them
// (src/plugins/meta.rs). Runs on the plugin thread; the vault-wide parts are
// cached per file. Line numbers are zero-based; text is matched per line.

import Foundation
import KonijnCore
import KonijnMarkdown

enum Meta {
    static let wiki = try! NSRegularExpression(pattern: #"(!?)\[\[([^\]\n]+?)\]\]"#)
    static let mdLink = try! NSRegularExpression(pattern: #"(!?)\[([^\]\n]*)\]\(([^)\s]+\.md)(?:#[^)\s]*)?\)"#)
    static let tag = try! NSRegularExpression(pattern: #"(?:^|[\s(])#([\p{L}\p{N}_/\-]+)"#)

    /// Rust's `str::lines`: split at `\n`, drop a `\r` before it, no empty
    /// last line after a final newline.
    static func lines(_ text: String) -> [Substring] {
        // By scalars: "\r\n" is a single Character.
        var out: [Substring] = []
        let u = text.unicodeScalars
        var start = u.startIndex
        var i = u.startIndex
        func push(_ end: String.Index, newline: Bool = true) {
            var e = end
            if newline, e > start, u[u.index(before: e)] == "\r" { e = u.index(before: e) }
            out.append(text[start..<e])
        }
        while i < u.endIndex {
            if u[i] == "\n" {
                push(i)
                start = u.index(after: i)
            }
            i = u.index(after: i)
        }
        if start < u.endIndex { push(u.endIndex, newline: false) }
        return out
    }

    /// Lines outside the frontmatter and fenced code, with their numbers.
    static func proseLines(_ text: String) -> [(Int, Substring)] {
        var out: [(Int, Substring)] = []
        var inFront = text.hasPrefix("---\n") || text.hasPrefix("---\r\n")
        var fence: String?
        for (i, line) in lines(text).enumerated() {
            if inFront {
                let t = trimEnd(line)
                if i > 0 && (t == "---" || t == "...") { inFront = false }
                continue
            }
            let trimmed = line.drop { $0.isWhitespace }
            if let f = fence {
                if trimmed.hasPrefix(f) { fence = nil }
                continue
            }
            if trimmed.hasPrefix("```") {
                fence = "```"
                continue
            }
            if trimmed.hasPrefix("~~~") {
                fence = "~~~"
                continue
            }
            out.append((i, line))
        }
        return out
    }

    static func trimEnd(_ s: Substring) -> Substring {
        var s = s
        while let last = s.last, last.isWhitespace { s.removeLast() }
        return s
    }

    static func trim(_ s: Substring) -> Substring {
        trimEnd(s.drop { $0.isWhitespace })
    }

    /// Frontmatter as JSON: dates become `YYYY-MM-DD`, empty values `null`.
    static func propertiesJSON(_ text: String) -> JSONValue {
        var o = JSONObject()
        for e in parseProperties(text).entries {
            let v: JSONValue
            switch e.value {
            case .empty: v = .null
            case .bool(let b): v = .bool(b)
            case .number(let n): v = .number(n)
            case .date(let d): v = .string(d.description)
            case .text(let t): v = .string(t)
            case .list(let items): v = .strings(items)
            }
            o[e.key] = v
        }
        return .object(o)
    }

    /// `{ level, text, line }` of ATX headings outside frontmatter and fences.
    static func headings(_ text: String) -> JSONValue {
        var out: [JSONValue] = []
        for (n, line) in proseLines(text) {
            let level = line.prefix { $0 == "#" }.count
            guard (1...6).contains(level) else { continue }
            let rest = line.dropFirst(level)
            guard let first = rest.first, first == " " || first == "\t" else { continue }
            var title = trim(rest)
            while title.hasSuffix("#") { title.removeLast() }
            out.append(["level": .int(level), "text": .string(String(trimEnd(title))), "line": .int(n)])
        }
        return .array(out)
    }

    struct RawLink: Equatable {
        var target: String
        var display: String
        var line: Int
        var embed: Bool
    }

    /// `[[target|display]]` and `[display](target.md)` links (not URLs).
    static func rawLinks(_ text: String) -> [RawLink] {
        var out: [RawLink] = []
        for (n, line) in proseLines(text) {
            let s = String(line)
            let ns = s as NSString
            let all = NSRange(location: 0, length: ns.length)
            for m in wiki.matches(in: s, range: all) {
                let inner = ns.substring(with: m.range(at: 2))
                let target: String, display: String
                if let bar = inner.firstIndex(of: "|") {
                    target = String(trim(inner[..<bar]))
                    display = String(trim(inner[inner.index(after: bar)...]))
                } else {
                    target = String(trim(inner[...]))
                    display = target
                }
                out.append(RawLink(target: target, display: display, line: n, embed: m.range(at: 1).length > 0))
            }
            for m in mdLink.matches(in: s, range: all) {
                let target = ns.substring(with: m.range(at: 3)).replacing("%20", with: " ")
                if target.contains("://") { continue }
                out.append(RawLink(target: target, display: ns.substring(with: m.range(at: 2)), line: n, embed: m.range(at: 1).length > 0))
            }
        }
        return out
    }

    static func linksJSON(_ files: [FileEntry], _ text: String, from: String) -> JSONValue {
        .array(rawLinks(text).map { l in
            [
                "target": .string(l.target), "path": .string(resolveLink(files, l.target, from: from)),
                "display": .string(l.display), "line": .int(l.line), "embed": .bool(l.embed),
            ]
        })
    }

    /// Tags of a note, from its `tags` property and its text, without `#`:
    /// unique ignoring ASCII case, never all digits, not in inline code.
    static func tags(_ text: String) -> [String] {
        var out: [String] = []
        func add(_ t: Substring) {
            let t = trim(t).drop { $0 == "#" }
            guard !t.isEmpty, !t.allSatisfy({ $0.isASCII && $0.isNumber }),
                  !out.contains(where: { equalASCIIIgnoringCase($0, t) })
            else { return }
            out.append(String(t))
        }
        switch parseProperties(text)["tags"] {
        case .list(let items)?: items.forEach { add($0[...]) }
        case .text(let t)?: t.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "," || $0 == " " }).forEach(add)
        default: break
        }
        for (_, line) in proseLines(text) {
            var outside = ""
            for (i, part) in line.split(separator: "`", omittingEmptySubsequences: false).enumerated() where i % 2 == 0 {
                outside += part
                outside += " "
            }
            let ns = outside as NSString
            for m in tag.matches(in: outside, range: NSRange(location: 0, length: ns.length)) {
                add(ns.substring(with: m.range(at: 1))[...])
            }
        }
        return out
    }

    static func equalASCIIIgnoringCase(_ a: some StringProtocol, _ b: some StringProtocol) -> Bool {
        func lower(_ c: UInt8) -> UInt8 { c >= 0x41 && c <= 0x5A ? c + 0x20 : c }
        let x = Array(a.utf8), y = Array(b.utf8)
        return x.count == y.count && zip(x, y).allSatisfy { lower($0) == lower($1) }
    }

    /// The file a link points to: an exact vault path (with or without
    /// `.md`), else a note (or file) with that name, preferring one in
    /// `from`'s folder, then the fewest path segments, then the shortest path.
    static func resolveLink(_ files: [FileEntry], _ link: String, from: String?) -> String? {
        let head = link.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "#" || $0 == "|" }).first ?? ""
        let link = String(trim(head).drop { $0 == "/" })
        if link.isEmpty { return nil }
        let lower = link.lowercased()
        let withMD = lower.hasSuffix(".md") ? lower : lower + ".md"
        if let f = files.first(where: { $0.path.lowercased() == withMD || $0.path.lowercased() == lower }) {
            return f.path
        }
        let name = lower.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? lower
        let candidates = files.filter { f in
            (f.ext == "md" && f.stem.lowercased() == name) || f.name.lowercased() == name
        }.filter { f in
            !link.contains("/") || f.path.lowercased().hasSuffix(withMD) || f.path.lowercased().hasSuffix(lower)
        }
        let fromFolder = from.map { f in f.lastIndex(of: "/").map { String(f[..<$0]) } ?? "" }
        if let f = candidates.first(where: { $0.folder == fromFolder }) { return f.path }
        func key(_ f: FileEntry) -> (Int, Int) { (f.path.utf8.count(where: { $0 == UInt8(ascii: "/") }), f.path.utf8.count) }
        return candidates.min { key($0) < key($1) }?.path
    }

    /// The shortest link text that finds `path`: its name, or its path when
    /// another note has the same name.
    static func linkTo(_ files: [FileEntry], _ path: String) -> String {
        guard let file = files.first(where: { $0.path == path }) else { return dropMD(path) }
        let clash = files.count(where: { $0.ext == "md" && equalASCIIIgnoringCase($0.stem, file.stem) }) > 1
        switch (file.ext == "md", clash) {
        case (true, false): return file.stem
        case (true, true): return dropMD(path)
        case (false, false): return file.name
        case (false, true): return path
        }
    }

    /// `trim_end_matches(".md")`.
    static func dropMD(_ s: String) -> String {
        var s = s
        while s.hasSuffix(".md") { s.removeLast(3) }
        return s
    }

    /// A note's text from disk, decoded like a note (nil if unreadable).
    static func read(_ url: URL) -> String? {
        (try? Data(contentsOf: url)).map { Disk.decode($0).text }
    }
}

/// Every note's links and tags, kept up to date by file stamp (modified, size).
struct MetaCache {
    struct Parsed {
        var stamp: (UInt64, UInt64)
        var links: [String]
        var tags: [String]
    }

    var notes: [String: Parsed] = [:]

    mutating func refresh(_ root: URL, _ files: [FileEntry]) {
        var seen = Set<String>()
        for f in files where f.ext == "md" {
            seen.insert(f.path)
            let stamp = (f.modified, f.size)
            if let p = notes[f.path], p.stamp == stamp { continue }
            guard let text = Meta.read(root.appending(path: f.path)) else { continue }
            notes[f.path] = Parsed(stamp: stamp, links: Meta.rawLinks(text).map(\.target), tags: Meta.tags(text))
        }
        notes = notes.filter { seen.contains($0.key) }
    }

    /// Notes linking to `path`, sorted.
    func backlinks(_ files: [FileEntry], _ path: String) -> [String] {
        notes.filter { from, p in
            p.links.contains { Meta.resolveLink(files, $0, from: from) == path }
        }.map(\.key).sorted(by: byteOrder)
    }

    /// `{ tag, count }`, most used first, then by name.
    func allTags() -> JSONValue {
        var counts: [String: Int] = [:]
        for p in notes.values {
            for t in p.tags { counts[t, default: 0] += 1 }
        }
        let list = counts.sorted { a, b in a.value != b.value ? a.value > b.value : byteOrder(a.key, b.key) }
        return .array(list.map { ["tag": .string($0.key), "count": .int($0.value)] })
    }
}
