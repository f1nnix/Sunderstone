// JSON values: what plugins send and receive, what the plugin files hold
// (settings.json, data.json, plugins.json), and the state mirrored to the
// plugin thread. The Rust host used serde_json's `Value`; this is the same
// model with one difference: objects keep their keys in the order written
// (so a plugin's settings keep the order it declared them in). Files are
// written with sorted keys and serde's pretty layout, so both apps write the
// same bytes.

/// A JSON value.
public enum JSONValue: Sendable, Equatable, CustomStringConvertible {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object(JSONObject)

    // MARK: Reading

    /// `self[key]` of an object; nil for a missing key or a non-object.
    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    /// `self[index]` of an array; nil out of range or for a non-array.
    public subscript(index: Int) -> JSONValue? {
        if case .array(let a) = self, a.indices.contains(index) { return a[index] }
        return nil
    }

    public var string: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var bool: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var double: Double? {
        if case .number(let n) = self { return n }
        return nil
    }

    /// A number that is a whole, non-negative value (serde's `as_u64`).
    public var uint: UInt64? {
        guard case .number(let n) = self, n >= 0, n == n.rounded(), n < 18_446_744_073_709_551_616 else { return nil }
        return UInt64(n)
    }

    /// `uint` as an `Int` (clamped).
    public var int: Int? {
        uint.map { Int(clamping: $0) }
    }

    public var array: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var object: JSONObject? {
        if case .object(let o) = self { return o }
        return nil
    }

    public var isNull: Bool { self == .null }

    // MARK: Text

    /// Parse JSON text; nil if it isn't valid JSON.
    public static func parse(_ text: String) -> JSONValue? {
        var p = JSONParser(Array(text.utf8))
        return p.document()
    }

    /// Compact JSON text, keys in their order.
    public var description: String { serialized() }

    /// JSON text: compact, or pretty-printed the way serde_json does it
    /// (two-space indents). `sortedKeys` writes object keys in byte order.
    public func serialized(pretty: Bool = false, sortedKeys: Bool = false) -> String {
        var out = ""
        write(into: &out, pretty: pretty, sorted: sortedKeys, indent: 0)
        return out
    }

    /// The pretty, key-sorted text written to plugin files.
    public var fileText: String { serialized(pretty: true, sortedKeys: true) }

    private func write(into out: inout String, pretty: Bool, sorted: Bool, indent: Int) {
        switch self {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .number(let n): out += JSONValue.format(n)
        case .string(let s): JSONValue.quote(s, into: &out)
        case .array(let items):
            if items.isEmpty {
                out += "[]"
                return
            }
            out += "["
            for (i, item) in items.enumerated() {
                if i > 0 { out += "," }
                if pretty { out += "\n" + String(repeating: "  ", count: indent + 1) }
                item.write(into: &out, pretty: pretty, sorted: sorted, indent: indent + 1)
            }
            if pretty { out += "\n" + String(repeating: "  ", count: indent) }
            out += "]"
        case .object(let o):
            if o.isEmpty {
                out += "{}"
                return
            }
            out += "{"
            let pairs = sorted ? o.pairs.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) } : o.pairs
            for (i, pair) in pairs.enumerated() {
                if i > 0 { out += "," }
                if pretty { out += "\n" + String(repeating: "  ", count: indent + 1) }
                JSONValue.quote(pair.key, into: &out)
                out += pretty ? ": " : ":"
                pair.value.write(into: &out, pretty: pretty, sorted: sorted, indent: indent + 1)
            }
            if pretty { out += "\n" + String(repeating: "  ", count: indent) }
            out += "}"
        }
    }

    /// A number as JSON: whole numbers without a fraction, others in the
    /// shortest form that reads back the same; NaN and infinities are `null`.
    static func format(_ n: Double) -> String {
        guard n.isFinite else { return "null" }
        if n == n.rounded(), abs(n) < 1e16 { return String(Int64(n)) }
        var s = "\(n)"
        // Swift writes `1e-07` and `1.5e+20`; JSON readers take either, but
        // keep it close to what JavaScript writes (`1e-7`, `1.5e+20`).
        if let e = s.firstIndex(where: { $0 == "e" }) {
            let mantissa = s[..<e]
            var exp = s[s.index(after: e)...]
            var sign = ""
            if exp.first == "-" || exp.first == "+" {
                sign = String(exp.first!)
                exp = exp.dropFirst()
            }
            let digits = exp.drop { $0 == "0" }
            s = "\(mantissa)e\(sign)\(digits.isEmpty ? "0" : String(digits))"
        }
        return s
    }

    /// A JSON string literal, escaped the way serde_json does.
    static func quote(_ s: String, into out: inout String) {
        out += "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{8}": out += "\\b"
            case "\u{c}": out += "\\f"
            default:
                if u.value < 0x20 {
                    let hex = String(u.value, radix: 16)
                    out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
                } else {
                    out.unicodeScalars.append(u)
                }
            }
        }
        out += "\""
    }

    static func quoted(_ s: String) -> String {
        var out = ""
        quote(s, into: &out)
        return out
    }
}

