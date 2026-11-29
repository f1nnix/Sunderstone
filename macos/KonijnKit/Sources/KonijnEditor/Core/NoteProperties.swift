// A note's properties as the inspector's Properties tab shows and edits
// them (Mac InspectorProperties.swift, iOS PanesView.swift): the YAML front
// matter's keys in order, each a checkbox (`true` / `false`), a list
// (`[a, b]` or `- item` lines, edited as "a, b") or text (as written,
// quotes taken off). Changing one rewrites that key's lines only
// (`setProperty` / `removeProperty`, KonijnMarkdown), quoting what YAML
// would otherwise read differently; the editor takes it as one edit, undone
// as one.

public import Foundation
public import KonijnMarkdown

public struct NoteProperty: Sendable, Equatable {
    public enum Value: Sendable, Equatable {
        case bool(Bool)
        case list([String])
        case text(String)
    }

    public var key: String
    public var value: Value

    public init(key: String, value: Value) {
        self.key = key
        self.value = value
    }

    /// The value as its field shows it (a list: "a, b").
    public var shown: String {
        switch value {
        case let .bool(b): b ? "true" : "false"
        case let .list(items): items.joined(separator: ", ")
        case let .text(t): t
        }
    }
}

public enum NoteProperties {
    /// The note's properties, in the order they are written.
    public static func read(_ doc: Document, text: NSString) -> [NoteProperty] {
        let typed = parseProperties(text as String)
        guard !typed.isEmpty else { return [] }
        // The scalars as written (a number or a date stays as it reads).
        var raw: [String: String] = [:]
        for l in doc.lines {
            guard case let .frontmatter(key?, value, nil) = l.kind else { continue }
            let k = unquote(text.substring(with: NSRange(location: key.lowerBound, length: key.count)))
            raw[k] = value.map { unquote(text.substring(with: NSRange(location: $0.lowerBound, length: $0.count))) } ?? ""
        }
        return typed.entries.map { e in
            switch e.value {
            case let .list(items): return NoteProperty(key: e.key, value: .list(items))
            case let .bool(b) where ["true", "false"].contains((raw[e.key] ?? "").lowercased()):
                return NoteProperty(key: e.key, value: .bool(b))
            default: return NoteProperty(key: e.key, value: .text(raw[e.key] ?? ""))
            }
        }
    }

    /// `text` with `key` set to what its field says now (`field`), in the
    /// shape it had (a list stays a list); nil when that changes nothing.
    public static func setting(_ text: String, _ p: NoteProperty, to field: String) -> String? {
        let value: String
        switch p.value {
        case .bool:
            value = field == "true" ? "true" : "false"
        case .list:
            let items = field.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if case let .list(old) = p.value, old == items { return nil }
            value = "[" + items.map { scalar($0, inList: true) }.joined(separator: ", ") + "]"
        case .text:
            guard field != p.shown else { return nil }
            value = scalar(field)
        }
        let next = setProperty(text, key: p.key, value: value)
        return next == text ? nil : next
    }

    /// `text` with a new property `key` (empty), or nil when the name is
    /// empty or taken.
    public static func adding(_ text: String, key: String, to existing: [NoteProperty]) -> String? {
        let k = key.trimmingCharacters(in: .whitespaces)
        guard !k.isEmpty, !k.contains(":"), !existing.contains(where: { $0.key.lowercased() == k.lowercased() }) else { return nil }
        return setProperty(text, key: k, value: "")
    }

    /// `text` without property `key`.
    public static func removing(_ text: String, key: String) -> String? {
        let next = removeProperty(text, key: key)
        return next == text ? nil : next
    }

    /// `s` as a YAML scalar that reads back as `s` (`inList`: an item of
    /// `[a, b]`): as it is when plain, else in double quotes.
    public static func scalar(_ s: String, inList: Bool = false) -> String {
        guard let first = s.first, let last = s.last else { return inList ? "\"\"" : "" }
        let special: Set<Character> = ["-", "?", ":", ",", "[", "]", "{", "}", "#", "&", "*", "!", "|", ">", "'", "\"", "%", "@", "`"]
        let needs = special.contains(first) || s.contains(": ") || s.contains(" #") || s.hasSuffix(":")
            || first.isWhitespace || last.isWhitespace
            || inList && s.contains(where: { ",[]{}".contains($0) })
        guard needs else { return s }
        return "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func unquote(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.count >= 2, let a = t.first, let z = t.last, a == z, a == "\"" || a == "'" else { return t }
        let inner = String(t.dropFirst().dropLast())
        return a == "\"" ? inner.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\") : inner.replacingOccurrences(of: "''", with: "'")
    }
}
