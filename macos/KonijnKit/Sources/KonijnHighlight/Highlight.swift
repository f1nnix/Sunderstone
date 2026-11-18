// Per-line syntax highlighter for fenced code blocks.
//
// Hand-written tokenizers: a table-driven engine for C-like and scripting
// languages plus small dedicated scanners for data/markup formats. Tokens are
// sorted, non-overlapping ranges of UTF-16 code units into the line, so they
// map 1:1 onto `NSString` ranges. `HighlightState` carries block comments,
// multi-line strings and open HTML tags across lines.
//
// Ported from crates/markdown/src/highlight.rs. The scanners work on the
// line's UTF-16 code units with integer indices; Unicode scalars are decoded
// only where a rule needs a property (identifier letters, upper case). Where
// Rust compared byte offsets, the port compares code-unit offsets; the two
// agree on ASCII, and the few places where they would not are noted inline.

/// What a highlighted token is; the editor maps each kind to a colour.
public enum TokenKind: Sendable, Hashable, CaseIterable {
    case keyword
    case string
    case comment
    case number
    case type
    case function
    case constant
    case attribute
    case `operator`
    case punctuation
    case property
    case tag
}

/// One token of a highlighted line.
public struct HighlightToken: Sendable, Hashable {
    /// UTF-16 code-unit offsets relative to the start of the line (not the
    /// document): add the line's location to get an `NSString` range in the
    /// text storage.
    public var range: Range<Int>
    public var kind: TokenKind

    public init(range: Range<Int>, kind: TokenKind) {
        self.range = range
        self.kind = kind
    }
}

/// Carries multi-line state (block comments, multi-line strings, open HTML
/// tags) from one line of a code block to the next.
///
/// Start every code block with `HighlightState()` and pass the same value to
/// each of its lines in order. The default value means "nothing open".
public struct HighlightState: Sendable, Hashable {
    /// Low byte: mode; upper bits: mode argument (comment depth, quote char).
    var inner: UInt32

    public init() {
        inner = 0
    }
}

/// Tokenize one line of code.
///
/// - Parameters:
///   - line: The line's text, without its line break.
///   - lang: The fence's info string (`rust`, `py`, `json`, …), matched
///     case-insensitively; unknown or empty names get a generic highlighter.
///   - state: Multi-line state from the previous line of the same block;
///     updated for the next one.
/// - Returns: Sorted, non-overlapping, non-empty tokens whose ranges are
///   UTF-16 offsets into `line`.
public func highlightLine(_ line: String, lang: String, state: inout HighlightState) -> [HighlightToken] {
    let units = Array(line.utf16)
    return units.withUnsafeBufferPointer { highlightLine(utf16: $0, lang: lang, state: &state) }
}

/// Tokenize one line of code given as UTF-16 code units (for example the
/// characters of an `NSString` line range). Ranges are offsets into `line`.
public func highlightLine(utf16 line: [UInt16], lang: String, state: inout HighlightState) -> [HighlightToken] {
    line.withUnsafeBufferPointer { highlightLine(utf16: $0, lang: lang, state: &state) }
}

/// Tokenize one line of code given as UTF-16 code units. Ranges are offsets
/// into `line`. Lone surrogates are tolerated and treated as non-letters.
public func highlightLine(
    utf16 line: UnsafeBufferPointer<UInt16>,
    lang: String,
    state: inout HighlightState
) -> [HighlightToken] {
    var out: [HighlightToken] = []
    out.reserveCapacity(min(line.count, 16))
    switch language(of: lang) {
    case .code(let spec): code(spec, line, &state, &out)
    case .json: json(line, &out)
    case .yaml: yaml(line, &out)
    case .toml: toml(line, &state, &out)
    case .markup: markup(line, &state, &out)
    case .css(let scss): css(line, scss, &state, &out)
    case .markdown: markdown(line, &out)
    case .diff: diff(line, &out)
    }
    return out
}

// MARK: - State modes

