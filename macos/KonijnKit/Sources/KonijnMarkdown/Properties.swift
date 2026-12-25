// Note properties: the YAML frontmatter at the top of a note, as Obsidian
// reads it (the Properties view).
//
// Only the shapes Obsidian itself writes are understood: `key: value`
// scalars (text, numbers, `true`/`false`, dates), inline lists `[a, b]` and
// block lists (`key:` followed by `  - item` lines). That covers what notes
// hold in practice; anything else is kept as text.
//
// `setProperty` and `removeProperty` change one key and leave every other
// line of the note untouched, creating or removing the frontmatter block as
// needed. They take and return whole note texts (no offsets).

/// A note's properties, in the order they are written.
public struct Properties: Sendable, Hashable {
    /// A property value.
    public enum Value: Sendable, Hashable {
        /// Nothing, `~` or `null`.
        case empty
        /// `true`/`false`, `yes`/`no`, `on`/`off` (any ASCII case).
        case bool(Bool)
        /// Anything Rust's `f64` parser accepts (`3`, `1.5e3`, `inf`).
        case number(Double)
        /// A value whose first ten bytes are a `YYYY-MM-DD` date.
        case date(LocalDate)
        /// Anything else (quotes stripped).
        case text(String)
        /// `[a, b]` or `key:` followed by `  - item` lines.
        case list([String])

        /// The value of a `.bool`.
        public var asBool: Bool? {
            if case .bool(let b) = self { return b }
            return nil
        }
    }

    /// One `key: value` entry.
    public struct Entry: Sendable, Hashable {
        /// The key as written (without surrounding double quotes).
        public var key: String
        public var value: Value

        /// An entry from its parts.
        public init(key: String, value: Value) {
            self.key = key
            self.value = value
        }
    }

    /// Every property in written order.
    public var entries: [Entry]

    /// Properties from their entries.
    public init(entries: [Entry] = []) {
        self.entries = entries
    }

    /// The value of `key` (keys compare ASCII-case-insensitively, as in
    /// Obsidian).
    public func get(_ key: String) -> Value? {
        entries.first { equalIgnoringASCIICase($0.key, key) }?.value
    }

    /// Same as `get(_:)`.
    public subscript(_ key: String) -> Value? { self.get(key) }

    /// `key: true`.
    public func isTrue(_ key: String) -> Bool {
        get(key)?.asBool ?? false
    }

    /// No properties (or no frontmatter).
    public var isEmpty: Bool { entries.isEmpty }
}

/// The note's properties (empty if it has no frontmatter).
public func parseProperties(_ text: String) -> Properties {
    let u = Array(text.utf16)
    guard case let (_, body)? = FM.block(u) else { return Properties() }
    var entries: [Properties.Entry] = []
    for (at, end) in FM.bodyLines(u, body) {
        // `trim_end_matches('\r')`
        var e = end
        while e > at && u[e - 1] == U.cr { e -= 1 }
        if case let (k, v)? = FM.splitKey(u, at, e) {
            entries.append(Properties.Entry(key: u.string(k.lowerBound, k.upperBound), value: FM.parseScalar(u, v)))
            continue
        }
        let ts = u.trimStart(at, e)
        guard ts < e, u[ts] == U.dash else { continue }
        let rest = ts + 1
        guard rest == e || isWhitespace(u.scalar(at: rest, end: e).0), !entries.isEmpty else { continue }
        let item = FM.unquote(u, rest..<e)
        switch entries[entries.count - 1].value {
        case .list(var items):
            items.append(item)
            entries[entries.count - 1].value = .list(items)
        case .empty:
            entries[entries.count - 1].value = .list([item])
        default:
            break
        }
    }
    return Properties(entries: entries)
}

/// Set `key` to `value` (written as is, e.g. `true`). Replaces the key's
/// lines if it exists, otherwise appends it; creates the frontmatter if the
/// note has none. Returns the new note text.
public func setProperty(_ text: String, key: String, value: String) -> String {
    let u = Array(text.utf16)
    let line = Array("\(key): \(value)\n".utf16)
    guard case let (_, body)? = FM.block(u) else {
        return "---\n\(key): \(value)\n---\n" + text
    }
    let range = FM.keyLines(u, body, key) ?? body.upperBound..<body.upperBound
    return String(decoding: u[..<range.lowerBound] + line + u[range.upperBound...], as: UTF16.self)
}

