import Foundation

/// Obsidian-style search query: terms, "phrases", OR, -negation, (groups), /regex/,
/// operators file: path: content: tag: line:() block:() section:() task: task-todo: task-done:
/// match-case: ignore-case: and property filters [prop] / [prop:value].
indirect enum SearchNode {
    case text(String, caseSensitive: Bool)
    case regex(NSRegularExpression)
    case and([SearchNode])
    case or([SearchNode])
    case not(SearchNode)
    case op(String, SearchNode)
    case prop(String, SearchNode?)
    case all
}

struct SearchLineMatch: Identifiable {
    let id = UUID()
    var line: Int
    var text: String
    var ranges: [NSRange]
}

struct SearchResult: Identifiable {
    var id: URL { url }
    var url: URL
    var title: String
    var matches: [SearchLineMatch]
}

enum SearchSort: String, CaseIterable, Identifiable {
    case nameAsc, nameDesc, modifiedNew, modifiedOld, createdNew, createdOld
    var id: String { rawValue }
    var title: String {
        switch self {
        case .nameAsc: return "File name (A to Z)"
        case .nameDesc: return "File name (Z to A)"
        case .modifiedNew: return "Modified time (new to old)"
        case .modifiedOld: return "Modified time (old to new)"
        case .createdNew: return "Created time (new to old)"
        case .createdOld: return "Created time (old to new)"
        }
    }
}

struct SearchQueryParser {
    private var tokens: [String] = []
    private var pos = 0
    private let matchCase: Bool

    init(_ q: String, matchCase: Bool) {
        self.matchCase = matchCase
        tokens = SearchQueryParser.tokenize(q)
    }

    static func tokenize(_ q: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var i = q.startIndex
        func flush() { if !cur.isEmpty { out.append(cur); cur = "" } }
        while i < q.endIndex {
            let c = q[i]
            if c == "\"" {
                // quoted phrase (keeps quotes)
                var j = q.index(after: i)
                var s = "\""
                while j < q.endIndex && q[j] != "\"" {
                    if q[j] == "\\", q.index(after: j) < q.endIndex { j = q.index(after: j) }
                    s.append(q[j]); j = q.index(after: j)
                }
                s.append("\"")
                cur += s
                i = j < q.endIndex ? q.index(after: j) : j
                continue
            }
            if c == "/" && cur.isEmpty || (c == "/" && cur.hasSuffix(":")) {
                // regex /.../
                var j = q.index(after: i)
                var s = "/"
                while j < q.endIndex && q[j] != "/" {
                    if q[j] == "\\", q.index(after: j) < q.endIndex { s.append(q[j]); j = q.index(after: j) }
                    s.append(q[j]); j = q.index(after: j)
                }
                if j < q.endIndex {
                    s.append("/")
                    cur += s
                    i = q.index(after: j)
                    continue
                }
            }
            if c == "[" {
                flush()
                var j = q.index(after: i)
                var s = "["
                while j < q.endIndex && q[j] != "]" { s.append(q[j]); j = q.index(after: j) }
                s.append("]")
                out.append(s)
                i = j < q.endIndex ? q.index(after: j) : j
                continue
            }
            if c == "(" || c == ")" {
                if c == "(" && cur.hasSuffix(":") { cur.append(c); flush(); i = q.index(after: i); continue }
                flush(); out.append(String(c)); i = q.index(after: i); continue
            }
            if c == " " || c == "\t" { flush(); i = q.index(after: i); continue }
            cur.append(c)
            i = q.index(after: i)
        }
        flush()
        return out
    }

    mutating func parse() -> SearchNode {
        if tokens.isEmpty { return .all }
        return parseOr()
    }

    private mutating func parseOr() -> SearchNode {
        var parts = [parseAnd()]
        while pos < tokens.count && tokens[pos] == "OR" {
            pos += 1
            parts.append(parseAnd())
        }
        return parts.count == 1 ? parts[0] : .or(parts)
    }

    private mutating func parseAnd() -> SearchNode {
        var parts: [SearchNode] = []
        while pos < tokens.count && tokens[pos] != ")" && tokens[pos] != "OR" {
            parts.append(parseUnary())
        }
        return parts.count == 1 ? parts[0] : .and(parts)
    }

    private mutating func parseUnary() -> SearchNode {
        let t = tokens[pos]
        if t.hasPrefix("-") && t.count > 1 {
            tokens[pos] = String(t.dropFirst())
            return .not(parseUnary())
        }
        if t == "-" , pos + 1 < tokens.count, tokens[pos + 1] == "(" {
            pos += 1
            return .not(parseUnary())
        }
        return parsePrimary()
    }