enum Mode {
    static let normal: UInt32 = 0
    static let blockComment: UInt32 = 1
    static let triple: UInt32 = 2
    static let backtick: UInt32 = 3
    static let dq: UInt32 = 4
    static let htmlComment: UInt32 = 5
    static let htmlTag: UInt32 = 6
}

extension HighlightState {
    var mode: UInt32 { inner & 0xff }
    var arg: UInt32 { inner >> 8 }

    mutating func set(_ mode: UInt32, _ arg: UInt32) {
        inner = mode | (min(arg, 0x00ff_ffff) << 8)
    }

    mutating func clear() {
        inner = Mode.normal
    }
}

// MARK: - Shared scanning helpers

typealias Buf = UnsafeBufferPointer<UInt16>

/// ASCII code units the scanners compare against.
enum Ch {
    static let tab: UInt16 = 0x09
    static let cr: UInt16 = 0x0D
    static let space: UInt16 = 0x20
    static let bang: UInt16 = 0x21 // !
    static let dquote: UInt16 = 0x22 // "
    static let hash: UInt16 = 0x23 // #
    static let dollar: UInt16 = 0x24 // $
    static let percent: UInt16 = 0x25 // %
    static let amp: UInt16 = 0x26 // &
    static let apos: UInt16 = 0x27 // '
    static let lparen: UInt16 = 0x28 // (
    static let rparen: UInt16 = 0x29 // )
    static let star: UInt16 = 0x2A // *
    static let plus: UInt16 = 0x2B // +
    static let comma: UInt16 = 0x2C // ,
    static let minus: UInt16 = 0x2D // -
    static let dot: UInt16 = 0x2E // .
    static let slash: UInt16 = 0x2F // /
    static let zero: UInt16 = 0x30 // 0
    static let colon: UInt16 = 0x3A // :
    static let semicolon: UInt16 = 0x3B // ;
    static let lt: UInt16 = 0x3C // <
    static let eq: UInt16 = 0x3D // =
    static let gt: UInt16 = 0x3E // >
    static let question: UInt16 = 0x3F // ?
    static let at: UInt16 = 0x40 // @
    static let upperB: UInt16 = 0x42 // B
    static let upperE: UInt16 = 0x45 // E
    static let upperO: UInt16 = 0x4F // O
    static let upperX: UInt16 = 0x58 // X
    static let lbracket: UInt16 = 0x5B // [
    static let backslash: UInt16 = 0x5C // \
    static let rbracket: UInt16 = 0x5D // ]
    static let caret: UInt16 = 0x5E // ^
    static let underscore: UInt16 = 0x5F // _
    static let backtick: UInt16 = 0x60 // `
    static let lowerB: UInt16 = 0x62 // b
    static let lowerE: UInt16 = 0x65 // e
    static let lowerO: UInt16 = 0x6F // o
    static let lowerX: UInt16 = 0x78 // x
    static let lbrace: UInt16 = 0x7B // {
    static let pipe: UInt16 = 0x7C // |
    static let rbrace: UInt16 = 0x7D // }
    static let tilde: UInt16 = 0x7E // ~
}

/// UTF-16 code units of a string (patterns and table words).
@inline(__always)
func units(_ s: String) -> [UInt16] {
    Array(s.utf16)
}

@inline(__always)
func isWs(_ c: UInt16) -> Bool {
    c == Ch.space || c == Ch.tab || c == Ch.cr
}

@inline(__always)
func isDigit(_ c: UInt16) -> Bool {
    c &- 0x30 < 10
}

@inline(__always)
func isAlpha(_ c: UInt16) -> Bool {
    (c | 0x20) &- 0x61 < 26
}

@inline(__always)
func isAlnum(_ c: UInt16) -> Bool {
    isAlpha(c) || isDigit(c)
}

@inline(__always)
func isHexDigit(_ c: UInt16) -> Bool {
    isDigit(c) || (c | 0x20) &- 0x61 < 6
}

func skipWs(_ b: Buf, _ from: Int) -> Int {
    var i = from
    while i < b.count && isWs(b[i]) {
        i += 1
    }
    return i
}

