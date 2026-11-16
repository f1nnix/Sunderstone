// Inline (span-level) parser.
//
// Works on one line's content range and produces `Inline`s whose ranges are
// UTF-16 offsets into the whole document.
//
// The parser runs one pass per construct, in precedence order. Every
// recognised construct becomes an *atom*: later passes jump over it, and its
// units are marked as covered so that covered text can't start a later
// construct. Link text and inline-footnote text are marked `text` instead of
// `opaque`: only emphasis and escapes may appear there, and each such text is
// its own emphasis *segment* (delimiters never pair across a segment
// boundary), mirroring how CommonMark parses link text as a nested sequence.

/// Unit not covered by any construct.
private let FREE: UInt8 = 0
/// Unit inside link / inline-footnote text: only emphasis and escapes.
private let TEXT: UInt8 = 1
/// Unit owned by a construct; nothing else may start or match here.
private let OPAQUE: UInt8 = 2

private struct Delim {
    var ch: UInt16
    /// Start of the not-yet-used part of the run.
    var pos: Int
    /// Remaining length.
    var count: Int
    /// Original run length (for the rule of 3).
    var orig: Int
    var canOpen: Bool
    var canClose: Bool
    var seg: UInt32
    var active: Bool
}

/// Units that can start or take part in some inline construct. A line
/// without any of them has no inlines.
@inline(__always)
private func isTrigger(_ c: UInt16) -> Bool {
    switch c {
    case U.backtick, U.backslash, U.percent, U.dollar, U.lbracket, U.lt, U.hash, U.caret, U.star, U.underscore,
        U.tilde, U.eq, U.colon:
        return true
    default:
        return false
    }
}

/// Unicode punctuation approximation: ASCII punctuation, or any non-ASCII
/// character that is neither alphanumeric nor whitespace (symbols such as
/// emoji count, as in CommonMark 0.31).
private func isPunct(_ c: UInt32) -> Bool {
    if c < 0x80 { return isAsciiPunct(UInt16(c)) }
    return !isAlphanumeric(c) && !isWhitespace(c)
}

/// (is whitespace, is punctuation) for flanking checks; line edges count as
/// whitespace.
private func classify(_ c: UInt32?) -> (Bool, Bool) {
    guard let c else { return (true, false) }
    return (isWhitespace(c), isPunct(c))
}

@inline(__always)
private func delimIndex(_ c: UInt16) -> Int {
    switch c {
    case U.star: return 0
    case U.underscore: return 1
    case U.tilde: return 2
    default: return 3
    }
}

/// Reusable inline parser; keeps its scratch buffers between lines.
///
/// Scratch memory is manually allocated (fast in debug builds too); call
/// `deallocate()` when done. Not copyable in practice: only `BlockParser`
/// owns one.
struct InlineParser {
    /// The whole document.
    private let doc: UnsafePointer<UInt16>
    private let docCount: Int
    /// The current line content: `doc + base`, `n` units.
    private var s: UnsafePointer<UInt16>
    private var n = 0
    private var base = 0
    private var capacity = 0
    private var level: UnsafeMutablePointer<UInt8>
    /// `jump[i]` is the end of the atom starting at `i` (0 = none).
    private var jump: UnsafeMutablePointer<Int>
    private var seg: UnsafeMutablePointer<UInt32>
    /// `esc[i]`: unit `i` is escaped by a preceding backslash.
    private var esc: UnsafeMutablePointer<Bool>
    /// `bmatch[i]` = index of the matching `]` + 1 for a `[` at `i`.
    private var bmatch: UnsafeMutablePointer<Int>
    /// `failed[len]` = position from which no closing backtick run of `len` exists.
    private let failed: UnsafeMutablePointer<Int>
    private var backslashes: [Int] = []
    private var stack: [Int] = []
    private var delims: [Delim] = []
    private var nextSeg: UInt32 = 1

    init(doc: UnsafePointer<UInt16>, count: Int) {
        self.doc = doc
        self.docCount = count
        self.s = doc
        let cap = 256
        capacity = cap
        level = .allocate(capacity: cap)
        jump = .allocate(capacity: cap)
        seg = .allocate(capacity: cap)
        esc = .allocate(capacity: cap)
        bmatch = .allocate(capacity: cap)
        failed = .allocate(capacity: 33)
    }

