// CSV: values in lines, with commas, semicolons or tabs between them.

public struct DelimitedText: Equatable, Sendable {
    public var rows: [[String]] = []
    /// There were more lines than were asked for.
    public var isCut = false
    public var columns: Int { rows.reduce(0) { max($0, $1.count) } }

    public init(_ text: String, limit: Int = .max) {
        let b = Array((text.hasPrefix("\u{FEFF}") ? text.dropFirst() : text[...]).utf8), by = Self.separator(b)
        var row: [String] = [], value: [UInt8] = [], quoted = false, i = 0
        func end() {
            row.append(String(decoding: value, as: UTF8.self))
            value.removeAll(keepingCapacity: true)
        }
        func line() {
            end()
            // An empty line has no values.
            if row.count > 1 || !row[0].isEmpty { rows.append(row) }
            row = []
        }
        while i < b.count {
            let c = b[i]
            if quoted {
                if c == 0x22 {
                    if i + 1 < b.count, b[i + 1] == 0x22 { value.append(c); i += 1 } else { quoted = false }
                } else {
                    value.append(c)
                }
            } else if c == 0x22, value.isEmpty {
                quoted = true
            } else if c == by {
                end()
            } else if c == 0x0A || c == 0x0D {
                if c == 0x0D, i + 1 < b.count, b[i + 1] == 0x0A { i += 1 }
                line()
                if rows.count >= limit {
                    isCut = i + 1 < b.count
                    return
                }
            } else {
                value.append(c)
            }
            i += 1
        }
        if !value.isEmpty || !row.isEmpty { line() }
    }

    /// The one that is in the first line the most, outside quotes.
    private static func separator(_ b: [UInt8]) -> UInt8 {
        var counts: [UInt8: Int] = [:], quoted = false
        for c in b {
            if c == 0x22 { quoted.toggle() }
            if quoted { continue }
            if c == 0x0A || c == 0x0D { if counts.isEmpty { continue } else { break } }
            if c == 0x2C || c == 0x3B || c == 0x09 || c == 0x7C { counts[c, default: 0] += 1 }
        }
        return [0x09, 0x3B, 0x2C, 0x7C].max { counts[$0, default: 0] < counts[$1, default: 0] }.flatMap { counts[$0] == nil ? nil : $0 } ?? 0x2C
    }
}