/// Advance one character (one scalar: a surrogate pair counts as one) from `i`.
@inline(__always)
func nextChar(_ b: Buf, _ i: Int) -> Int {
    if UTF16.isLeadSurrogate(b[i]) && i + 1 < b.count && UTF16.isTrailSurrogate(b[i + 1]) {
        return i + 2
    }
    return i + 1
}

/// The scalar starting at `i` and its width in code units. A lone surrogate
/// decodes as U+FFFD.
@inline(__always)
func scalar(_ b: Buf, _ i: Int) -> (Unicode.Scalar, Int) {
    let c = b[i]
    if let s = Unicode.Scalar(c) {
        return (s, 1)
    }
    if UTF16.isLeadSurrogate(c) && i + 1 < b.count && UTF16.isTrailSurrogate(b[i + 1]) {
        let v = 0x10000 + ((UInt32(c) - 0xD800) << 10) + (UInt32(b[i + 1]) - 0xDC00)
        return (Unicode.Scalar(v) ?? "\u{FFFD}", 2)
    }
    return ("\u{FFFD}", 1)
}

/// Rust's `char::is_alphanumeric`: Alphabetic, or a number (Nd, Nl, No).
func isAlphanumeric(_ s: Unicode.Scalar) -> Bool {
    let p = s.properties
    if p.isAlphabetic {
        return true
    }
    switch p.generalCategory {
    case .decimalNumber, .letterNumber, .otherNumber: return true
    default: return false
    }
}

@inline(__always)
func push(_ out: inout [HighlightToken], _ start: Int, _ end: Int, _ kind: TokenKind) {
    if start < end {
        out.append(HighlightToken(range: start..<end, kind: kind))
    }
}

@inline(__always)
func at(_ b: Buf, _ i: Int, _ c0: UInt16, _ c1: UInt16) -> Bool {
    i + 1 < b.count && b[i] == c0 && b[i + 1] == c1
}

@inline(__always)
func at(_ b: Buf, _ i: Int, _ c0: UInt16, _ c1: UInt16, _ c2: UInt16) -> Bool {
    i + 2 < b.count && b[i] == c0 && b[i + 1] == c1 && b[i + 2] == c2
}

func starts(_ b: Buf, _ i: Int, _ pat: [UInt16]) -> Bool {
    if i + pat.count > b.count {
        return false
    }
    for k in 0..<pat.count where b[i + k] != pat[k] {
        return false
    }
    return true
}

/// End of a quoted string starting after the opening quote, honouring `\`.
func findQuote(_ b: Buf, _ from: Int, _ q: UInt16) -> Int? {
    var i = from
    while i < b.count {
        if b[i] == Ch.backslash {
            i += 2
            continue
        }
        if b[i] == q {
            return i + 1
        }
        i += 1
    }
    return nil
}

/// End of a `"""`-style string (after the closing triple), honouring `\`.
func findTriple(_ b: Buf, _ from: Int, _ q: UInt16) -> Int? {
    var i = from
    while i < b.count {
        if b[i] == Ch.backslash {
            i += 2
            continue
        }
        if b[i] == q && at(b, i, q, q, q) {
            return i + 3
        }
        i += 1
    }
    return nil
}

/// First occurrence of `pat` at or after `from`.
func findStr(_ b: Buf, _ from: Int, _ pat: [UInt16]) -> Int? {
    if from >= b.count || pat.isEmpty {
        return nil
    }
    let first = pat[0]
    var i = from
    while i + pat.count <= b.count {
        if b[i] == first && starts(b, i, pat) {
            return i
        }
        i += 1
    }
    return nil
}

/// First index of `c` in `from..<to`.
@inline(__always)
func position(_ b: Buf, _ from: Int, _ to: Int, _ c: UInt16) -> Int? {
    var i = from
    while i < to {
        if b[i] == c {
            return i
        }
        i += 1
    }
    return nil
}

/// Skip code units matching `f` or `_`.
@inline(__always)
func skipWhile(_ b: Buf, _ from: Int, _ f: (UInt16) -> Bool) -> Int {
    var k = from
    while k < b.count && (f(b[k]) || b[k] == Ch.underscore) {
        k += 1
    }
    return k
}

