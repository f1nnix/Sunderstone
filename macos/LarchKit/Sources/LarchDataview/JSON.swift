// A small JSON value for the index records handed to the runtime (the Rust
// code uses serde_json with `preserve_order`: objects keep the order keys
// were first inserted in, and setting a key again keeps its place).

/// A JSON value. Objects keep insertion order.
struct JSON: Sendable, Equatable {
    enum Value: Sendable, Equatable {
        case null
        case bool(Bool)
        /// A non-negative integer (stamps, sizes, line numbers).
        case int(Int64)
        /// Any other number; non-finite numbers serialize as `null`, as
        /// `serde_json::json!(f64)` does.
        case double(Double)
        case string(String)
        case array([JSON])
        case object(Object)
    }

    /// An object with ordered keys.
    struct Object: Sendable, Equatable {
        private(set) var keys: [String] = []
        private(set) var values: [String: JSON] = [:]

        init(_ pairs: [(String, JSON)] = []) {
            for (k, v) in pairs { self[k] = v }
        }

        subscript(key: String) -> JSON? {
            get { values[key] }
            set {
                if let newValue {
                    if values.updateValue(newValue, forKey: key) == nil { keys.append(key) }
                } else if values.removeValue(forKey: key) != nil {
                    keys.removeAll { $0 == key }
                }
            }
        }
    }

    var value: Value

    init(_ value: Value) { self.value = value }

    static let null = JSON(.null)
    static func bool(_ b: Bool) -> JSON { JSON(.bool(b)) }
    static func int(_ i: Int) -> JSON { JSON(.int(Int64(i))) }
    static func int(_ i: UInt64) -> JSON { JSON(.int(Int64(clamping: i))) }
    static func double(_ d: Double) -> JSON { JSON(.double(d)) }
    static func string(_ s: String) -> JSON { JSON(.string(s)) }
    static func string(_ s: String?) -> JSON { s.map { JSON(.string($0)) } ?? .null }
    static func array(_ a: [JSON]) -> JSON { JSON(.array(a)) }
    static func strings(_ a: [String]) -> JSON { JSON(.array(a.map { JSON(.string($0)) })) }
    static func object(_ pairs: [(String, JSON)]) -> JSON { JSON(.object(Object(pairs))) }

    // ----- reading (tests) ---------------------------------------------------

    subscript(key: String) -> JSON {
        get {
            if case .object(let o) = value { return o[key] ?? .null }
            return .null
        }
        set {
            guard case .object(var o) = value else { return }
            o[key] = newValue
            value = .object(o)
        }
    }

    subscript(index: Int) -> JSON {
        if case .array(let a) = value, a.indices.contains(index) { return a[index] }
        return .null
    }

    var string: String? {
        if case .string(let s) = value { return s }
        return nil
    }

    var number: Double? {
        switch value {
        case .int(let i): Double(i)
        case .double(let d): d
        default: nil
        }
    }

    var bool: Bool? {
        if case .bool(let b) = value { return b }
        return nil
    }

    var array: [JSON]? {
        if case .array(let a) = value { return a }
        return nil
    }

    var isNull: Bool { value == .null }

    // ----- writing ---------------------------------------------------------

    /// Compact JSON text.
    var text: String {
        var out = ""
        write(into: &out)
        return out
    }

    func write(into out: inout String) {
        switch value {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .int(let i): out += String(i)
        case .double(let d): JSON.writeNumber(d, into: &out)
        case .string(let s): JSON.writeString(s, into: &out)
        case .array(let a):
            out += "["
            for (i, x) in a.enumerated() {
                if i > 0 { out += "," }
                x.write(into: &out)
            }
            out += "]"
        case .object(let o):
            out += "{"
            for (i, k) in o.keys.enumerated() {
                if i > 0 { out += "," }
                JSON.writeString(k, into: &out)
                out += ":"
                (o[k] ?? .null).write(into: &out)
            }
            out += "}"
        }
    }

    static func writeNumber(_ d: Double, into out: inout String) {
        guard d.isFinite else {
            out += "null"
            return
        }
        if d == d.rounded(), abs(d) < 9_007_199_254_740_992 {
            out += String(Int64(d))
        } else {
            // Swift prints the shortest text that reads back as the same
            // double (`1e+21`, `0.1`), which JSON accepts.
            out += "\(d)"
        }
    }

    static func writeString(_ s: String, into out: inout String) {
        out += "\""
        // Most strings need no escapes.
        if !s.utf8.contains(where: { $0 < 0x20 || $0 == 0x22 || $0 == 0x5C }) {
            out += s
            out += "\""
            return
        }
        var plainStart = s.unicodeScalars.startIndex
        let scalars = s.unicodeScalars
        var i = scalars.startIndex
        while i != scalars.endIndex {
            let c = scalars[i]
            let escape: String?
            switch c {
            case "\"": escape = "\\\""
            case "\\": escape = "\\\\"
            case "\n": escape = "\\n"
            case "\r": escape = "\\r"
            case "\t": escape = "\\t"
            case "\u{08}": escape = "\\b"
            case "\u{0C}": escape = "\\f"
            default:
                if c.value < 0x20 {
                    let hex = String(c.value, radix: 16)
                    escape = "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
                } else {
                    escape = nil
                }
            }
            if let escape {
                out.unicodeScalars.append(contentsOf: scalars[plainStart..<i])
                out += escape
                plainStart = scalars.index(after: i)
            }
            i = scalars.index(after: i)
        }
        out.unicodeScalars.append(contentsOf: scalars[plainStart..<scalars.endIndex])
        out += "\""
    }
}
