// Small helpers of the plugin manager (src/plugins/mod.rs:514-553,
// 1120-1234): property values as YAML, link decoding, new files, and text
// positions.

import Foundation
import Darwin

enum Support {
    /// A property value as YAML, the way Obsidian writes it: plain strings
    /// unquoted unless they would read as something else, lists as `[a, b]`.
    static func yamlValue(_ v: JSONValue) -> String {
        switch v {
        case .null: return ""
        case .bool(let b): return b ? "true" : "false"
        case .number(let n): return JSONValue.format(n)
        case .string(let s):
            let special: Set<Character> = ["[", "{", "\"", "'", "#", "&", "*", "!", "|", ">", "%", "@", "`", "-", "?", " "]
            let plain = !s.isEmpty
                && !s.contains(": ")
                && !s.contains(" #")
                && !(s.unicodeScalars.first.map { special.contains(Character($0)) } ?? false)
                && !["true", "false", "yes", "no", "null", "~"].contains(s.lowercased())
                && !isRustFloat(s)
            return plain ? s : JSONValue.quoted(s)
        case .array(let items): return "[" + items.map(yamlValue).joined(separator: ", ") + "]"
        case .object: return v.serialized(sortedKeys: true)
        }
    }

    /// Whether Rust's `str::parse::<f64>()` accepts `s`:
    /// `[+-]?(inf|infinity|nan|digits[.digits][e[+-]digits])`, case-insensitive.
    static func isRustFloat(_ s: String) -> Bool {
        let b = Array(s.utf8)
        var i = 0
        if i < b.count, b[i] == UInt8(ascii: "+") || b[i] == UInt8(ascii: "-") { i += 1 }
        let rest = String(decoding: b[i...], as: UTF8.self).lowercased()
        if rest == "inf" || rest == "infinity" || rest == "nan" { return true }
        func digits() -> Int {
            let a = i
            while i < b.count, b[i] >= 0x30, b[i] <= 0x39 { i += 1 }
            return i - a
        }
        let whole = digits()
        var fraction = 0
        if i < b.count, b[i] == UInt8(ascii: ".") {
            i += 1
            fraction = digits()
        }
        guard whole + fraction > 0 else { return false }
        if i < b.count, b[i] == UInt8(ascii: "e") || b[i] == UInt8(ascii: "E") {
            i += 1
            if i < b.count, b[i] == UInt8(ascii: "+") || b[i] == UInt8(ascii: "-") { i += 1 }
            guard digits() > 0 else { return false }
        }
        return i == b.count
    }

    /// Percent-decoding for `safire://` links: `+` is a space, `%XX` a byte,
    /// anything else (a lone `%`) stays.
    static func percentDecode(_ s: String) -> String {
        let bytes = Array(s.replacing("+", with: " ").utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == UInt8(ascii: "%"), i + 2 < bytes.count,
               let b = UInt8(String(decoding: bytes[i + 1...i + 2], as: UTF8.self), radix: 16) {
                out.append(b)
                i += 3
                continue
            }
            out.append(bytes[i])
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// `Untitled.md` → `Untitled 2.md`, `Untitled 3.md`, … (the first free one).
    static func uniquePath(_ url: URL) -> URL {
        let dir = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        let stem: String, ext: String
        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            stem = String(name[..<dot])
            ext = String(name[dot...])
        } else {
            stem = name
            ext = ""
        }
        var n = 2
        while true {
            let candidate = dir.appending(path: "\(stem) \(n)\(ext)")
            if !exists(candidate) { return candidate }
            n += 1
        }
    }

    static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }

    static func isFile(_ url: URL) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &dir) && !dir.boolValue
    }

    static func isFolder(_ url: URL) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &dir) && dir.boolValue
    }

    /// Create a new file (and its folders) with `text`; the error's text if
    /// it exists or can't be written.
    static func createFile(_ url: URL, _ text: String) -> String? {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            return error.localizedDescription
        }
        let fd = open(url.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard fd >= 0 else { return String(cString: strerror(errno)) }
        defer { close(fd) }
        let bytes = Array(text.utf8)
        var written = 0
        while written < bytes.count {
            let n = bytes[written...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n < 0 { return String(cString: strerror(errno)) }
            written += n
        }
        return nil
    }

    /// Whether `offset` is a UTF-16 position between characters of `text`
    /// (not past its end, not inside a surrogate pair).
    static func isBoundary(_ units: [UInt16], _ offset: Int) -> Bool {
        guard offset >= 0, offset <= units.count else { return false }
        return offset == units.count || !UTF16.isTrailSurrogate(units[offset])
    }

    /// `{ from: {line, ch}, to: {line, ch} }` → UTF-16 offsets in `text`:
    /// lines past the end clamp to it, `ch` to the line's end (rounded up to
    /// the next character).
    static func positionRange(_ text: String, _ range: JSONValue) -> (Int, Int)? {
        let units = Array(text.utf16)
        func offset(_ pos: JSONValue?) -> Int? {
            guard let line = pos?["line"]?.uint, let ch = pos?["ch"]?.uint else { return nil }
            var start = 0
            var seen: UInt64 = 0
            while seen < line, start < units.count {
                guard let nl = units[start...].firstIndex(of: 0x0A) else {
                    start = units.count
                    break
                }
                start = nl + 1
                seen += 1
            }
            let end = units[start...].firstIndex(of: 0x0A) ?? units.count
            var i = start
            var counted: UInt64 = 0
            while i < end {
                if counted >= ch { return i }
                let step = UTF16.isLeadSurrogate(units[i]) && i + 1 < end && UTF16.isTrailSurrogate(units[i + 1]) ? 2 : 1
                counted += UInt64(step)
                i += step
            }
            return end
        }
        guard let from = offset(range["from"]), let to = offset(range["to"]) else { return nil }
        return (from, to)
    }

    /// `{ path, title }` of a note.
    static func noteRef(_ rel: String) -> JSONValue {
        let name = rel.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? rel
        return ["path": .string(rel), "title": .string(Meta.dropMD(name))]
    }
}