@inline(__always)
private func isRadixPrefix(_ c: UInt16) -> Bool {
    switch c {
    case Ch.lowerX, Ch.upperX, Ch.lowerB, Ch.upperB, Ch.lowerO, Ch.upperO: return true
    default: return false
    }
}

func numberEnd(_ b: Buf, _ i: Int) -> Int {
    let n = b.count
    var k = i
    if b[k] == Ch.zero && k + 1 < n && isRadixPrefix(b[k + 1]) {
        k = skipWhile(b, k + 2, isHexDigit)
    } else {
        if b[k] == Ch.dot {
            k += 1
        }
        k = skipWhile(b, k, isDigit)
        if k + 1 < n && b[k] == Ch.dot && isDigit(b[k + 1]) {
            k = skipWhile(b, k + 1, isDigit)
        }
        if k < n && (b[k] == Ch.lowerE || b[k] == Ch.upperE) {
            var m = k + 1
            if m < n && (b[m] == Ch.plus || b[m] == Ch.minus) {
                m += 1
            }
            if m < n && isDigit(b[m]) {
                k = skipWhile(b, m, isDigit)
            }
        }
    }
    while k < n && (isAlnum(b[k]) || b[k] == Ch.underscore) {
        k += 1
    }
    return k
}

func isIdentStart(_ b: Buf, _ i: Int, _ dollar: Bool) -> Bool {
    let c = b[i]
    if c < 0x80 {
        return isAlpha(c) || c == Ch.underscore || (dollar && c == Ch.dollar)
    }
    return scalar(b, i).0.properties.isAlphabetic
}

func identEnd(_ b: Buf, _ i: Int, _ dollar: Bool, _ dash: Bool) -> Int {
    var k = i
    while k < b.count {
        let c = b[k]
        if c < 0x80 {
            if isAlnum(c) || c == Ch.underscore || (dollar && c == Ch.dollar) || (dash && c == Ch.minus && k > i) {
                k += 1
            } else {
                break
            }
        } else {
            let (s, w) = scalar(b, k)
            if isAlphanumeric(s) {
                k += w
            } else {
                break
            }
        }
    }
    return k
}

@inline(__always)
func isOperator(_ c: UInt16) -> Bool {
    switch c {
    case Ch.plus, Ch.minus, Ch.star, Ch.slash, Ch.percent, Ch.eq, Ch.lt, Ch.gt, Ch.bang, Ch.amp, Ch.pipe,
        Ch.caret, Ch.tilde, Ch.question, Ch.colon:
        return true
    default:
        return false
    }
}

@inline(__always)
func isPunctuation(_ c: UInt16) -> Bool {
    switch c {
    case Ch.lparen, Ch.rparen, Ch.lbrace, Ch.rbrace, Ch.lbracket, Ch.rbracket, Ch.semicolon, Ch.comma, Ch.dot:
        return true
    default:
        return false
    }
}

/// Rust's `char::is_whitespace` (the White_Space property) for one code unit;
/// every White_Space scalar is in the BMP.
@inline(__always)
func isUnicodeWs(_ c: UInt16) -> Bool {
    if c < 0x80 {
        return c == Ch.space || (c >= 0x09 && c <= 0x0D)
    }
    return Unicode.Scalar(c)?.properties.isWhitespace ?? false
}

/// `to` moved back over trailing Unicode whitespace (`str::trim_end`).
func trimEnd(_ b: Buf, _ from: Int, _ to: Int) -> Int {
    var e = to
    while e > from && isUnicodeWs(b[e - 1]) {
        e -= 1
    }
    return e
}

/// `from` moved past leading Unicode whitespace (`str::trim_start`).
func trimStart(_ b: Buf, _ from: Int, _ to: Int) -> Int {
    var s = from
    while s < to && isUnicodeWs(b[s]) {
        s += 1
    }
    return s
}

/// An ASCII word of up to 16 characters packed into integers, so keyword
/// lookups compare two words instead of building a `String` per identifier.
struct WordKey: Equatable, Sendable {
    fileprivate var lo: UInt64 = 0
    fileprivate var hi: UInt64 = 0
    /// 0 only for the empty slots of a `WordTable`.
    fileprivate var count: UInt8 = 0