    func deallocate() {
        level.deallocate()
        jump.deallocate()
        seg.deallocate()
        esc.deallocate()
        bmatch.deallocate()
        failed.deallocate()
    }

    private mutating func reserve(_ size: Int) {
        guard size > capacity else { return }
        var cap = capacity
        while cap < size { cap *= 2 }
        level.deallocate()
        jump.deallocate()
        seg.deallocate()
        esc.deallocate()
        bmatch.deallocate()
        level = .allocate(capacity: cap)
        jump = .allocate(capacity: cap)
        seg = .allocate(capacity: cap)
        esc = .allocate(capacity: cap)
        bmatch = .allocate(capacity: cap)
        capacity = cap
    }

    /// Parse `doc[range]` and append its inlines (sorted by start, outer
    /// first on ties) to `out`.
    mutating func parse(_ range: Range<Int>, into out: inout [Inline]) {
        guard range.lowerBound < range.upperBound, range.upperBound <= docCount else { return }
        let s = doc + range.lowerBound
        let n = range.count
        var any = false
        for i in 0..<n where isTrigger(s[i]) {
            any = true
            break
        }
        guard any else { return }
        self.s = s
        self.n = n
        base = range.lowerBound
        reserve(n + 1)
        level.update(repeating: FREE, count: n + 1)
        jump.update(repeating: 0, count: n + 1)
        seg.update(repeating: 0, count: n + 1)
        esc.update(repeating: false, count: n + 1)
        backslashes.removeAll(keepingCapacity: true)
        nextSeg = 1

        let first = out.count
        codeSpans(&out)
        comments(&out)
        math(&out)
        wikilinks(&out)
        links(&out)
        autolinks(&out)
        footnoteRefs(&out)
        inlineFootnotes(&out)
        html(&out)
        urls(&out)
        tags(&out)
        blockId(&out)
        emphasis(&out)
        escapes(&out)
        if out.count - first > 1 {
            // Stable sort: by start, then outer (longer) first, then emission order.
            let sorted = out[first...].enumerated().sorted { a, b in
                let x = a.element.range, y = b.element.range
                if x.lowerBound != y.lowerBound { return x.lowerBound < y.lowerBound }
                if x.upperBound != y.upperBound { return x.upperBound > y.upperBound }
                return a.offset < b.offset
            }
            out.replaceSubrange(first..., with: sorted.map(\.element))
        }
    }

    // ----- helpers ---------------------------------------------------------

    private func emit(
        _ out: inout [Inline], _ kind: InlineKind, _ range: (Int, Int), _ content: (Int, Int), _ marks: [(Int, Int)]
    ) {
        let b = base
        out.append(
            Inline(
                kind: kind,
                range: b + range.0..<b + range.1,
                content: b + content.0..<b + content.1,
                marks: marks.map { b + $0.0..<b + $0.1 }
            ))
    }

    private func cover(_ from: Int, _ to: Int, _ lvl: UInt8) {
        var k = from
        while k < to {
            if level[k] < lvl { level[k] = lvl }
            k += 1
        }
    }

    /// Record an opaque atom.
    private func atom(_ from: Int, _ to: Int) {
        cover(from, to, OPAQUE)
        jump[from] = to
    }

    /// Give `from..<to` its own emphasis segment.
    private mutating func segment(_ from: Int, _ to: Int, outerAt: Int) {
        let outer = seg[outerAt]
        let id = nextSeg
        nextSeg = max(nextSeg &+ 1, 1)
        var k = from
        while k < to {
            if seg[k] == outer && level[k] != OPAQUE { seg[k] = id }
            k += 1
        }
    }

    /// Not covered and not escaped.
    @inline(__always)
    private func free(_ i: Int) -> Bool {
        level[i] == FREE && !esc[i]
    }

    private func runEnd(_ i: Int, _ c: UInt16) -> Int {
        var i = i
        while i < n && s[i] == c { i += 1 }
        return i
    }

    private func skipSpaces(_ i: Int) -> Int {
        var i = i
        while i < n && isWs(s[i]) { i += 1 }
        return i
    }

    private func contains(_ c: UInt16) -> Bool {
        for i in 0..<n where s[i] == c { return true }
        return false
    }

