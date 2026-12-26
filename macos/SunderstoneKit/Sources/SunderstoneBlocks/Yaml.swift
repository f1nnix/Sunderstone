// As much of YAML as Obsidian writes in a `.base` file: maps, lists, plain
// and quoted text, `[a, b]`, `{a: b}`, `|` and `>`.

public indirect enum Yaml: Hashable, Sendable {
    case none
    case text(String)
    /// In quotes: never a number or a `true`.
    case quoted(String)
    case list([Yaml])
    case map([(key: String, value: Yaml)])

    public static func == (a: Yaml, b: Yaml) -> Bool {
        switch (a, b) {
        case (.none, .none): true
        case (.text(let x), .text(let y)), (.quoted(let x), .quoted(let y)): x == y
        case (.list(let x), .list(let y)): x == y
        case (.map(let x), .map(let y)): x.count == y.count && zip(x, y).allSatisfy { $0.key == $1.key && $0.value == $1.value }
        default: false
        }
    }

    public func hash(into h: inout Hasher) {
        switch self {
        case .none: h.combine(0)
        case .text(let s), .quoted(let s): h.combine(s)
        case .list(let l): h.combine(l)
        case .map(let m): for e in m { h.combine(e.key); h.combine(e.value) }
        }
    }

    public subscript(_ key: String) -> Yaml? {
        guard case .map(let m) = self else { return nil }
        return m.first { $0.key == key }?.value
    }

    public var string: String? {
        switch self {
        case .text(let s), .quoted(let s): s
        default: nil
        }
    }

    public var items: [Yaml] { if case .list(let l) = self { l } else { [] } }
    public var entries: [(key: String, value: Yaml)] { if case .map(let m) = self { m } else { [] } }
    public var number: Double? { if case .text(let s) = self { Double(s) } else { nil } }

    public init(_ text: String) {
        var r = Reader(text)
        self = r.block(0)
    }

    private struct Line {
        var indent: Int
        var text: Substring
    }

    private struct Reader {
        var lines: [Line] = []
        var i = 0

        init(_ text: String) {
            for l in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let l = l.last == "\r" ? l.dropLast() : l
                let body = l.drop { $0 == " " }
                lines.append(Line(indent: l.count - body.count, text: body))
            }
        }

        private mutating func skip() {
            while i < lines.count, lines[i].text.isEmpty || lines[i].text.first == "#" || lines[i].text == "---" || lines[i].text.allSatisfy({ $0 == " " || $0 == "\t" }) { i += 1 }
        }

        private static func isItem(_ s: Substring) -> Bool { s == "-" || s.hasPrefix("- ") }

        mutating func block(_ least: Int) -> Yaml {
            skip()
            guard i < lines.count, lines[i].indent >= least else { return .none }
            let at = lines[i].indent
            if Self.isItem(lines[i].text) { return list(at) }
            if Self.key(lines[i].text) != nil { return map(at) }
            let s = lines[i].text
            i += 1
            return Self.scalar(s)
        }

        private mutating func list(_ at: Int) -> Yaml {
            var out: [Yaml] = []
            while true {
                skip()
                guard i < lines.count, lines[i].indent == at, Self.isItem(lines[i].text) else { break }
                let rest = lines[i].text.dropFirst().drop { $0 == " " }
                if rest.isEmpty || rest.first == "#" {
                    i += 1
                    out.append(block(at + 1))
                } else if Self.isItem(rest) || Self.key(rest) != nil {
                    // `- a: b`: the map starts where its first key stands.
                    lines[i] = Line(indent: at + lines[i].text.count - rest.count, text: rest)
                    out.append(block(at + 1))
                } else {
                    i += 1
                    out.append(value(rest, at))
                }
            }
            return .list(out)
        }

        private mutating func map(_ at: Int) -> Yaml {
            var out: [(key: String, value: Yaml)] = []
            while true {
                skip()
                guard i < lines.count, lines[i].indent == at, let (key, rest) = Self.key(lines[i].text) else { break }
                i += 1
                if rest.isEmpty || rest.first == "#" {
                    skip()
                    // A list may stand as far left as its key.
                    if i < lines.count, lines[i].indent == at, Self.isItem(lines[i].text) { out.append((key, list(at))) } else { out.append((key, block(at + 1))) }
                } else {
                    out.append((key, value(rest, at)))
                }
            }
            // A line that is none of it isn't read twice.
            if i < lines.count, lines[i].indent >= at, out.isEmpty { i += 1 }
            return .map(out)
        }

        private mutating func value(_ s: Substring, _ at: Int) -> Yaml {
            guard let c = s.first, c == "|" || c == ">", s.dropFirst().allSatisfy({ $0 == "-" || $0 == "+" || $0.isNumber || $0 == " " }) else { return Self.scalar(s) }
            var body: [Substring] = [], least = Int.max
            while i < lines.count, lines[i].text.isEmpty || lines[i].indent > at {
                if !lines[i].text.isEmpty { least = min(least, lines[i].indent) }
                i += 1
                body.append(lines[i - 1].text.isEmpty ? "" : String(repeating: " ", count: max(0, lines[i - 1].indent - least)) + lines[i - 1].text)
            }
            while body.last?.isEmpty == true { body.removeLast() }
            return .quoted(body.joined(separator: c == "|" ? "\n" : " "))
        }

        /// `key: rest`, with the colon outside quotes and brackets.
        private static func key(_ s: Substring) -> (String, Substring)? {
            guard let f = s.first else { return nil }
            var j = s.startIndex
            if f == "\"" || f == "'" {
                guard let (text, end) = quoted(s) else { return nil }
                j = end
                while j < s.endIndex, s[j] == " " { j = s.index(after: j) }
                guard j < s.endIndex, s[j] == ":" else { return nil }
                let after = s.index(after: j)
                guard after == s.endIndex || s[after] == " " else { return nil }
                return (text, trimmed(s[after...]))
            }
            guard f != "[", f != "{" else { return nil }
            while j < s.endIndex {
                if s[j] == ":" {
                    let after = s.index(after: j)
                    if after == s.endIndex || s[after] == " " { return (String(trimmed(s[..<j])), trimmed(s[after...])) }
                }
                if s[j] == "#", j > s.startIndex, s[s.index(before: j)] == " " { return nil }
                j = s.index(after: j)
            }
            return nil
        }

        private static func quoted(_ s: Substring) -> (String, Substring.Index)? {
            guard let q = s.first else { return nil }
            var out = "", j = s.index(after: s.startIndex)
            while j < s.endIndex {
                let c = s[j], next = s.index(after: j)
                if c == q {
                    guard q == "'", next < s.endIndex, s[next] == "'" else { return (out, next) }
                    out.append("'")
                    j = s.index(after: next)
                } else if c == "\\", q == "\"", next < s.endIndex {
                    switch s[next] {
                    case "n": out.append("\n")
                    case "t": out.append("\t")
                    default: out.append(s[next])
                    }
                    j = s.index(after: next)
                } else {
                    out.append(c)
                    j = next
                }
            }
            return nil
        }

        private static func scalar(_ s: Substring) -> Yaml {
            let s = trimmed(s)
            guard let f = s.first else { return .none }
            if f == "\"" || f == "'", let (t, end) = quoted(s), trimmed(s[end...]).isEmpty || trimmed(s[end...]).first == "#" { return .quoted(t) }
            if f == "[" || f == "{" {
                var j = s.startIndex
                if let v = flow(s, &j) { return v }
            }
            var t = s
            if let hash = s.firstRange(of: " #") { t = trimmed(s[..<hash.lowerBound]) }
            return t == "~" || t == "null" ? .none : .text(String(t))
        }

        private static func flow(_ s: Substring, _ j: inout Substring.Index) -> Yaml? {
            func space() { while j < s.endIndex, s[j] == " " { j = s.index(after: j) } }
            space()
            guard j < s.endIndex else { return nil }
            let open = s[j]
            if open == "[" || open == "{" {
                let close: Character = open == "[" ? "]" : "}"
                var list: [Yaml] = [], map: [(key: String, value: Yaml)] = []
                j = s.index(after: j)
                while true {
                    space()
                    guard j < s.endIndex else { return nil }
                    if s[j] == close {
                        j = s.index(after: j)
                        return open == "[" ? .list(list) : .map(map)
                    }
                    if s[j] == "," {
                        j = s.index(after: j)
                        continue
                    }
                    guard let v = flow(s, &j) else { return nil }
                    if open == "{" {
                        space()
                        guard j < s.endIndex, s[j] == ":", let k = v.string else { return nil }
                        j = s.index(after: j)
                        guard let value = flow(s, &j) else { return nil }
                        map.append((k, value))
                    } else {
                        list.append(v)
                    }
                }
            }
            if open == "\"" || open == "'" {
                guard let (t, end) = quoted(s[j...]) else { return nil }
                j = end
                return .quoted(t)
            }
            let from = j
            while j < s.endIndex, !",]}".contains(s[j]), !(s[j] == ":" && s.index(after: j) < s.endIndex && s[s.index(after: j)] == " ") { j = s.index(after: j) }
            let t = trimmed(s[from..<j])
            return t.isEmpty || t == "null" || t == "~" ? Yaml.none : .text(String(t))
        }

        private static func trimmed(_ s: Substring) -> Substring {
            var s = s.drop { $0 == " " || $0 == "\t" }
            while let c = s.last, c == " " || c == "\t" { s.removeLast() }
            return s
        }
    }
}
