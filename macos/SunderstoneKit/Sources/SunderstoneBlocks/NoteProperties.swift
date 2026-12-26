// The note's properties: its front matter, read and changed one at a time.
// Every other line of it stays as it is written.

import SunderstoneMarkdown

public struct NoteProperty: Hashable, Sendable, Identifiable {
    public enum Value: Hashable, Sendable {
        case empty
        case text(String)
        /// As written, so that `1.50` stays so.
        case number(String)
        case check(Bool)
        /// `2026-12-25`, or with a time after it.
        case date(String)
        case list([String])
    }
    public var key: String
    public var value: Value
    public var id: String { key }

    public init(_ key: String, _ value: Value) {
        self.key = key
        self.value = value
    }

    /// The properties of front matter with its `---` lines.
    public static func read(_ frontmatter: String) -> [NoteProperty] {
        guard !frontmatter.isEmpty else { return [] }
        var written: [String: String] = [:]
        var blocks: [String: String] = [:]
        let lines = frontmatter.split(separator: "\n", omittingEmptySubsequences: false)
        for (n, line) in lines.enumerated() {
            guard let c = line.first, !c.isWhitespace, c != "-", c != "#", let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmed.unquoted
            guard written[key] == nil else { continue }
            let value = line[line.index(after: colon)...].trimmed
            written[key] = value.unquoted
            if let b = block(value, lines[(n + 1)...]) { blocks[key] = b }
        }
        var seen = Set<String>()
        return parseProperties(frontmatter + "\n").entries.compactMap { e in
            guard seen.insert(e.key).inserted else { return nil }
            let raw = written[e.key] ?? ""
            let value: Value = switch e.value {
            case .empty: .empty
            case .bool(let b): .check(b)
            case .number: .number(raw)
            case .date: .date(raw)
            case .text(let s): .text(blocks[e.key] ?? s)
            case .list(let l): .list(l)
            }
            return NoteProperty(e.key, value)
        }
    }

    /// The text of several lines after `key: |` or `key: >`.
    private static func block(_ sign: Substring, _ below: ArraySlice<Substring>) -> String? {
        guard let c = sign.first, c == "|" || c == ">", sign.count < 4, sign.dropFirst().allSatisfy({ $0 == "-" || $0 == "+" || $0.isNumber }) else { return nil }
        var out: [Substring] = [], step: Int?
        for l in below {
            let own = l.prefix { $0 == " " }.count
            if l.trimmed.isEmpty {
                out.append("")
                continue
            }
            guard own > 0 else { break }
            step = step ?? own
            out.append(l.dropFirst(min(own, step!)))
        }
        while out.last?.isEmpty == true { out.removeLast() }
        return out.joined(separator: c == "|" ? "\n" : " ")
    }

    /// The front matter with `key` set to `value`; nil removes it.
    public static func set(_ frontmatter: String, _ key: String, _ value: Value?) -> String {
        let text = frontmatter.isEmpty || frontmatter.hasSuffix("\n") ? frontmatter : frontmatter + "\n"
        guard let value else { return removeProperty(text, key: key) }
        let line: String = switch value {
        case .empty: ""
        case .check(let b): b ? "true" : "false"
        case .number(let s), .date(let s): s
        case .text(let s): s.contains("\n") ? "|-" + s.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? "\n" : "\n  " + $0 }.joined() : quoted(s)
        case .list(let l): l.map { "\n  - " + quoted($0) }.joined()
        }
        let new = setProperty(text, key: key, value: line)
        return line.isEmpty || line.hasPrefix("\n") ? new.replacing("\n\(key): \n", with: "\n\(key):\n", maxReplacements: 1) : new
    }

    /// The front matter with a property called something else, in its place.
    public static func rename(_ frontmatter: String, _ key: String, to new: String) -> String {
        frontmatter.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            guard let colon = line.firstIndex(of: ":"), line[..<colon].trimmed.unquoted == key, line.first?.isWhitespace == false else { return String(line) }
            return new + line[colon...]
        }.joined(separator: "\n")
    }

    /// Text that YAML would read as something else gets quotes.
    static func quoted(_ s: String) -> String {
        let special = "[]{}#&*!|>'\"%@`,?:-~"
        var plain = !s.isEmpty && !special.contains(s.first!) && s == String(s[...].trimmed)
        if plain { plain = !s.contains(": ") && !s.contains(" #") && !s.contains("\n") && !s.hasSuffix(":") }
        if plain {
            // As it is, it must read as the same text (`2026-12-25`, `yes`).
            let back = parseProperties("---\nk: \(s)\n---\n").entries.first?.value
            plain = back == .text(s)
        }
        if plain { return s }
        return "\"" + s.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"").replacing("\n", with: " ") + "\""
    }
}

extension Substring {
    fileprivate var trimmed: Substring {
        var s = self
        while let c = s.first, c.isWhitespace { s.removeFirst() }
        while let c = s.last, c.isWhitespace { s.removeLast() }
        return s
    }

    fileprivate var unquoted: String {
        if count >= 2, let q = first, q == last, q == "\"" || q == "'" { return String(dropFirst().dropLast()) }
        return String(self)
    }
}