    private func contains(_ a: UInt16, _ b: UInt16, _ c: UInt16? = nil) -> Bool {
        var i = 0
        let need = c == nil ? 2 : 3
        while i + need <= n {
            if s[i] == a && s[i + 1] == b && (c == nil || s[i + 2] == c!) { return true }
            i += 1
        }
        return false
    }

    /// `s[a..<z]` with Unicode whitespace trimmed (Rust `str::trim`).
    private func trimmed(_ a: Int, _ z: Int) -> (Int, Int) {
        var a = a, z = z
        while a < z {
            let (c, l) = scalar(s, at: a, end: z)
            if !isWhitespace(c) { break }
            a += l
        }
        while z > a {
            let (c, l) = scalar(s, before: z, start: a)
            if !isWhitespace(c) { break }
            z -= l
        }
        return (a, z)
    }

    private func trimmedString(_ a: Int, _ z: Int) -> String {
        let (x, y) = trimmed(a, z)
        return string(s, x, y)
    }

    /// The scalar ending at `i`, or `nil` at the start of the line.
    @inline(__always)
    private func scalarBefore(_ i: Int) -> UInt32? {
        i > 0 ? scalar(s, before: i, start: 0).0 : nil
    }

    /// Match `[`/`]` pairs among free, unescaped brackets at top level.
    private mutating func matchBrackets() {
        bmatch.update(repeating: 0, count: n + 1)
        stack.removeAll(keepingCapacity: true)
        var i = 0
        while i < n {
            if jump[i] != 0 {
                i = jump[i]
                continue
            }
            if free(i) {
                if s[i] == U.lbracket {
                    stack.append(i)
                } else if s[i] == U.rbracket, let o = stack.popLast() {
                    bmatch[o] = i + 1
                }
            }
            i += 1
        }
    }

    // ----- passes ----------------------------------------------------------

    /// Code spans and backslash escapes in one left-to-right pass, so that an
    /// escaped backtick can't open a span and backslashes inside a span are
    /// literal.
    private mutating func codeSpans(_ out: inout [Inline]) {
        failed.update(repeating: Int.max, count: 33)
        var i = 0
        while i < n {
            let c = s[i]
            if c == U.backslash && i + 1 < n && isAsciiPunct(s[i + 1]) {
                esc[i + 1] = true
                backslashes.append(i)
                i += 2
            } else if c == U.backtick {
                let openEnd = runEnd(i, U.backtick)
                let len = openEnd - i
                let memo = len < 33
                var found = -1
                if !(memo && openEnd >= failed[len]) {
                    var k = openEnd
                    while k < n {
                        if s[k] == U.backtick {
                            let e = runEnd(k, U.backtick)
                            if e - k == len {
                                found = k
                                break
                            }
                            k = e
                        } else {
                            k += 1
                        }
                    }
                    if found < 0 && memo { failed[len] = openEnd }
                }
                if found >= 0 {
                    let close = found
                    let end = close + len
                    var cs = openEnd, ce = close
                    if ce - cs >= 2 && s[cs] == U.space && s[ce - 1] == U.space {
                        var nonSpace = false
                        for k in cs..<ce where s[k] != U.space {
                            nonSpace = true
                            break
                        }
                        if nonSpace {
                            cs += 1
                            ce -= 1
                        }
                    }
                    emit(&out, .code, (i, end), (cs, ce), [(i, cs), (ce, end)])
                    atom(i, end)
                    i = end
                } else {
                    i = openEnd
                }
            } else {
                i += 1
            }
        }
    }

    /// `%%comment%%`
    private mutating func comments(_ out: inout [Inline]) {
        var i = 0
        while i + 1 < n {
            if jump[i] != 0 {
                i = jump[i]
                continue
            }
            if s[i] == U.percent && s[i + 1] == U.percent && free(i) && free(i + 1) {
                var k = i + 2
                var found = -1
                while k + 1 < n {
                    if jump[k] != 0 {
                        k = jump[k]
                        continue
                    }
                    if s[k] == U.percent && s[k + 1] == U.percent && free(k) && free(k + 1) {
                        found = k
                        break
                    }
                    k += 1
                }
                guard found >= 0 else { return }
                k = found
                emit(&out, .comment, (i, k + 2), (i + 2, k), [(i, i + 2), (k, k + 2)])
                atom(i, k + 2)
                i = k + 2
                continue
            }
            i += 1
        }
    }