    private mutating func parsePrimary() -> SearchNode {
        let t = tokens[pos]
        pos += 1
        if t == "(" {
            let inner = parseOr()
            if pos < tokens.count && tokens[pos] == ")" { pos += 1 }
            return inner
        }
        if t.hasPrefix("[") && t.hasSuffix("]") {
            let inner = String(t.dropFirst().dropLast())
            if let colon = inner.firstIndex(of: ":") {
                let key = String(inner[..<colon]).trimmingCharacters(in: .whitespaces)
                let value = String(inner[inner.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                var sub = SearchQueryParser(value, matchCase: matchCase)
                return .prop(key, sub.parse())
            }
            return .prop(inner.trimmingCharacters(in: .whitespaces), nil)
        }
        if let colon = t.firstIndex(of: ":"), !t.hasPrefix("\""), !t.hasPrefix("/") {
            let name = String(t[..<colon]).lowercased()
            let ops = ["file", "path", "content", "tag", "line", "block", "section", "task", "task-todo", "task-done", "match-case", "ignore-case"]
            if ops.contains(name) {
                let rest = String(t[t.index(after: colon)...])
                var operand: SearchNode
                if rest == "(" {
                    operand = parseOr()
                    if pos < tokens.count && tokens[pos] == ")" { pos += 1 }
                } else if rest.isEmpty {
                    operand = .all
                } else {
                    operand = term(rest, forceCase: name == "match-case" ? true : (name == "ignore-case" ? false : nil))
                }
                return .op(name, operand)
            }
        }
        return term(t, forceCase: nil)
    }

    private func term(_ t: String, forceCase: Bool?) -> SearchNode {
        let cs = forceCase ?? matchCase
        if t.count >= 2 && t.hasPrefix("/") && t.hasSuffix("/") {
            let pattern = String(t.dropFirst().dropLast())
            if let re = try? NSRegularExpression(pattern: pattern, options: cs ? [] : [.caseInsensitive]) { return .regex(re) }
        }
        if t.count >= 2 && t.hasPrefix("\"") && t.hasSuffix("\"") {
            return .text(String(t.dropFirst().dropLast()), caseSensitive: cs)
        }
        return .text(t, caseSensitive: cs)
    }
}

/// Evaluates search queries against the vault index.
struct SearchEngine {
    let vault: Vault

    func run(_ query: String, matchCase: Bool, sort: SearchSort) -> [SearchResult] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        var parser = SearchQueryParser(q, matchCase: matchCase)
        let node = parser.parse()
        var results: [SearchResult] = []
        let metas = vault.notes.values
        for m in metas {
            let ctx = NoteContext(meta: m, vault: vault)
            if eval(node, ctx, scope: .note) {
                results.append(SearchResult(url: m.url, title: m.title, matches: highlights(node, ctx)))
            }
        }
        // non-note files match by name/path only
        for u in vault.files where u.pathExtension.lowercased() != "md" {
            let name = u.lastPathComponent
            if evalNameOnly(node, name: name, path: vault.relativePath(u)) {
                results.append(SearchResult(url: u, title: name, matches: []))
            }
        }
        switch sort {
        case .nameAsc: results.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .nameDesc: results.sort { $0.title.localizedStandardCompare($1.title) == .orderedDescending }
        case .modifiedNew: results.sort { (vault.notes[$0.url]?.modified ?? .distantPast) > (vault.notes[$1.url]?.modified ?? .distantPast) }
        case .modifiedOld: results.sort { (vault.notes[$0.url]?.modified ?? .distantPast) < (vault.notes[$1.url]?.modified ?? .distantPast) }
        case .createdNew: results.sort { (vault.notes[$0.url]?.created ?? .distantPast) > (vault.notes[$1.url]?.created ?? .distantPast) }
        case .createdOld: results.sort { (vault.notes[$0.url]?.created ?? .distantPast) < (vault.notes[$1.url]?.created ?? .distantPast) }
        }
        return results
    }

    struct NoteContext {
        let meta: NoteMeta
        let lines: [String]
        let name: String
        let path: String

        init(meta: NoteMeta, vault: Vault) {
            self.meta = meta
            self.lines = meta.text.components(separatedBy: "\n")
            self.name = meta.url.lastPathComponent
            self.path = vault.relativePath(meta.url)
        }
    }

    enum Scope { case note, content, text(String) }

    private func matches(_ node: SearchNode, in s: String) -> Bool {
        switch node {
        case .text(let t, let cs):
            return s.range(of: t, options: cs ? [] : [.caseInsensitive, .diacriticInsensitive]) != nil
        case .regex(let re):
            return re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
        case .and(let parts): return parts.allSatisfy { matches($0, in: s) }
        case .or(let parts): return parts.contains { matches($0, in: s) }
        case .not(let n): return !matches(n, in: s)
        case .all: return true
        case .op(let name, let n):
            if name == "match-case" || name == "ignore-case" { return matches(n, in: s) }
            return matches(n, in: s)
        case .prop: return false
        }
    }

    private func eval(_ node: SearchNode, _ ctx: NoteContext, scope: Scope) -> Bool {
        switch node {
        case .all: return true
        case .text, .regex:
            if case .text(let unit) = scope { return matches(node, in: unit) }
            if matches(node, in: ctx.meta.text) { return true }
            if case .note = scope { return matches(node, in: ctx.name) }
            return false
        case .and(let parts): return parts.allSatisfy { eval($0, ctx, scope: scope) }
        case .or(let parts): return parts.contains { eval($0, ctx, scope: scope) }
        case .not(let n): return !eval(n, ctx, scope: scope)
        case .prop(let key, let value):
            guard let p = ctx.meta.properties.first(where: { $0.0.lowercased() == key.lowercased() }) else { return false }
            guard let value else { return true }
            if case .text(let t, _) = value, t.lowercased() == "null" { return p.1.isEmpty }
            return matches(value, in: p.1)
        case .op(let name, let n):
            switch name {
            case "file": return matches(n, in: ctx.name)
            case "path": return matches(n, in: ctx.path)
            case "content": return matches(n, in: ctx.meta.text)
            case "match-case", "ignore-case": return eval(n, ctx, scope: scope)
            case "tag":
                return ctx.meta.tags.contains { tag in
                    var needle: String
                    if case .text(let t, _) = n { needle = t } else { return matches(n, in: "#" + tag) }
                    if needle.hasPrefix("#") { needle.removeFirst() }
                    let lt = tag.lowercased(), ln = needle.lowercased()
                    return lt == ln || lt.hasPrefix(ln + "/")
                }
            case "line":
                return ctx.lines.contains { eval(n, ctx, scope: .text($0)) }
            case "block":
                return blocks(ctx).contains { eval(n, ctx, scope: .text($0)) }
            case "section":
                return sections(ctx).contains { eval(n, ctx, scope: .text($0)) }
            case "task", "task-todo", "task-done":
                return ctx.lines.contains { line in
                    let t = line.trimmingCharacters(in: .whitespaces)
                    guard let state = taskState(t) else { return false }
                    if name == "task-todo" && state != " " { return false }
                    if name == "task-done" && state == " " { return false }
                    return eval(n, ctx, scope: .text(line))
                }
            default: return false
            }
        }
    }

    private func evalNameOnly(_ node: SearchNode, name: String, path: String) -> Bool {
        switch node {
        case .text, .regex: return matches(node, in: name)
        case .and(let parts): return parts.allSatisfy { evalNameOnly($0, name: name, path: path) }
        case .or(let parts): return parts.contains { evalNameOnly($0, name: name, path: path) }
        case .not(let n): return !evalNameOnly(n, name: name, path: path)
        case .op(let op, let n):
            if op == "file" { return matches(n, in: name) }
            if op == "path" { return matches(n, in: path) }
            return false
        default: return false
        }
    }

    private func taskState(_ t: String) -> Character? {
        let chars = Array(t)
        guard chars.count >= 5, "-*+".contains(chars[0]) || chars[0].isNumber, let open = chars.firstIndex(of: "["), open + 2 < chars.count, chars[open + 2] == "]" else { return nil }
        return chars[open + 1]
    }

    private func blocks(_ ctx: NoteContext) -> [String] {
        ctx.meta.text.components(separatedBy: "\n\n")
    }

    private func sections(_ ctx: NoteContext) -> [String] {
        var out: [String] = []
        var cur: [String] = []
        for l in ctx.lines {
            if l.hasPrefix("#") && l.drop(while: { $0 == "#" }).hasPrefix(" ") {
                out.append(cur.joined(separator: "\n"))
                cur = []
            }
            cur.append(l)
        }
        out.append(cur.joined(separator: "\n"))
        return out
    }

    /// Positive text terms used to highlight matching lines.
    private func positiveTerms(_ node: SearchNode, into out: inout [SearchNode]) {
        switch node {
        case .text, .regex: out.append(node)
        case .and(let p), .or(let p): p.forEach { positiveTerms($0, into: &out) }
        case .op(let name, let n):
            if ["content", "line", "block", "section", "task", "task-todo", "task-done", "match-case", "ignore-case"].contains(name) { positiveTerms(n, into: &out) }
            if name == "tag", case .text(let t, let cs) = n { out.append(.text(t.hasPrefix("#") ? t : "#" + t, caseSensitive: cs)) }
        default: break
        }
    }

    private func highlights(_ node: SearchNode, _ ctx: NoteContext) -> [SearchLineMatch] {
        var terms: [SearchNode] = []
        positiveTerms(node, into: &terms)
        guard !terms.isEmpty else { return [] }
        var out: [SearchLineMatch] = []
        for (i, line) in ctx.lines.enumerated() {
            let ns = line as NSString
            var ranges: [NSRange] = []
            for t in terms {
                switch t {
                case .text(let s, let cs):
                    guard !s.isEmpty else { continue }
                    var search = NSRange(location: 0, length: ns.length)
                    while true {
                        let r = ns.range(of: s, options: cs ? [] : [.caseInsensitive, .diacriticInsensitive], range: search)
                        if r.location == NSNotFound { break }
                        ranges.append(r)
                        search = NSRange(location: r.max, length: ns.length - r.max)
                    }
                case .regex(let re):
                    for m in re.matches(in: line, range: NSRange(location: 0, length: ns.length)) where m.range.length > 0 { ranges.append(m.range) }
                default: break
                }
            }
            if !ranges.isEmpty { out.append(SearchLineMatch(line: i, text: line, ranges: ranges)) }
            if out.count >= 30 { break }
        }
        return out
    }
}