/// A JSON object: keys in the order they were added. Equality ignores the
/// order, like a map.
public struct JSONObject: Sendable, Equatable, Sequence {
    public private(set) var pairs: [(key: String, value: JSONValue)] = []

    public init() {}

    public init(_ pairs: [(String, JSONValue)]) {
        for (k, v) in pairs { self[k] = v }
    }

    public subscript(key: String) -> JSONValue? {
        get { pairs.first { $0.key == key }?.value }
        set {
            if let i = pairs.firstIndex(where: { $0.key == key }) {
                if let newValue { pairs[i].value = newValue } else { pairs.remove(at: i) }
            } else if let newValue {
                pairs.append((key, newValue))
            }
        }
    }

    public var keys: [String] { pairs.map(\.key) }
    public var isEmpty: Bool { pairs.isEmpty }
    public var count: Int { pairs.count }

    public func makeIterator() -> IndexingIterator<[(key: String, value: JSONValue)]> {
        pairs.makeIterator()
    }

    public static func == (a: JSONObject, b: JSONObject) -> Bool {
        guard a.pairs.count == b.pairs.count else { return false }
        return a.pairs.allSatisfy { b[$0.key] == $0.value }
    }
}

// No ExpressibleByNilLiteral: `cond ? value : nil` would quietly become `.null`.
extension JSONValue: ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) { self = .object(JSONObject(elements)) }
}

extension JSONValue {
    /// A string, or `null`.
    static func string(_ s: String?) -> JSONValue { s.map(JSONValue.string) ?? .null }
    /// A number from an integer.
    static func int(_ n: Int) -> JSONValue { .number(Double(n)) }
    static func strings(_ list: [String]) -> JSONValue { .array(list.map(JSONValue.string)) }
}

/// A strict JSON parser over UTF-8 (RFC 8259).
private struct JSONParser {
    let b: [UInt8]
    var i = 0

    init(_ bytes: [UInt8]) { b = bytes }

    mutating func document() -> JSONValue? {
        guard let v = value() else { return nil }
        skip()
        return i == b.count ? v : nil
    }

    mutating func skip() {
        while i < b.count, b[i] == 0x20 || b[i] == 0x0A || b[i] == 0x0D || b[i] == 0x09 { i += 1 }
    }