    /// `$tex$` (never `$$`).
    private mutating func math(_ out: inout [Inline]) {
        var i = 0
        while i < n {
            if jump[i] != 0 {
                i = jump[i]
                continue
            }
            if s[i] == U.dollar && free(i) && (i == 0 || s[i - 1] != U.dollar) && i + 1 < n && s[i + 1] != U.dollar
                && !isWs(s[i + 1])
            {
                var k = i + 1
                var found = -1
                while k < n {
                    if jump[k] != 0 {
                        k = jump[k]
                        continue
                    }
                    if s[k] == U.dollar && free(k) {
                        found = k
                        break
                    }
                    k += 1
                }
                if found >= 0 {
                    k = found
                    let afterBad = k + 1 < n && (isAsciiDigit(s[k + 1]) || s[k + 1] == U.dollar)
                    if !isWs(s[k - 1]) && !afterBad {
                        emit(&out, .math, (i, k + 1), (i + 1, k), [(i, i + 1), (k, k + 1)])
                        atom(i, k + 1)
                        i = k + 1
                        continue
                    }
                }
            }
            i += 1
        }
    }

    /// `[[target#heading|alias]]` and `![[…]]`.
    private mutating func wikilinks(_ out: inout [Inline]) {
        var i = 0
        while i + 1 < n {
            if jump[i] != 0 {
                i = jump[i]
                continue
            }
            if !(s[i] == U.lbracket && s[i + 1] == U.lbracket && free(i) && free(i + 1)) {
                i += 1
                continue
            }
            var k = i + 2
            var found = -1
            var nested = false
            while k + 1 < n {
                if jump[k] != 0 {
                    k = jump[k]
                    continue
                }
                if s[k] == U.lbracket && s[k + 1] == U.lbracket {
                    nested = true
                    break
                }
                if s[k] == U.rbracket && s[k + 1] == U.rbracket {
                    found = k
                    break
                }
                k += 1
            }
            guard found >= 0 else {
                if nested {
                    i += 1
                    continue
                }
                return
            }
            let close = found
            let inS = i + 2, inE = close
            let (ta, tz) = trimmed(inS, inE)
            if ta == tz {
                i = close
                continue
            }
            let embed = i > 0 && s[i - 1] == U.bang && free(i - 1)
            let start = embed ? i - 1 : i
            var bar: Int? = nil
            for p in inS..<inE where s[p] == U.pipe {
                bar = p
                break
            }
            let sep: Int, alias: Int
            if let p = bar {
                if p > inS && s[p - 1] == U.backslash {
                    (sep, alias) = (p - 1, p + 1)
                } else {
                    (sep, alias) = (p, p + 1)
                }
            } else {
                (sep, alias) = (inE, inE)
            }
            var hash: Int? = nil
            for p in inS..<sep where s[p] == U.hash {
                hash = p
                break
            }
            let target = trimmedString(inS, hash ?? sep)
            let heading = hash.map { trimmedString($0 + 1, sep) }
            let content: (Int, Int), openMark: (Int, Int)
            if bar != nil {
                (content, openMark) = ((alias, inE), (start, alias))
            } else {
                (content, openMark) = ((inS, inE), (start, inS))
            }
            let end = close + 2
            emit(&out, .wikiLink(target: target, heading: heading, embed: embed), (start, end), content, [openMark, (close, end)])
            atom(start, end)
            i = end
        }
    }

    /// `[text](dest "title")` and `![alt](url)`.
    private mutating func links(_ out: inout [Inline]) {
        guard contains(U.lparen) else { return }
        matchBrackets()
        var i = 0
        while i < n {
            if jump[i] != 0 {
                i = jump[i]
                continue
            }
            if s[i] == U.lbracket && free(i) && bmatch[i] != 0 {
                let close = bmatch[i] - 1
                if close + 1 < n && s[close + 1] == U.lparen, let dest = linkDest(close + 2) {
                    let (url, end) = dest
                    let image = i > 0 && s[i - 1] == U.bang && free(i - 1)
                    let start = image ? i - 1 : i
                    let kind: InlineKind = image ? .image(url: url) : .link(url: url)
                    emit(&out, kind, (start, end + 1), (i + 1, close), [(start, i + 1), (close, end + 1)])
                    if image {
                        atom(start, end + 1)
                    } else {
                        cover(start, i + 1, OPAQUE)
                        cover(close, end + 1, OPAQUE)
                        cover(i + 1, close, TEXT)
                        segment(i + 1, close, outerAt: i)
                        jump[start] = end + 1
                    }
                    i = end + 1
                    continue
                }
            }
            i += 1
        }
    }

