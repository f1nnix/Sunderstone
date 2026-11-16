// UTF-16 scanning helpers shared by the parsers.
//
// Everything works on UTF-16 code units. Only ASCII is compared unit by
// unit; where the Rust code needs `char` semantics (whitespace, letters,
// punctuation) a whole Unicode scalar is decoded, so surrogate pairs (emoji,
// rare CJK) are never split.

// ----- ASCII code units -------------------------------------------------------

enum U {
    static let tab: UInt16 = 0x09
    static let lf: UInt16 = 0x0A
    static let cr: UInt16 = 0x0D
    static let space: UInt16 = 0x20
    static let bang: UInt16 = 0x21  // !
    static let quote: UInt16 = 0x22  // "
    static let hash: UInt16 = 0x23  // #
    static let dollar: UInt16 = 0x24  // $
    static let percent: UInt16 = 0x25  // %
    static let apos: UInt16 = 0x27  // '
    static let lparen: UInt16 = 0x28  // (
    static let rparen: UInt16 = 0x29  // )
    static let star: UInt16 = 0x2A  // *
    static let plus: UInt16 = 0x2B  // +
    static let comma: UInt16 = 0x2C  // ,
    static let dash: UInt16 = 0x2D  // -
    static let dot: UInt16 = 0x2E  // .
    static let slash: UInt16 = 0x2F  // /
    static let zero: UInt16 = 0x30
    static let nine: UInt16 = 0x39
    static let colon: UInt16 = 0x3A  // :
    static let lt: UInt16 = 0x3C  // <
    static let eq: UInt16 = 0x3D  // =
    static let gt: UInt16 = 0x3E  // >
    static let at: UInt16 = 0x40  // @
    static let lbracket: UInt16 = 0x5B  // [
    static let backslash: UInt16 = 0x5C  // \
    static let rbracket: UInt16 = 0x5D  // ]
    static let caret: UInt16 = 0x5E  // ^
    static let underscore: UInt16 = 0x5F  // _
    static let backtick: UInt16 = 0x60  // `
    static let lbrace: UInt16 = 0x7B  // {
    static let pipe: UInt16 = 0x7C  // |
    static let tilde: UInt16 = 0x7E  // ~
    static let h: UInt16 = 0x68  // h
    static let x: UInt16 = 0x78  // x
    static let vs16: UInt16 = 0xFE0F  // emoji variation selector
}

/// `' '` or `'\t'`.
@inline(__always) func isWs(_ c: UInt16) -> Bool { c == U.space || c == U.tab }

@inline(__always) func isAsciiDigit(_ c: UInt16) -> Bool { c >= U.zero && c <= U.nine }

@inline(__always) func isAsciiAlpha(_ c: UInt16) -> Bool { (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) }

@inline(__always) func isAsciiAlnum(_ c: UInt16) -> Bool { isAsciiDigit(c) || isAsciiAlpha(c) }

/// Rust `u8::is_ascii_punctuation`.
@inline(__always) func isAsciiPunct(_ c: UInt16) -> Bool {
    (c >= 0x21 && c <= 0x2F) || (c >= 0x3A && c <= 0x40) || (c >= 0x5B && c <= 0x60) || (c >= 0x7B && c <= 0x7E)
}

/// Rust `u8::is_ascii_whitespace`: space, `\t`, `\n`, form feed, `\r`.
@inline(__always) func isAsciiWhitespace(_ c: UInt16) -> Bool {
    c == U.space || c == U.tab || c == U.lf || c == 0x0C || c == U.cr
}

@inline(__always) func isHighSurrogate(_ c: UInt16) -> Bool { c & 0xFC00 == 0xD800 }
@inline(__always) func isLowSurrogate(_ c: UInt16) -> Bool { c & 0xFC00 == 0xDC00 }

/// ASCII lowercase of one unit.
@inline(__always) func asciiLower(_ c: UInt16) -> UInt16 { (c >= 0x41 && c <= 0x5A) ? c + 0x20 : c }

// ----- scalars ------------------------------------------------------------------

/// The scalar starting at `i` (`i < end`) and its length in code units.
/// A lone surrogate decodes as U+FFFD with length 1.
@inline(__always)
func scalar(_ p: UnsafePointer<UInt16>, at i: Int, end: Int) -> (UInt32, Int) {
    let u = p[i]
    if u & 0xF800 != 0xD800 { return (UInt32(u), 1) }
    if isHighSurrogate(u) && i + 1 < end && isLowSurrogate(p[i + 1]) {
        return (0x10000 + ((UInt32(u) - 0xD800) << 10) + (UInt32(p[i + 1]) - 0xDC00), 2)
    }
    return (0xFFFD, 1)
}

/// The scalar ending at `i` (`i > start`) and its length in code units.
@inline(__always)
func scalar(_ p: UnsafePointer<UInt16>, before i: Int, start: Int) -> (UInt32, Int) {
    let u = p[i - 1]
    if u & 0xF800 != 0xD800 { return (UInt32(u), 1) }
    if isLowSurrogate(u) && i - 2 >= start && isHighSurrogate(p[i - 2]) {
        return (0x10000 + ((UInt32(p[i - 2]) - 0xD800) << 10) + (UInt32(u) - 0xDC00), 2)
    }
    return (0xFFFD, 1)
}