    mutating func value(depth: Int = 0) -> JSONValue? {
        guard depth < 512 else { return nil }
        skip()
        guard i < b.count else { return nil }
        switch b[i] {
        case UInt8(ascii: "{"):
            i += 1
            var o = JSONObject()
            skip()
            if i < b.count, b[i] == UInt8(ascii: "}") {
                i += 1
                return .object(o)
            }
            while true {
                skip()
                guard i < b.count, b[i] == UInt8(ascii: "\""), let k = string() else { return nil }
                skip()
                guard i < b.count, b[i] == UInt8(ascii: ":") else { return nil }
                i += 1
                guard let v = value(depth: depth + 1) else { return nil }
                o[k] = v
                skip()
                guard i < b.count else { return nil }
                if b[i] == UInt8(ascii: ",") {
                    i += 1
                    continue
                }
                if b[i] == UInt8(ascii: "}") {
                    i += 1
                    return .object(o)
                }
                return nil
            }
        case UInt8(ascii: "["):
            i += 1
            var a: [JSONValue] = []
            skip()
            if i < b.count, b[i] == UInt8(ascii: "]") {
                i += 1
                return .array(a)
            }
            while true {
                guard let v = value(depth: depth + 1) else { return nil }
                a.append(v)
                skip()
                guard i < b.count else { return nil }
                if b[i] == UInt8(ascii: ",") {
                    i += 1
                    continue
                }
                if b[i] == UInt8(ascii: "]") {
                    i += 1
                    return .array(a)
                }
                return nil
            }
        case UInt8(ascii: "\""):
            return string().map(JSONValue.string)
        case UInt8(ascii: "t"): return literal("true", .bool(true))
        case UInt8(ascii: "f"): return literal("false", .bool(false))
        case UInt8(ascii: "n"): return literal("null", .null)
        default: return number()
        }
    }

    mutating func literal(_ word: String, _ v: JSONValue) -> JSONValue? {
        let w = Array(word.utf8)
        guard i + w.count <= b.count, Array(b[i..<i + w.count]) == w else { return nil }
        i += w.count
        return v
    }

    mutating func number() -> JSONValue? {
        let start = i
        if i < b.count, b[i] == UInt8(ascii: "-") { i += 1 }
        func digit(_ c: UInt8) -> Bool { c >= 0x30 && c <= 0x39 }
        guard i < b.count, digit(b[i]) else { return nil }
        if b[i] == 0x30 {
            i += 1
        } else {
            while i < b.count, digit(b[i]) { i += 1 }
        }
        if i < b.count, b[i] == UInt8(ascii: ".") {
            i += 1
            guard i < b.count, digit(b[i]) else { return nil }
            while i < b.count, digit(b[i]) { i += 1 }
        }
        if i < b.count, b[i] == UInt8(ascii: "e") || b[i] == UInt8(ascii: "E") {
            i += 1
            if i < b.count, b[i] == UInt8(ascii: "+") || b[i] == UInt8(ascii: "-") { i += 1 }
            guard i < b.count, digit(b[i]) else { return nil }
            while i < b.count, digit(b[i]) { i += 1 }
        }
        return Double(String(decoding: b[start..<i], as: UTF8.self)).map(JSONValue.number)
    }

    /// A string literal starting at `"`.
    mutating func string() -> String? {
        i += 1
        var units: [UInt16] = []
        var runStart = i
        func flush(_ end: Int) {
            if end > runStart { units.append(contentsOf: String(decoding: b[runStart..<end], as: UTF8.self).utf16) }
        }
        while i < b.count {
            let c = b[i]
            if c == UInt8(ascii: "\"") {
                flush(i)
                i += 1
                return String(decoding: units, as: UTF16.self)
            }
            if c < 0x20 { return nil }
            if c != UInt8(ascii: "\\") {
                i += 1
                continue
            }
            flush(i)
            i += 1
            guard i < b.count else { return nil }
            switch b[i] {
            case UInt8(ascii: "\""): units.append(0x22)
            case UInt8(ascii: "\\"): units.append(0x5C)
            case UInt8(ascii: "/"): units.append(0x2F)
            case UInt8(ascii: "b"): units.append(0x08)
            case UInt8(ascii: "f"): units.append(0x0C)
            case UInt8(ascii: "n"): units.append(0x0A)
            case UInt8(ascii: "r"): units.append(0x0D)
            case UInt8(ascii: "t"): units.append(0x09)
            case UInt8(ascii: "u"):
                guard i + 4 < b.count, let v = UInt16(String(decoding: b[i + 1...i + 4], as: UTF8.self), radix: 16) else { return nil }
                units.append(v)
                i += 4
            default: return nil
            }
            i += 1
            runStart = i
        }
        return nil
    }
}