    /// Parses `dest "title")` starting at `p` (just after `(`). Returns the
    /// destination and the index of the closing `)`.
    private func linkDest(_ p0: Int) -> (String, Int)? {
        var p = skipSpaces(p0)
        let url: String
        if p < n && s[p] == U.lt {
            var q = p + 1
            while q < n && s[q] != U.gt && s[q] != U.lt { q += 1 }
            guard q < n, s[q] == U.gt else { return nil }
            url = string(s, p + 1, q)
            p = q + 1
        } else {
            let us = p
            var depth = 0
            while p < n {
                if jump[p] != 0 {
                    p = jump[p]
                    continue
                }
                let c = s[p]
                if isWs(c) { break }
                if c == U.backslash && p + 1 < n && isAsciiPunct(s[p + 1]) {
                    p += 2
                    continue
                }
                if c == U.lparen {
                    depth += 1
                } else if c == U.rparen {
                    if depth == 0 { break }
                    depth -= 1
                }
                p += 1
            }
            p = min(p, n)
            url = string(s, us, p)
        }
        let beforeTitle = p
        p = skipSpaces(p)
        if p < n && p > beforeTitle && (s[p] == U.quote || s[p] == U.apos || s[p] == U.lparen) {
            let closer = s[p] == U.lparen ? U.rparen : s[p]
            var q = p + 1
            while q < n && s[q] != closer {
                if s[q] == U.backslash { q += 1 }
                q += 1
            }
            if q >= n { return nil }
            p = skipSpaces(q + 1)
        }
        // The closing paren must not sit inside an earlier construct.
        if p < n && s[p] == U.rparen && level[p] == FREE {
            return (url, p)
        }
        return nil
    }

    /// `<scheme://…>` and `<user@host.tld>`.
    private mutating func autolinks(_ out: inout [Inline]) {
        var i = 0
        while i < n {
            if jump[i] != 0 {
                i = jump[i]
                continue
            }
            if s[i] == U.lt && free(i) {
                var k = i + 1
                while k < n {
                    let c = s[k]
                    if c == U.space || c == U.tab || c == U.lt || c == U.gt || level[k] != FREE { break }
                    k += 1
                }
                if k < n && s[k] == U.gt && k > i + 1, let url = autolinkURL(i + 1, k) {
                    emit(&out, .autolink(url: url), (i, k + 1), (i + 1, k), [(i, i + 1), (k, k + 1)])
                    atom(i, k + 1)
                    i = k + 1
                    continue
                }
            }
            i += 1
        }
    }

    /// URL for an autolink body `s[a..<z]`, or `nil` when it isn't one.
    private func autolinkURL(_ a: Int, _ z: Int) -> String? {
        var p = a
        while p + 3 <= z {
            if s[p] == U.colon && s[p + 1] == U.slash && s[p + 2] == U.slash { break }
            p += 1
        }
        if p + 3 <= z {
            let len = p - a
            var valid = len >= 1 && len <= 32 && isAsciiAlpha(s[a])
            if valid {
                for k in a..<p {
                    let c = s[k]
                    if !(isAsciiAlnum(c) || c == U.plus || c == U.dot || c == U.dash) {
                        valid = false
                        break
                    }
                }
            }
            return valid && p + 3 < z ? string(s, a, z) : nil
        }
        let mailto: [UInt16] = Array("mailto:".utf16)
        if z - a >= mailto.count && (0..<mailto.count).allSatisfy({ s[a + $0] == mailto[$0] }) {
            return isEmail(a + mailto.count, z) ? string(s, a, z) : nil
        }
        return isEmail(a, z) ? "mailto:" + string(s, a, z) : nil
    }