/// Remove `key`. A frontmatter block left empty is removed too. Returns the
/// new note text.
public func removeProperty(_ text: String, key: String) -> String {
    let u = Array(text.utf16)
    guard case let (whole, body)? = FM.block(u), let range = FM.keyLines(u, body, key) else { return text }
    let rest = Array(u[body.lowerBound..<range.lowerBound] + u[range.upperBound..<body.upperBound])
    if rest.trim(0, rest.count).isEmpty {
        return String(decoding: u[whole.upperBound...], as: UTF16.self)
    }
    return String(decoding: u[..<range.lowerBound] + u[range.upperBound...], as: UTF16.self)
}

/// Frontmatter scanning on UTF-16 units.
private enum FM {
    /// Ranges of the frontmatter: the whole block (fences included, up to and
    /// including the closing fence's newline) and the lines between the
    /// fences.
    static func block(_ u: [UInt16]) -> (Range<Int>, Range<Int>)? {
        guard let firstEnd = u.firstIndex(of: U.lf) else { return nil }
        guard isFence(u, 0, firstEnd, dots: false) else { return nil }
        let bodyStart = firstEnd + 1
        var at = bodyStart
        while at <= u.count {
            let end = u[at...].firstIndex(of: U.lf) ?? u.count
            if isFence(u, at, end, dots: true) {
                let blockEnd = end < u.count ? end + 1 : end
                return (0..<blockEnd, bodyStart..<at)
            }
            if end == u.count { break }
            at = end + 1
        }
        return nil
    }

    /// `u[s..<e].trim_end()` is `---` (or `...` when `dots`).
    private static func isFence(_ u: [UInt16], _ s: Int, _ e: Int, dots: Bool) -> Bool {
        let te = u.trimEnd(s, e)
        guard te - s == 3 else { return false }
        if u[s] == U.dash && u[s + 1] == U.dash && u[s + 2] == U.dash { return true }
        return dots && u[s] == U.dot && u[s + 1] == U.dot && u[s + 2] == U.dot
    }