    static let maxLength = 16

    fileprivate init() {}

    /// The word `b[start..<end]`, ASCII-lowercased if `lower`; `nil` when it
    /// is empty, longer than 16 or not ASCII (no keyword is any of these).
    @inline(__always)
    init?(_ b: Buf, _ start: Int, _ end: Int, lower: Bool = false) {
        let len = end - start
        if len <= 0 || len > WordKey.maxLength {
            return nil
        }
        for k in 0..<len {
            var c = b[start + k]
            if c >= 0x80 {
                return nil
            }
            if lower && c &- 0x41 < 26 {
                c |= 0x20
            }
            if k < 8 {
                lo |= UInt64(c) << (8 * UInt64(k))
            } else {
                hi |= UInt64(c) << (8 * UInt64(k - 8))
            }
        }
        count = UInt8(len)
    }

    /// A table word. Traps on words a scanned identifier could never match.
    init(_ word: String, lower: Bool = false) {
        let u = units(word)
        let key = u.withUnsafeBufferPointer { WordKey($0, 0, $0.count, lower: lower) }
        guard let key else {
            preconditionFailure("keyword \(word) is not ASCII or longer than \(WordKey.maxLength)")
        }
        self = key
    }

    @inline(__always)
    fileprivate var hash: Int {
        let h = (lo &* 0x9E37_79B9_7F4A_7C15) ^ (hi &* 0xC2B2_AE3D_27D4_EB4F) ^ UInt64(count)
        return Int(truncatingIfNeeded: h ^ (h >> 29))
    }
}

/// A fixed set of words: open addressing with linear probing, at most half
/// full, so a lookup is a multiply and one or two compares.
struct WordTable: Sendable {
    private let slots: [WordKey]
    private let mask: Int

    init(_ words: [String], lower: Bool = false) {
        var size = 4
        while size < words.count * 2 {
            size *= 2
        }
        var slots = [WordKey](repeating: WordKey(), count: size)
        for w in words {
            let key = WordKey(w, lower: lower)
            var i = key.hash & (size - 1)
            while slots[i].count != 0 && slots[i] != key {
                i = (i + 1) & (size - 1)
            }
            slots[i] = key
        }
        self.slots = slots
        mask = size - 1
    }

    @inline(__always)
    func contains(_ key: WordKey) -> Bool {
        var i = key.hash & mask
        while true {
            let e = slots[i]
            if e == key {
                return true
            }
            if e.count == 0 {
                return false
            }
            i = (i + 1) & mask
        }
    }
}

/// A set of ASCII code units as a 128-bit mask.
struct AsciiSet: Sendable {
    private var lo: UInt64 = 0
    private var hi: UInt64 = 0

    init(_ chars: String) {
        for c in chars.utf16 {
            precondition(c < 0x80, "AsciiSet takes ASCII only")
            if c < 64 {
                lo |= 1 << UInt64(c)
            } else {
                hi |= 1 << UInt64(c - 64)
            }
        }
    }

    @inline(__always)
    func contains(_ c: UInt16) -> Bool {
        if c < 64 {
            return lo >> UInt64(c) & 1 != 0
        }
        if c < 128 {
            return hi >> UInt64(c - 64) & 1 != 0
        }
        return false
    }
}

/// A one- or two-unit ASCII pattern (`//`, `#`, `--`, `/*`, `*/`).
struct ShortPattern: Sendable {
    let c0: UInt16
    /// 0 for a one-unit pattern.
    let c1: UInt16

    var count: Int { c1 == 0 ? 1 : 2 }

    init(_ s: String) {
        let u = units(s)
        precondition(u.count == 1 || u.count == 2, "ShortPattern takes one or two units")
        c0 = u[0]
        c1 = u.count == 2 ? u[1] : 0
    }

    @inline(__always)
    func matches(_ b: Buf, _ i: Int) -> Bool {
        b[i] == c0 && (c1 == 0 || (i + 1 < b.count && b[i + 1] == c1))
    }
}