    private func isEmail(_ a: Int, _ z: Int) -> Bool {
        var at = -1
        for k in a..<z where s[k] == U.at {
            at = k
            break
        }
        guard at >= 0, at > a else { return false }
        for k in a..<at {
            let c = s[k]
            if isAsciiAlnum(c) { continue }
            switch c {
            case U.dot, U.bang, U.hash, U.dollar, U.percent, 0x26, U.apos, U.star, U.plus, U.slash, U.eq, 0x3F, U.caret,
                U.underscore, U.backtick, U.lbrace, U.pipe, 0x7D, U.tilde, U.dash:
                continue
            default:
                return false
            }
        }
        // Labels split by `.`: at least two, each non-empty, alphanumeric or
        // `-`, not starting or ending with `-`.
        var labels = 0
        var ls = at + 1
        var k = at + 1
        while true {
            if k == z || s[k] == U.dot {
                if k == ls || s[ls] == U.dash || s[k - 1] == U.dash { return false }
                labels += 1
                if k == z { break }
                ls = k + 1
            } else if !(isAsciiAlnum(s[k]) || s[k] == U.dash) {
                return false
            }
            k += 1
        }
        return labels >= 2
    }

    /// `[^label]`
    private mutating func footnoteRefs(_ out: inout [Inline]) {
        var i = 0
        while i + 2 < n {
            if jump[i] != 0 {
                i = jump[i]
                continue
            }
            if s[i] == U.lbracket && s[i + 1] == U.caret && free(i) && free(i + 1) {
                var k = i + 2
                while k < n && s[k] != U.rbracket && !isAsciiWhitespace(s[k]) && level[k] == FREE { k += 1 }
                if k < n && s[k] == U.rbracket && k > i + 2 && free(k) {
                    emit(&out, .footnoteRef, (i, k + 1), (i + 2, k), [(i, i + 2), (k, k + 1)])
                    atom(i, k + 1)
                    i = k + 1
                    continue
                }
            }
            i += 1
        }
    }

    /// `^[note text]`
    private mutating func inlineFootnotes(_ out: inout [Inline]) {
        guard contains(U.caret, U.lbracket) else { return }
        matchBrackets()
        var i = 0
        while i + 1 < n {
            if jump[i] != 0 {
                i = jump[i]
                continue
            }
            if s[i] == U.caret && s[i + 1] == U.lbracket && free(i) && free(i + 1) && bmatch[i + 1] != 0 {
                let close = bmatch[i + 1] - 1
                if close > i + 2 {
                    let end = close + 1
                    emit(&out, .inlineFootnote, (i, end), (i + 2, close), [(i, i + 2), (close, end)])
                    cover(i, i + 2, OPAQUE)
                    cover(close, end, OPAQUE)
                    cover(i + 2, close, TEXT)
                    segment(i + 2, close, outerAt: i)
                    jump[i] = end
                    i = end
                    continue
                }
            }
            i += 1
        }
    }

    /// `<tag …>`, `</tag>`, `<br/>`, `<!-- … -->`.
    private mutating func html(_ out: inout [Inline]) {
        var i = 0
        while i < n {
            if jump[i] != 0 {
                i = jump[i]
                continue
            }
            if s[i] == U.lt && free(i), let end = htmlTagEnd(i) {
                var allFree = true
                for k in i..<end where level[k] != FREE {
                    allFree = false
                    break
                }
                if allFree {
                    emit(&out, .html, (i, end), (i, end), [])
                    atom(i, end)
                    i = end
                    continue
                }
            }
            i += 1
        }
    }

    /// End (exclusive) of an HTML tag or comment starting at `s[i] == '<'`.
    private func htmlTagEnd(_ i: Int) -> Int? {
        if i + 4 <= n && s[i + 1] == U.bang && s[i + 2] == U.dash && s[i + 3] == U.dash {
            var k = i + 4
            while k + 3 <= n {
                if s[k] == U.dash && s[k + 1] == U.dash && s[k + 2] == U.gt { return k + 3 }
                k += 1
            }
            return nil
        }
        var k = i + 1
        let closing = k < n && s[k] == U.slash
        if closing { k += 1 }
        guard k < n && isAsciiAlpha(s[k]) else { return nil }
        while k < n && (isAsciiAlnum(s[k]) || s[k] == U.dash) { k += 1 }
        if closing {
            k = skipSpaces(k)
            return k < n && s[k] == U.gt ? k + 1 : nil
        }
        if k < n && s[k] == U.gt { return k + 1 }
        if k + 1 < n && s[k] == U.slash && s[k + 1] == U.gt { return k + 2 }
        if k < n && isWs(s[k]) {
            var quote: UInt16 = 0
            while k < n {
                let c = s[k]
                if quote != 0 {
                    if c == quote { quote = 0 }
                } else if c == U.quote || c == U.apos {
                    quote = c
                } else if c == U.gt {
                    return k + 1
                } else if c == U.lt {
                    return nil
                }
                k += 1
            }
        }
        return nil
    }