    /// Lines of the frontmatter body as (start, end) offsets.
    static func bodyLines(_ u: [UInt16], _ body: Range<Int>) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        var at = body.lowerBound
        while at < body.upperBound {
            let end = u[at..<body.upperBound].firstIndex(of: U.lf) ?? body.upperBound
            out.append((at, end))
            at = end + 1
        }
        return out
    }

    /// `key: value` → (key, value) when the line `u[s..<e]` starts a property.
    static func splitKey(_ u: [UInt16], _ s: Int, _ e: Int) -> (Range<Int>, Range<Int>)? {
        if s < e && (u[s] == U.space || u[s] == U.tab || u[s] == U.dash || u[s] == U.hash) { return nil }
        var colon = -1
        var k = s
        while k < e {
            if u[k] == U.colon && (k + 1 == e || isWhitespace(u.scalar(at: k + 1, end: e).0)) {
                colon = k
                break
            }
            k += 1
        }
        guard colon >= 0 else { return nil }
        var key = u.trim(s, colon)
        guard !key.isEmpty else { return nil }
        // `unquote_key`: strip a pair of double quotes.
        if key.count >= 2 && u[key.lowerBound] == U.quote && u[key.upperBound - 1] == U.quote {
            key = key.lowerBound + 1..<key.upperBound - 1
        }
        return (key, u.trim(colon + 1, e))
    }

    /// Strip one pair of matching quotes from the trimmed text.
    static func unquote(_ u: [UInt16], _ r: Range<Int>) -> String {
        let t = u.trim(r.lowerBound, r.upperBound)
        if t.count >= 2 {
            let a = u[t.lowerBound], z = u[t.upperBound - 1]
            if (a == U.quote && z == U.quote) || (a == U.apos && z == U.apos) {
                return u.string(t.lowerBound + 1, t.upperBound - 1)
            }
        }
        return u.string(t.lowerBound, t.upperBound)
    }

    static func parseScalar(_ u: [UInt16], _ raw: Range<Int>) -> Properties.Value {
        let r = u.trim(raw.lowerBound, raw.upperBound)
        let s = u.string(r.lowerBound, r.upperBound)
        if r.isEmpty || s == "~" || equalIgnoringASCIICase(s, "null") { return .empty }
        let first = u[r.lowerBound], last = u[r.upperBound - 1]
        if first == U.lbracket && r.count >= 2 && last == U.rbracket {
            var items: [String] = []
            var a = r.lowerBound + 1
            let z = r.upperBound - 1
            for k in a...z where k == z || u[k] == U.comma {
                let item = unquote(u, a..<k)
                if !item.isEmpty { items.append(item) }
                a = k + 1
            }
            return .list(items)
        }
        if first == U.quote || first == U.apos {
            return .text(unquote(u, r))
        }
        switch asciiLowercased(s) {
        case "true", "yes", "on": return .bool(true)
        case "false", "no", "off": return .bool(false)
        default: break
        }
        if let n = parseRustFloat(s) { return .number(n) }
        // `s.get(..10)`: the first ten UTF-8 bytes, if that is a char boundary.
        if let prefix = utf8Prefix(s, 10), let d = LocalDate(prefix) { return .date(d) }
        return .text(s)
    }

    private static func asciiLowercased(_ s: String) -> String {
        String(decoding: s.utf8.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 0x20 : $0 }, as: UTF8.self)
    }

    /// The first `n` UTF-8 bytes of `s` when that ends on a character
    /// boundary and `s` is long enough (Rust `str::get(..n)`).
    private static func utf8Prefix(_ s: String, _ n: Int) -> String? {
        let b = Array(s.utf8)
        guard b.count >= n else { return nil }
        if n < b.count && b[n] & 0xC0 == 0x80 { return nil }
        return String(decoding: b[..<n], as: UTF8.self)
    }

    /// The byte range of `key`'s lines (the key line plus any list items
    /// below it), including their newlines.
    static func keyLines(_ u: [UInt16], _ body: Range<Int>, _ key: String) -> Range<Int>? {
        let lines = bodyLines(u, body)
        guard
            let start = lines.firstIndex(where: { l in
                guard case let (k, _)? = splitKey(u, l.0, l.1) else { return false }
                return equalIgnoringASCIICase(u.string(k.lowerBound, k.upperBound), key)
            })
        else { return nil }
        var end = start + 1
        while end < lines.count {
            let (s, e) = lines[end]
            if u.trim(s, e).isEmpty {
                // An empty line inside a text of several (`key: |`): only
                // when an indented one follows.
                var next = end + 1
                while next < lines.count, u.trim(lines[next].0, lines[next].1).isEmpty { next += 1 }
                guard next < lines.count, lines[next].0 < lines[next].1, u[lines[next].0] == U.space || u[lines[next].0] == U.tab else { break }
                end = next + 1
                continue
            }
            guard splitKey(u, s, e) == nil, s < e, u[s] == U.space || u[s] == U.tab || u[s] == U.dash else { break }
            end += 1
        }
        let from = lines[start].0
        let to = end < lines.count ? lines[end].0 : body.upperBound
        return from..<to
    }
}

/// Rust `str::parse::<f64>()`: `[+-]?(inf|infinity|nan|Number)` with
/// `Number ::= (Digit+ | Digit+ '.' Digit* | Digit* '.' Digit+) Exp?` and
/// `Exp ::= [eE] [+-]? Digit+`, case-insensitive, nothing else around it.
func parseRustFloat(_ s: String) -> Double? {
    let b = Array(s.utf8)
    var i = 0
    var negative = false
    if i < b.count && (b[i] == 0x2B || b[i] == 0x2D) {
        negative = b[i] == 0x2D
        i += 1
    }
    let rest = String(decoding: b[i...], as: UTF8.self).lowercased()
    if rest == "inf" || rest == "infinity" { return negative ? -.infinity : .infinity }
    if rest == "nan" { return .nan }
    func digits() -> Int {
        let a = i
        while i < b.count && b[i] >= 0x30 && b[i] <= 0x39 { i += 1 }
        return i - a
    }
    let intDigits = digits()
    var fracDigits = 0
    if i < b.count && b[i] == 0x2E {
        i += 1
        fracDigits = digits()
    }
    guard intDigits + fracDigits > 0 else { return nil }
    if i < b.count && (b[i] == 0x65 || b[i] == 0x45) {
        i += 1
        if i < b.count && (b[i] == 0x2B || b[i] == 0x2D) { i += 1 }
        guard digits() > 0 else { return nil }
    }
    guard i == b.count else { return nil }
    return Double(s)
}