extension Array where Element == UInt16 {
    /// See ``scalar(_:at:end:)``.
    func scalar(at i: Int, end: Int) -> (UInt32, Int) {
        let u = self[i]
        if u & 0xF800 != 0xD800 { return (UInt32(u), 1) }
        if isHighSurrogate(u) && i + 1 < end && isLowSurrogate(self[i + 1]) {
            return (0x10000 + ((UInt32(u) - 0xD800) << 10) + (UInt32(self[i + 1]) - 0xDC00), 2)
        }
        return (0xFFFD, 1)
    }

    /// See ``scalar(_:before:start:)``.
    func scalar(before i: Int, start: Int) -> (UInt32, Int) {
        let u = self[i - 1]
        if u & 0xF800 != 0xD800 { return (UInt32(u), 1) }
        if isLowSurrogate(u) && i - 2 >= start && isHighSurrogate(self[i - 2]) {
            return (0x10000 + ((UInt32(self[i - 2]) - 0xD800) << 10) + (UInt32(u) - 0xDC00), 2)
        }
        return (0xFFFD, 1)
    }
}

/// Rust `char::is_whitespace`: the Unicode `White_Space` property.
@inline(__always)
func isWhitespace(_ c: UInt32) -> Bool {
    switch c {
    case 0x09...0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
        return true
    default:
        return false
    }
}

/// Rust `char::is_alphanumeric`: `Alphabetic` or a number (`Nd`, `Nl`, `No`).
func isAlphanumeric(_ c: UInt32) -> Bool {
    if c < 0x80 { return isAsciiAlnum(UInt16(c)) }
    guard let s = Unicode.Scalar(c) else { return false }
    let p = s.properties
    if p.isAlphabetic { return true }
    switch p.generalCategory {
    case .decimalNumber, .letterNumber, .otherNumber: return true
    default: return false
    }
}

/// Rust `char::is_ascii_digit`.
@inline(__always) func isAsciiDigitScalar(_ c: UInt32) -> Bool { c >= 0x30 && c <= 0x39 }

/// `\d` in the `regex` crate: a Unicode decimal digit (`Nd`).
func isDecimalDigit(_ c: UInt32) -> Bool {
    if c < 0x80 { return isAsciiDigitScalar(c) }
    guard let s = Unicode.Scalar(c) else { return false }
    return s.properties.generalCategory == .decimalNumber
}

// ----- strings ------------------------------------------------------------------

/// A `String` from `p[from..<to]`.
@inline(__always)
func string(_ p: UnsafePointer<UInt16>, _ from: Int, _ to: Int) -> String {
    String(decoding: UnsafeBufferPointer(start: p + from, count: to - from), as: UTF16.self)
}

extension Array where Element == UInt16 {
    /// A `String` from `self[from..<to]`.
    func string(_ from: Int, _ to: Int) -> String {
        String(decoding: self[from..<to], as: UTF16.self)
    }

    /// Start of `self[s..<e]` with leading Unicode whitespace removed (Rust `trim_start`).
    func trimStart(_ s: Int, _ e: Int) -> Int {
        var i = s
        while i < e {
            let (c, l) = scalar(at: i, end: e)
            if !isWhitespace(c) { break }
            i += l
        }
        return i
    }

    /// End of `self[s..<e]` with trailing Unicode whitespace removed (Rust `trim_end`).
    func trimEnd(_ s: Int, _ e: Int) -> Int {
        var i = e
        while i > s {
            let (c, l) = scalar(before: i, start: s)
            if !isWhitespace(c) { break }
            i -= l
        }
        return i
    }

    /// `self[s..<e]` trimmed on both sides (Rust `trim`).
    func trim(_ s: Int, _ e: Int) -> Range<Int> {
        let a = trimStart(s, e)
        return a..<trimEnd(a, e)
    }

    /// Whether `self[s..<e]` starts with `prefix`.
    func hasPrefix(_ prefix: [UInt16], at s: Int, end e: Int) -> Bool {
        guard e - s >= prefix.count else { return false }
        for (k, c) in prefix.enumerated() where self[s + k] != c { return false }
        return true
    }
}

/// Rust `str::split_whitespace().collect::<Vec<_>>().join(" ")`.
func collapseWhitespace(_ u: [UInt16]) -> [UInt16] {
    var out: [UInt16] = []
    out.reserveCapacity(u.count)
    var i = 0
    let n = u.count
    var pending = false
    while i < n {
        let (c, l) = u.scalar(at: i, end: n)
        if isWhitespace(c) {
            pending = !out.isEmpty
        } else {
            if pending { out.append(U.space); pending = false }
            out.append(contentsOf: u[i..<i + l])
        }
        i += l
    }
    return out
}

/// Byte-wise equality, as Rust compares strings (Swift's `==` uses canonical
/// equivalence instead).
@inline(__always)
func sameBytes(_ a: String, _ b: String) -> Bool {
    a.utf8.elementsEqual(b.utf8)
}

/// Rust `str::eq_ignore_ascii_case`.
func equalIgnoringASCIICase(_ a: String, _ b: String) -> Bool {
    let x = a.utf8, y = b.utf8
    guard x.count == y.count else { return false }
    for (p, q) in zip(x, y) {
        let lp = (p >= 0x41 && p <= 0x5A) ? p + 0x20 : p
        let lq = (q >= 0x41 && q <= 0x5A) ? q + 0x20 : q
        if lp != lq { return false }
    }
    return true
}