    /// Bare `http(s)://` URLs.
    private mutating func urls(_ out: inout [Inline]) {
        guard contains(U.colon, U.slash, U.slash) else { return }
        let https = Array("https://".utf16)
        var i = 0
        while i < n {
            if jump[i] != 0 {
                i = jump[i]
                continue
            }
            if s[i] != U.h || level[i] != FREE {
                i += 1
                continue
            }
            // "http://" or "https://"
            var scheme = 0
            if i + 7 <= n && (0..<4).allSatisfy({ s[i + $0] == https[$0] }) {
                if i + 8 <= n && s[i + 4] == 0x73 && s[i + 5] == U.colon && s[i + 6] == U.slash && s[i + 7] == U.slash {
                    scheme = 8
                } else if s[i + 4] == U.colon && s[i + 5] == U.slash && s[i + 6] == U.slash {
                    scheme = 7
                }
            }
            if scheme == 0 {
                i += 1
                continue
            }
            if let prev = scalarBefore(i), isAlphanumeric(prev) {
                i += 1
                continue
            }
            var k = i + scheme
            while k < n {
                if jump[k] != 0 || level[k] != FREE { break }
                let c = s[k]
                if c < 0x80 {
                    if c <= U.space || c == U.lt || c == U.gt || c == 0x7F { break }
                    k += 1
                } else {
                    let (ch, l) = scalar(s, at: k, end: n)
                    if isWhitespace(ch) { break }
                    k += l
                }
            }
            let minEnd = i + scheme
            while k > minEnd {
                let last = s[k - 1]
                let trim: Bool
                switch last {
                case U.dot, U.comma, 0x3B, U.colon, U.bang, 0x3F, U.star, U.underscore, U.tilde, U.apos, U.quote:
                    trim = true
                case U.rparen:
                    trim = count(i, k, U.lparen) < count(i, k, U.rparen)
                case U.rbracket:
                    trim = count(i, k, U.lbracket) < count(i, k, U.rbracket)
                default:
                    trim = false
                }
                if !trim { break }
                k -= 1
            }
            if k > minEnd {
                emit(&out, .url(url: string(s, i, k)), (i, k), (i, k), [])
                atom(i, k)
                i = k
                continue
            }
            i += 1
        }
    }

    private func count(_ a: Int, _ z: Int, _ c: UInt16) -> Int {
        var r = 0
        for k in a..<z where s[k] == c { r += 1 }
        return r
    }

    /// `#tag`, `#nested/tag`.
    private mutating func tags(_ out: inout [Inline]) {
        var i = 0
        while i + 1 < n {
            if jump[i] != 0 {
                i = jump[i]
                continue
            }
            if s[i] == U.hash && free(i) {
                let ok: Bool
                if let prev = scalarBefore(i) {
                    ok = isWhitespace(prev) || prev == 0x28
                } else {
                    ok = true
                }
                if ok {
                    var k = i + 1
                    var nonDigit = false
                    while k < n {
                        let (ch, l) = scalar(s, at: k, end: n)
                        let good = isAlphanumeric(ch) || ch == 0x5F || ch == 0x2F || ch == 0x2D
                        if !good || level[k] != FREE || esc[k] { break }
                        if !isAsciiDigitScalar(ch) { nonDigit = true }
                        k += l
                    }
                    if k > i + 1 && nonDigit {
                        emit(&out, .tag, (i, k), (i, k), [])
                        atom(i, k)
                        i = k
                        continue
                    }
                }
            }
            i += 1
        }
    }

