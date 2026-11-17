// String helpers with Rust's semantics (the index is a port of Rust code
// that trims, splits and matches on Unicode scalars, not Characters), and a
// thin wrapper over NSRegularExpression for the index's patterns.

import Foundation

extension Unicode.Scalar {
    /// Rust's `char::is_whitespace` (the Unicode White_Space property).
    var isRustWhitespace: Bool { properties.isWhitespace }
}

extension StringProtocol {
    /// Rust `str::trim`.
    var rustTrimmed: String {
        let s = unicodeScalars
        guard let a = s.firstIndex(where: { !$0.isRustWhitespace }) else { return "" }
        let b = s.lastIndex(where: { !$0.isRustWhitespace })!
        return String(String.UnicodeScalarView(s[a...b]))
    }

    /// Rust `str::trim_start`.
    var rustTrimmedStart: String {
        let s = unicodeScalars
        guard let a = s.firstIndex(where: { !$0.isRustWhitespace }) else { return "" }
        return String(String.UnicodeScalarView(s[a...]))
    }

    /// Rust `str::trim_end`.
    var rustTrimmedEnd: String {
        let s = unicodeScalars
        guard let b = s.lastIndex(where: { !$0.isRustWhitespace }) else { return "" }
        return String(String.UnicodeScalarView(s[...b]))
    }

    /// Rust `str::trim_matches(f)` for a scalar predicate.
    func rustTrimming(_ f: (Unicode.Scalar) -> Bool) -> String {
        let s = unicodeScalars
        guard let a = s.firstIndex(where: { !f($0) }) else { return "" }
        let b = s.lastIndex(where: { !f($0) })!
        return String(String.UnicodeScalarView(s[a...b]))
    }

    /// Rust `str::trim_start_matches(c)`.
    func rustTrimmingStart(_ c: Unicode.Scalar) -> String {
        let s = unicodeScalars
        guard let a = s.firstIndex(where: { $0 != c }) else { return "" }
        return String(String.UnicodeScalarView(s[a...]))
    }

    /// Rust `str::trim_end_matches(c)`.
    func rustTrimmingEnd(_ c: Unicode.Scalar) -> String {
        let s = unicodeScalars
        guard let b = s.lastIndex(where: { $0 != c }) else { return "" }
        return String(String.UnicodeScalarView(s[...b]))
    }

    /// Rust `str::split(c)` on one scalar (never splits inside `\r\n`'s
    /// grapheme the way `Character` splitting would refuse to).
    func rustSplit(_ c: Unicode.Scalar) -> [String] {
        unicodeScalars.split(separator: c, omittingEmptySubsequences: false).map { String(String.UnicodeScalarView($0)) }
    }

    /// Rust `str::split([a, b])`: the first piece.
    func rustFirstPiece(before stops: Set<Unicode.Scalar>) -> String {
        let s = unicodeScalars
        let end = s.firstIndex(where: { stops.contains($0) }) ?? s.endIndex
        return String(String.UnicodeScalarView(s[..<end]))
    }

    /// Rust `str::rsplit_once(c)`.
    func rustRSplitOnce(_ c: Unicode.Scalar) -> (String, String)? {
        let s = unicodeScalars
        guard let i = s.lastIndex(of: c) else { return nil }
        return (String(String.UnicodeScalarView(s[..<i])), String(String.UnicodeScalarView(s[s.index(after: i)...])))
    }

    /// Rust `str::split_once(c)`.
    func rustSplitOnce(_ c: Unicode.Scalar) -> (String, String)? {
        let s = unicodeScalars
        guard let i = s.firstIndex(of: c) else { return nil }
        return (String(String.UnicodeScalarView(s[..<i])), String(String.UnicodeScalarView(s[s.index(after: i)...])))
    }

    /// The scalar count (Rust `str::chars().count()`).
    var scalarCount: Int { unicodeScalars.count }

    /// Rust `str::starts_with` (bytes, not Characters).
    func rustStarts(with p: some StringProtocol) -> Bool { utf8.starts(with: p.utf8) }

    /// Rust `str::ends_with` (bytes).
    func rustEnds(with p: some StringProtocol) -> Bool { utf8.reversed().starts(with: p.utf8.reversed()) }

    /// Rust `str::contains` of a string (bytes).
    func rustContains(_ p: some StringProtocol) -> Bool {
        let n = Array(p.utf8)
        guard let first = n.first else { return true }
        let h = Array(utf8)
        guard h.count >= n.count else { return false }
        var i = 0
        while i <= h.count - n.count {
            if h[i] == first && h[i..<i + n.count].elementsEqual(n) { return true }
            i += 1
        }
        return false
    }

    /// Rust `str::replace` (bytes).
    func rustReplacing(_ a: String, with b: String) -> String {
        let n = Array(a.utf8), r = Array(b.utf8), h = Array(utf8)
        guard !n.isEmpty, h.count >= n.count else { return String(self) }
        var out: [UInt8] = []
        out.reserveCapacity(h.count)
        var i = 0
        while i < h.count {
            if i <= h.count - n.count && h[i..<i + n.count].elementsEqual(n) {
                out += r
                i += n.count
            } else {
                out.append(h[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}

/// Rust `str::lines`: split at `\n`, drop a final empty piece, and strip a
/// `\r` before each `\n`.
func rustLines(_ text: String) -> [String] {
    var out: [String] = []
    let s = text.unicodeScalars
    var start = s.startIndex
    var i = s.startIndex
    while i != s.endIndex {
        if s[i] == "\n" {
            var line = s[start..<i]
            if line.last == "\r" { line = line.dropLast() }
            out.append(String(String.UnicodeScalarView(line)))
            start = s.index(after: i)
        }
        i = s.index(after: i)
    }
    if start != s.endIndex {
        out.append(String(String.UnicodeScalarView(s[start...])))
    }
    return out
}

/// Text of a UTF-16 range of `units`.
func string(_ units: [UInt16], _ range: Range<Int>) -> String {
    String(decoding: units[range], as: UTF16.self)
}

/// A compiled pattern (ICU via NSRegularExpression). Patterns are written
/// to match what Rust's `regex` crate does with the original: `\s` is spelled
/// `\p{White_Space}` and `$` is `\z` where Rust's means "end of text".
struct Pattern: @unchecked Sendable {
    let regex: NSRegularExpression

    init(_ pattern: String) {
        // The patterns are constants: a bad one is a programming error.
        regex = try! NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators])
    }

    /// Every match: the capture groups' texts (`nil` for a group that did
    /// not take part), group 0 first, plus the whole match's UTF-16 range.
    func captures(in s: String) -> [(groups: [String?], range: NSRange)] {
        let ns = s as NSString
        return regex.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
            var groups: [String?] = []
            for g in 0..<m.numberOfRanges {
                let r = m.range(at: g)
                groups.append(r.location == NSNotFound ? nil : ns.substring(with: r))
            }
            return (groups, m.range)
        }
    }

    /// The first match.
    func firstCapture(in s: String) -> (groups: [String?], range: NSRange)? {
        let ns = s as NSString
        guard let m = regex.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        var groups: [String?] = []
        for g in 0..<m.numberOfRanges {
            let r = m.range(at: g)
            groups.append(r.location == NSNotFound ? nil : ns.substring(with: r))
        }
        return (groups, m.range)
    }
}