    /// ` ^block-id` at the end of the line.
    private mutating func blockId(_ out: inout [Inline]) {
        var e = n
        while e > 0 && isWs(s[e - 1]) { e -= 1 }
        var k = e
        while k > 0 && (isAsciiAlnum(s[k - 1]) || s[k - 1] == U.dash) { k -= 1 }
        if k == e || k == 0 || s[k - 1] != U.caret { return }
        let caret = k - 1
        if caret > 0 && !isWs(s[caret - 1]) { return }
        if esc[caret] { return }
        for j in caret..<e where level[j] != FREE { return }
        emit(&out, .blockId, (caret, e), (caret, e), [])
        atom(caret, e)
    }

    /// CommonMark delimiter-run algorithm for `*`/`_`, plus `~~` and `==`.
    private mutating func emphasis(_ out: inout [Inline]) {
        delims.removeAll(keepingCapacity: true)
        var i = 0
        while i < n {
            let c = s[i]
            if !(c == U.star || c == U.underscore || c == U.tilde || c == U.eq) || level[i] == OPAQUE || esc[i] {
                i += 1
                continue
            }
            var j = i + 1
            while j < n && s[j] == c && level[j] != OPAQUE && !esc[j] { j += 1 }
            let len = j - i
            if (c == U.tilde || c == U.eq) && len != 2 {
                i = j
                continue
            }
            let (pw, pp) = classify(scalarBefore(i))
            let (nw, np) = classify(j < n ? scalar(s, at: j, end: n).0 : nil)
            let left = !nw && (!np || pw || pp)
            let right = !pw && (!pp || nw || np)
            let canOpen: Bool, canClose: Bool
            if c == U.underscore {
                (canOpen, canClose) = (left && (!right || pp), right && (!left || np))
            } else {
                (canOpen, canClose) = (left, right)
            }
            if canOpen || canClose {
                delims.append(
                    Delim(ch: c, pos: i, count: len, orig: len, canOpen: canOpen, canClose: canClose, seg: seg[i], active: true))
            }
            i = j
        }
        if delims.count < 2 { return }
        delims.sort { $0.seg != $1.seg ? $0.seg < $1.seg : $0.pos < $1.pos }
        var lo = 0
        while lo < delims.count {
            var hi = lo + 1
            while hi < delims.count && delims[hi].seg == delims[lo].seg { hi += 1 }
            matchDelims(lo, hi, &out)
            lo = hi
        }
    }

    private mutating func matchDelims(_ lo: Int, _ hi: Int, _ out: inout [Inline]) {
        var bottom = [Int](repeating: lo, count: 24)
        for c in lo..<hi {
            while true {
                let cl = delims[c]
                if !cl.active || !cl.canClose || cl.count == 0 { break }
                let emph = cl.ch == U.star || cl.ch == U.underscore
                let key = delimIndex(cl.ch) * 6 + (cl.canOpen ? 3 : 0) + cl.orig % 3
                var found = -1
                var o = c
                while o > bottom[key] {
                    o -= 1
                    let op = delims[o]
                    if !op.active || op.ch != cl.ch || !op.canOpen || op.count == 0 { continue }
                    if emph && (op.canClose || cl.canOpen) && (op.orig + cl.orig) % 3 == 0
                        && !(op.orig % 3 == 0 && cl.orig % 3 == 0)
                    {
                        continue
                    }
                    found = o
                    break
                }
                guard found >= 0 else {
                    bottom[key] = c
                    if !cl.canOpen { delims[c].active = false }
                    break
                }
                let op = delims[found]
                let used = (!emph || (op.count >= 2 && cl.count >= 2)) ? 2 : 1
                let kind: InlineKind
                switch cl.ch {
                case U.tilde: kind = .strike
                case U.eq: kind = .highlight
                default: kind = used == 2 ? .strong : .emphasis
                }
                let os = op.pos + op.count - used
                let cs = cl.pos
                emit(&out, kind, (os, cs + used), (os + used, cs), [(os, os + used), (cs, cs + used)])
                delims[found].count -= used
                if delims[found].count == 0 { delims[found].active = false }
                delims[c].pos += used
                delims[c].count -= used
                for d in (found + 1)..<c { delims[d].active = false }
            }
        }
    }

    /// Emit `\x` escapes that aren't swallowed by an opaque construct.
    private func escapes(_ out: inout [Inline]) {
        for p in backslashes where level[p] != OPAQUE && level[p + 1] != OPAQUE {
            emit(&out, .escape, (p, p + 2), (p + 1, p + 2), [(p, p + 1)])
        }
    }
}
