// Block-level parser: splits a note into lines and classifies each one.
//
// A single forward pass over the lines. Multi-line constructs (code, math,
// comments, frontmatter, tables, quotes) consume all of their lines at once;
// everything else is classified line by line, with a small list context
// (an indentation stack) carried from line to line.

private let NONE = Int.max

private struct Fence {
    var ch: UInt16
    var len: Int
}

private struct Item {
    var indentEnd: Int
    var cols: Int
    var marker: Range<Int>
    var ordered: UInt64?
    var task: TaskBox?
    var content: Int
}

/// Quote prefix and block shared by every line of a quote run.
private struct Ctx {
    var quote: QuotePrefix? = nil
    var block: Int? = nil
}

/// List context: `(indent columns, level)` of the open items.
private struct ListEntry {
    var cols: Int
    var level: Int
}

// ----- unit helpers -----------------------------------------------------------

private typealias P = UnsafePointer<UInt16>

@inline(__always)
private func skipWs(_ b: P, _ i: Int, _ e: Int) -> Int {
    var i = i
    while i < e && isWs(b[i]) { i += 1 }
    return i
}

@inline(__always)
private func trimEnd(_ b: P, _ s: Int, _ e: Int) -> Int {
    var e = e
    while e > s && isWs(b[e - 1]) { e -= 1 }
    return e
}

@inline(__always)
private func runEnd(_ b: P, _ i: Int, _ e: Int, _ c: UInt16) -> Int {
    var i = i
    while i < e && b[i] == c { i += 1 }
    return i
}

private func has(_ b: P, _ s: Int, _ e: Int, _ c: UInt16) -> Bool {
    var k = s
    while k < e {
        if b[k] == c { return true }
        k += 1
    }
    return false
}

/// `b[s..<e]` contains the two-unit sequence `c c`.
private func hasPair(_ b: P, _ s: Int, _ e: Int, _ c: UInt16) -> Bool {
    var k = s
    while k + 1 < e {
        if b[k] == c && b[k + 1] == c { return true }
        k += 1
    }
    return false
}

/// End of the leading whitespace and its width in columns (tab stop 4).
private func indent(_ b: P, _ s: Int, _ e: Int) -> (Int, Int) {
    var k = s
    var cols = 0
    while k < e {
        let c = b[k]
        if c == U.space {
            cols += 1
        } else if c == U.tab {
            cols += 4 - cols % 4
        } else {
            break
        }
        k += 1
    }
    return (k, cols)
}

/// `>` markers: depth and the end of the prefix.
private func quotePrefix(_ b: P, _ s: Int, _ e: Int) -> (Int, Int)? {
    var p = s
    var depth = 0
    while true {
        var q = p
        var sp = 0
        while q < e && isWs(b[q]) && sp < 3 {
            q += 1
            sp += 1
        }
        if q < e && b[q] == U.gt {
            depth += 1
            q += 1
            if q < e && isWs(b[q]) { q += 1 }
            p = q
        } else {
            break
        }
    }
    return depth > 0 ? (min(depth, 255), p) : nil
}

private func fenceOpen(_ b: P, _ s: Int, _ e: Int) -> (Fence, String)? {
    let k = skipWs(b, s, e)
    guard k < e else { return nil }
    let c = b[k]
    guard c == U.backtick || c == U.tilde else { return nil }
    let r = runEnd(b, k, e, c)
    if r - k < 3 { return nil }
    if c == U.backtick && has(b, r, e, U.backtick) { return nil }
    let ls = skipWs(b, r, e)
    var le = ls
    while le < e && !isWs(b[le]) && b[le] != U.lbrace && b[le] != U.comma { le += 1 }
    return (Fence(ch: c, len: r - k), string(b, ls, le).lowercased())
}

private func fenceClose(_ b: P, _ s: Int, _ e: Int, _ f: Fence) -> Bool {
    let k = skipWs(b, s, e)
    let r = runEnd(b, k, e, f.ch)
    return r - k >= f.len && skipWs(b, r, e) == e
}

private func isHr(_ b: P, _ s: Int, _ e: Int) -> Bool {
    var k = s
    var sp = 0
    while k < e && b[k] == U.space && sp < 3 {
        k += 1
        sp += 1
    }
    guard k < e else { return false }
    let c = b[k]
    guard c == U.dash || c == U.star || c == U.underscore else { return false }
    var count = 0
    while k < e {
        let x = b[k]
        if x == c {
            count += 1
        } else if !isWs(x) {
            return false
        }
        k += 1
    }
    return count >= 3
}

/// ATX heading: (level, marker, content, closing).
private func heading(_ b: P, _ s: Int, _ e: Int) -> (Int, Range<Int>, Range<Int>, Range<Int>?)? {
    var k = s
    var sp = 0
    while k < e && b[k] == U.space && sp < 3 {
        k += 1
        sp += 1
    }
    let hs = k
    k = runEnd(b, k, e, U.hash)
    let level = k - hs
    if level == 0 || level > 6 || (k < e && !isWs(b[k])) { return nil }
    let me = skipWs(b, k, e)
    let te = trimEnd(b, me, e)
    var h = te
    while h > me && b[h - 1] == U.hash { h -= 1 }
    if h < te {
        if h == me {
            return (level, hs..<me, me..<me, me..<te)
        }
        if isWs(b[h - 1]) {
            let cs = trimEnd(b, me, h)
            return (level, hs..<me, me..<cs, cs..<te)
        }
    }
    return (level, hs..<me, me..<e, nil)
}

private func listItem(_ b: P, _ s: Int, _ e: Int) -> Item? {
    let (k0, cols) = indent(b, s, e)
    var k = k0
    guard k < e else { return nil }
    let c = b[k]
    let marker: Range<Int>
    var ordered: UInt64? = nil
    if c == U.dash || c == U.star || c == U.plus {
        k += 1
        marker = k0..<k
    } else if isAsciiDigit(c) {
        var num: UInt64 = 0
        while k < e && isAsciiDigit(b[k]) && k - k0 < 10 {
            num = num * 10 + UInt64(b[k] - U.zero)
            k += 1
        }
        if k - k0 > 9 || k >= e || !(b[k] == U.dot || b[k] == U.rparen) { return nil }
        k += 1
        marker = k0..<k
        ordered = num
    } else {
        return nil
    }
    if k < e && !isWs(b[k]) { return nil }
    var content = skipWs(b, k, e)
    var task: TaskBox? = nil
    if content < e && b[content] == U.lbracket && content + 1 < e {
        let (ch, len) = scalar(b, at: content + 1, end: e)
        let close = content + 1 + len
        if close < e && b[close] == U.rbracket {
            let after = close + 1
            if after == e || isWs(b[after]) {
                task = TaskBox(range: content..<after, state: Character(Unicode.Scalar(ch) ?? "\u{FFFD}"))
                content = skipWs(b, after, e)
            }
        }
    }
    return Item(indentEnd: k0, cols: cols, marker: marker, ordered: ordered, task: task, content: content)
}

/// `[^label]:` + spaces → end of the label.
private func footnoteDef(_ b: P, _ s: Int, _ e: Int) -> Int? {
    guard s + 1 < e && b[s] == U.lbracket && b[s + 1] == U.caret else { return nil }
    var k = s + 2
    while k < e && b[k] != U.rbracket && !isAsciiWhitespace(b[k]) { k += 1 }
    if k == s + 2 || k + 1 >= e || b[k] != U.rbracket || b[k + 1] != U.colon { return nil }
    return skipWs(b, k + 2, e)
}

/// `> [!type]± title` → (type, fold, marker, title).
private func calloutHeader(_ b: P, _ s: Int, _ e: Int) -> (String, Character?, Range<Int>, Range<Int>)? {
    let p = skipWs(b, s, e)
    guard p + 1 < e && b[p] == U.lbracket && b[p + 1] == U.bang else { return nil }
    let ts = p + 2
    var k = ts
    while k < e && (isAsciiAlnum(b[k]) || b[k] == U.underscore || b[k] == U.dash) { k += 1 }
    if k == ts || k >= e || b[k] != U.rbracket { return nil }
    var lower = [UInt16]()
    lower.reserveCapacity(k - ts)
    for j in ts..<k { lower.append(asciiLower(b[j])) }
    let callout = String(decoding: lower, as: UTF16.self)
    var m = k + 1
    var fold: Character? = nil
    if m < e && (b[m] == U.plus || b[m] == U.dash) {
        fold = b[m] == U.plus ? "+" : "-"
        m += 1
    }
    let me = skipWs(b, m, e)
    let te = trimEnd(b, me, e)
    return (callout, fold, p..<me, me..<te)
}

/// Unescaped `|` positions in `s..<e`.
private func unescapedPipes(_ b: P, _ s: Int, _ e: Int) -> [Int] {
    var v: [Int] = []
    var k = s
    while k < e {
        let c = b[k]
        if c == U.backslash && k + 1 < e && isAsciiPunct(b[k + 1]) {
            k += 2
        } else if c == U.pipe {
            v.append(k)
            k += 1
        } else {
            k += 1
        }
    }
    return v
}

private func delimiterRow(_ b: P, _ s: Int, _ e: Int) -> [Align]? {
    let ts = skipWs(b, s, e)
    let te = trimEnd(b, ts, e)
    guard te > ts, has(b, ts, te, U.pipe) else { return nil }
    // Split on `|`.
    var parts: [(Int, Int)] = []
    var start = ts
    for k in ts..<te where b[k] == U.pipe {
        parts.append((start, k))
        start = k + 1
    }
    parts.append((start, te))
    if b[ts] == U.pipe { parts.removeFirst() }
    if te - ts > 1 && b[te - 1] == U.pipe { parts.removeLast() }
    if parts.isEmpty { return nil }
    var aligns: [Align] = []
    aligns.reserveCapacity(parts.count)
    for (a0, z0) in parts {
        // `trim_ascii`
        var a = a0, z = z0
        while a < z && isAsciiWhitespace(b[a]) { a += 1 }
        while z > a && isAsciiWhitespace(b[z - 1]) { z -= 1 }
        if a == z { return nil }
        let left = b[a] == U.colon
        let right = z - a > 1 && b[z - 1] == U.colon
        let ms = a + (left ? 1 : 0), me = z - (right ? 1 : 0)
        if ms >= me { return nil }
        for k in ms..<me where b[k] != U.dash { return nil }
        switch (left, right) {
        case (true, true): aligns.append(.center)
        case (true, false): aligns.append(.left)
        case (false, true): aligns.append(.right)
        case (false, false): aligns.append(.default)
        }
    }
    return aligns
}

/// Trimmed cell content ranges of a table row (see `LineKind.tableRow`).
private func splitCells(_ b: P, _ s: Int, _ e: Int, _ pipes: [Int]) -> [Range<Int>] {
    let ts = skipWs(b, s, e)
    let te = trimEnd(b, ts, e)
    let leading = pipes.first == ts
    let trailing = te > ts && pipes.last == te - 1 && (pipes.count > 1 || !leading)
    let inner = pipes[(leading ? 1 : 0)..<(pipes.count - (trailing ? 1 : 0))]
    var cells: [Range<Int>] = []
    cells.reserveCapacity(inner.count + 1)
    var start = leading ? ts + 1 : s
    func cell(_ a: Int, _ z: Int) -> Range<Int> {
        let cs = skipWs(b, a, z)
        let ce = trimEnd(b, cs, z)
        if cs == ce {
            let p = a + min(z - a, 1)
            return p..<p
        }
        return cs..<ce
    }
    for p in inner {
        cells.append(cell(start, p))
        start = p + 1
    }
    cells.append(cell(start, trailing ? te - 1 : e))
    return cells
}

/// `300` → (300, nil); `300x200` → (300, 200).
private func parseSize(_ text: String) -> (Int, Int?)? {
    let u = Array(text.utf16)
    let r = u.trim(0, u.count)
    func number(_ a: Int, _ z: Int) -> Int? {
        guard a < z else { return nil }
        var v: UInt64 = 0
        for k in a..<z {
            guard isAsciiDigit(u[k]) else { return nil }
            v = v * 10 + UInt64(u[k] - U.zero)
            if v > UInt64(UInt32.max) { return nil }
        }
        return Int(v)
    }
    if let x = u[r].firstIndex(of: U.x) {
        guard let w = number(r.lowerBound, x), let h = number(x + 1, r.upperBound) else { return nil }
        return (w, h)
    }
    guard let w = number(r.lowerBound, r.upperBound) else { return nil }
    return (w, nil)
}

private func percentDecode(_ s: String) -> String {
    if !s.utf8.contains(U8.percent) || s.contains("://") { return s }
    let b = Array(s.utf8)
    var out: [UInt8] = []
    out.reserveCapacity(b.count)
    func hex(_ c: UInt8) -> UInt8? {
        switch c {
        case 0x30...0x39: return c - 0x30
        case 0x41...0x46: return c - 0x41 + 10
        case 0x61...0x66: return c - 0x61 + 10
        default: return nil
        }
    }
    var i = 0
    while i < b.count {
        if b[i] == U8.percent && i + 2 < b.count, let h = hex(b[i + 1]), let l = hex(b[i + 2]) {
            out.append(h * 16 + l)
            i += 3
        } else {
            out.append(b[i])
            i += 1
        }
    }
    return String(validating: out, as: UTF8.self) ?? s
}

private enum U8 {
    static let percent: UInt8 = 0x25
}

/// Nesting level for a continuation line indented by `cols`.
private func governingLevel(_ list: [ListEntry], _ cols: Int) -> Int {
    let l = list.last(where: { $0.cols < cols })?.level ?? 0
    return min(l + 1, 255)
}

// ----- the parser ------------------------------------------------------------

struct BlockParser {
    private let b: P
    /// Start and end of every line (end excludes the `\n`, keeps a `\r`).
    private var starts: [Int] = []
    private var ends: [Int] = []
    /// Line end without a trailing `\r`.
    private var cends: [Int] = []
    /// `nextPct[i]`: first line `>= i` containing `%%`.
    private var nextPct: [Int] = []
    /// `nextMath[i]`: first line `>= i` whose trimmed text ends with `$$`.
    private var nextMath: [Int] = []
    private var lines: [Line] = []
    private var blocks: [Block] = []
    private var inline: InlineParser

    /// `text` must stay valid while the parser runs.
    init(_ text: UnsafePointer<UInt16>, count: Int) {
        b = text
        inline = InlineParser(doc: text, count: count)
        starts.reserveCapacity(count / 32 + 1)
        ends.reserveCapacity(count / 32 + 1)
        var start = 0
        var i = 0
        while i < count {
            if text[i] == U.lf {
                starts.append(start)
                ends.append(i)
                start = i + 1
            }
            i += 1
        }
        starts.append(start)
        ends.append(count)
        cends = ends
        for j in 0..<ends.count where ends[j] > starts[j] && text[ends[j] - 1] == U.cr {
            cends[j] -= 1
        }
    }

    @inline(__always) private func end(_ i: Int) -> Int { cends[i] }

    mutating func run() -> Document {
        defer { inline.deallocate() }
        let n = starts.count
        nextPct = [Int](repeating: NONE, count: n + 1)
        nextMath = [Int](repeating: NONE, count: n + 1)
        var i = n - 1
        while i >= 0 {
            let s = starts[i]
            let e = end(i)
            nextPct[i] = hasPair(b, s, e, U.percent) ? i : nextPct[i + 1]
            let te = trimEnd(b, s, e)
            nextMath[i] = te >= s + 2 && b[te - 2] == U.dollar && b[te - 1] == U.dollar ? i : nextMath[i + 1]
            i -= 1
        }
        lines.reserveCapacity(n)
        i = frontmatter()
        var list: [ListEntry] = []
        while i < n {
            i = topLine(i, &list)
        }
        return Document(lines: lines, blocks: blocks)
    }

    @discardableResult
    private mutating func push(_ i: Int, _ kind: LineKind, _ content: Range<Int>, _ ctx: Ctx, inlines: [Inline] = [], list: ListMarker? = nil, indentLevel: Int = 0) -> Int {
        lines.append(
            Line(
                range: starts[i]..<ends[i], kind: kind, quote: ctx.quote, list: list, content: content, inlines: inlines,
                block: ctx.block, indentLevel: indentLevel))
        return lines.count - 1
    }

    /// Push a line without inline content (empty content at the line end).
    private mutating func pushBare(_ i: Int, _ kind: LineKind, _ ctx: Ctx) {
        let e = end(i)
        push(i, kind, e..<e, ctx)
    }

    private mutating func inlines(_ r: Range<Int>) -> [Inline] {
        var v: [Inline] = []
        inline.parse(r, into: &v)
        return v
    }

    private mutating func pushBlock(_ kind: BlockKind, _ lines: Range<Int>) {
        let range = starts[lines.lowerBound]..<ends[lines.upperBound - 1]
        blocks.append(Block(kind: kind, lines: lines, range: range))
    }

    // ----- frontmatter -----

    private func isFmFence(_ i: Int, closing: Bool) -> Bool {
        let s = starts[i]
        let te = trimEnd(b, s, end(i))
        guard te - s == 3 else { return false }
        if b[s] == U.dash && b[s + 1] == U.dash && b[s + 2] == U.dash { return true }
        return closing && b[s] == U.dot && b[s + 1] == U.dot && b[s + 2] == U.dot
    }

    /// Parses frontmatter at the top; returns the first line after it.
    private mutating func frontmatter() -> Int {
        let n = starts.count
        if n < 2 || !isFmFence(0, closing: false) { return 0 }
        var close = -1
        for j in 1..<n where isFmFence(j, closing: true) {
            close = j
            break
        }
        guard close >= 0 else { return 0 }
        let ctx = Ctx(quote: nil, block: blocks.count)
        pushBare(0, .frontmatterFence, ctx)
        for j in 1..<close {
            pushBare(j, frontmatterLine(j), ctx)
        }
        pushBare(close, .frontmatterFence, ctx)
        pushBlock(.frontmatter, 0..<close + 1)
        return close + 1
    }

    private func frontmatterLine(_ i: Int) -> LineKind {
        let s = starts[i]
        let e = end(i)
        let ws = skipWs(b, s, e)
        let te = trimEnd(b, ws, e)
        let none = LineKind.frontmatter(key: nil, value: nil, item: nil)
        if ws == te || b[ws] == U.hash { return none }
        if b[ws] == U.dash && (ws + 1 == te || isWs(b[ws + 1])) {
            let iS = skipWs(b, ws + 1, te)
            return .frontmatter(key: nil, value: nil, item: iS < te ? iS..<te : nil)
        }
        var k = ws
        while k < te && !(b[k] == U.colon && (k + 1 == te || isWs(b[k + 1]))) { k += 1 }
        if k == ws || k >= te { return none }
        let keyEnd = trimEnd(b, ws, k)
        let vs = skipWs(b, k + 1, te)
        return .frontmatter(key: ws..<keyEnd, value: vs < te ? vs..<te : nil, item: nil)
    }

    // ----- top level -----

    private mutating func topLine(_ i: Int, _ list: inout [ListEntry]) -> Int {
        let n = starts.count
        let s = starts[i]
        let e = end(i)
        let (wsEnd, cols) = indent(b, s, e)
        let ctx = Ctx()
        if wsEnd == e {
            pushBare(i, .blank, ctx)
            return i + 1
        }
        if quotePrefix(b, s, e) != nil {
            var j = i + 1
            while j < n && quotePrefix(b, starts[j], end(j)) != nil { j += 1 }
            if cols == 0 { list.removeAll(keepingCapacity: true) }
            quoteRun(i, j)
            return j
        }
        let hr = isHr(b, s, e)
        let item = hr ? nil : listItem(b, s, e)
        if cols == 0 && item == nil { list.removeAll(keepingCapacity: true) }
        if case let (f, lang)? = fenceOpen(b, s, e) {
            return codeBlock(i, f, lang)
        }
        if let j = mathBlock(i) { return j }
        if let j = commentBlock(i) { return j }
        if headingLine(i, s, e, ctx) { return i + 1 }
        if hr {
            pushBare(i, .hr, ctx)
            return i + 1
        }
        if let item {
            itemLine(i, s, item, &list, ctx)
            return i + 1
        }
        if let j = table(i) { return j }
        tailLine(i, s, e, wsEnd, cols, list, ctx)
        return i + 1
    }

    private mutating func codeBlock(_ i: Int, _ f: Fence, _ lang: String) -> Int {
        let n = starts.count
        let ctx = Ctx(quote: nil, block: blocks.count)
        pushBare(i, .codeFence(open: true, lang: lang), ctx)
        var j = i + 1
        var closed = false
        while j < n {
            if fenceClose(b, starts[j], end(j), f) {
                pushBare(j, .codeFence(open: false, lang: ""), ctx)
                closed = true
                j += 1
                break
            }
            pushBare(j, .code, ctx)
            j += 1
        }
        pushBlock(.code(lang: lang, closed: closed), i..<j)
        return j
    }

    private mutating func mathBlock(_ i: Int) -> Int? {
        let s = starts[i]
        let e = end(i)
        let ts = skipWs(b, s, e)
        let te = trimEnd(b, ts, e)
        guard te - ts >= 2 && b[ts] == U.dollar && b[ts + 1] == U.dollar else { return nil }
        let ctx = Ctx(quote: nil, block: blocks.count)
        if te - ts >= 4 && b[te - 2] == U.dollar && b[te - 1] == U.dollar {
            let texS = skipWs(b, ts + 2, te - 2)
            let texE = trimEnd(b, texS, te - 2)
            pushBare(i, .math(tex: texS..<texE), ctx)
            pushBlock(.math(tex: string(b, texS, texE)), i..<i + 1)
            return i + 1
        }
        let close = i + 1 < nextMath.count ? nextMath[i + 1] : NONE
        if close == NONE { return nil }
        var parts: [String] = []
        if te - ts == 2 {
            pushBare(i, .mathFence, ctx)
        } else {
            let texS = skipWs(b, ts + 2, te)
            parts.append(string(b, texS, te))
            pushBare(i, .math(tex: texS..<te), ctx)
        }
        for j in (i + 1)..<close {
            let (s, e) = (starts[j], end(j))
            parts.append(string(b, s, e))
            pushBare(j, .math(tex: s..<e), ctx)
        }
        let (cs, ce) = (starts[close], end(close))
        let cts = skipWs(b, cs, ce)
        let cte = trimEnd(b, cts, ce)
        if cte - cts == 2 {
            pushBare(close, .mathFence, ctx)
        } else {
            let texE = trimEnd(b, cs, cte - 2)
            parts.append(string(b, cs, texE))
            pushBare(close, .math(tex: cs..<texE), ctx)
        }
        pushBlock(.math(tex: parts.joined(separator: "\n")), i..<close + 1)
        return close + 1
    }

    private mutating func commentBlock(_ i: Int) -> Int? {
        let s = starts[i]
        let e = end(i)
        let ts = skipWs(b, s, e)
        let te = trimEnd(b, ts, e)
        guard te - ts >= 2 && b[ts] == U.percent && b[ts + 1] == U.percent else { return nil }
        if hasPair(b, ts + 2, te, U.percent) { return nil }
        let close = i + 1 < nextPct.count ? nextPct[i + 1] : NONE
        if close == NONE { return nil }
        let ctx = Ctx(quote: nil, block: blocks.count)
        for j in i...close {
            let (s, e) = (starts[j], end(j))
            let ts = skipWs(b, s, e)
            let te = trimEnd(b, ts, e)
            let only = te - ts == 2 && b[ts] == U.percent && b[ts + 1] == U.percent
            let fence = only && (j == i || j == close)
            pushBare(j, fence ? .commentFence : .comment, ctx)
        }
        pushBlock(.comment, i..<close + 1)
        return close + 1
    }

    private mutating func table(_ i: Int) -> Int? {
        let n = starts.count
        if i + 1 >= n { return nil }
        let (s, e) = (starts[i], end(i))
        let pipes = unescapedPipes(b, s, e)
        if pipes.isEmpty { return nil }
        guard let aligns = delimiterRow(b, starts[i + 1], end(i + 1)) else { return nil }
        let cells = splitCells(b, s, e, pipes)
        if cells.count != aligns.count { return nil }
        let ctx = Ctx(quote: nil, block: blocks.count)
        tableRow(i, header: true, cells, pipes, ctx)
        pushBare(i + 1, .tableDelimiter, ctx)
        var j = i + 2
        while j < n {
            let (s, e) = (starts[j], end(j))
            if skipWs(b, s, e) == e { break }
            let pipes = unescapedPipes(b, s, e)
            if pipes.isEmpty { break }
            let cells = splitCells(b, s, e, pipes)
            tableRow(j, header: false, cells, pipes, ctx)
            j += 1
        }
        pushBlock(.table(aligns: aligns), i..<j)
        return j
    }

    private mutating func tableRow(_ i: Int, header: Bool, _ cells: [Range<Int>], _ pipes: [Int], _ ctx: Ctx) {
        var inl: [Inline] = []
        for c in cells {
            inline.parse(c, into: &inl)
        }
        let content = cells[0].lowerBound..<cells[cells.count - 1].upperBound
        let pipeRanges = pipes.map { $0..<$0 + 1 }
        push(i, .tableRow(header: header, cells: cells, pipes: pipeRanges), content, ctx, inlines: inl)
    }

    // ----- single-line kinds (shared with quotes) -----

    private mutating func headingLine(_ i: Int, _ s: Int, _ e: Int, _ ctx: Ctx) -> Bool {
        guard case let (level, marker, content, closing)? = heading(b, s, e) else { return false }
        let inl = inlines(content)
        push(i, .heading(level: level, marker: marker, closing: closing), content, ctx, inlines: inl)
        return true
    }

    private mutating func itemLine(_ i: Int, _ s: Int, _ item: Item, _ list: inout [ListEntry], _ ctx: Ctx) {
        while let last = list.last, last.cols >= item.cols { list.removeLast() }
        let level = min(list.count, 255)
        list.append(ListEntry(cols: item.cols, level: level))
        let e = end(i)
        let marker = ListMarker(
            indent: s..<item.indentEnd, level: level, marker: item.marker, ordered: item.ordered, task: item.task,
            prefix: s..<item.content)
        let inl = inlines(item.content..<e)
        push(i, .listItem, item.content..<e, ctx, inlines: inl, list: marker)
    }

    /// Embed, footnote definition, list continuation or plain paragraph.
    private mutating func tailLine(_ i: Int, _ s: Int, _ e: Int, _ wsEnd: Int, _ cols: Int, _ list: [ListEntry], _ ctx: Ctx) {
        let cont: Int? = !list.isEmpty && cols >= 2 ? governingLevel(list, cols) : nil
        if case let (kind, inl, range)? = embed(s, e) {
            push(i, kind, range, ctx, inlines: inl, indentLevel: cont ?? 0)
            return
        }
        if let le = footnoteDef(b, s, e) {
            let inl = inlines(le..<e)
            push(i, .footnoteDef(label: s..<le), le..<e, ctx, inlines: inl)
            return
        }
        let start = cont != nil ? wsEnd : s
        let inl = inlines(start..<e)
        push(i, .paragraph, start..<e, ctx, inlines: inl, indentLevel: cont ?? 0)
    }

    /// A line that is exactly one `![[…]]` or `![…](…)`.
    private mutating func embed(_ s: Int, _ e: Int) -> (LineKind, [Inline], Range<Int>)? {
        let ts = skipWs(b, s, e)
        let te = trimEnd(b, ts, e)
        if te < ts + 5 || b[ts] != U.bang || b[ts + 1] != U.lbracket || !(b[te - 1] == U.rbracket || b[te - 1] == U.rparen) {
            return nil
        }
        let inl = inlines(ts..<te)
        guard let first = inl.first, first.range == ts..<te else { return nil }
        let kind: LineKind
        switch first.kind {
        case .wikiLink(let target, _, true):
            // `inner.split_once('|')`: the size is after the first `|`.
            var size: (Int, Int?)? = nil
            for k in (ts + 3)..<(te - 2) where b[k] == U.pipe {
                size = parseSize(string(b, k + 1, te - 2))
                break
            }
            kind = .embed(target: target, width: size?.0, height: size?.1, wiki: true)
        case .image(let url):
            // `alt.rsplit_once('|')`: the size is after the last `|`.
            let c = first.content
            var size: (Int, Int?)? = nil
            var k = c.upperBound
            while k > c.lowerBound {
                k -= 1
                if b[k] == U.pipe {
                    size = parseSize(string(b, k + 1, c.upperBound))
                    break
                }
            }
            kind = .embed(target: percentDecode(url), width: size?.0, height: size?.1, wiki: false)
        default:
            return nil
        }
        return (kind, inl, ts..<te)
    }

    // ----- quotes -----

    private mutating func quoteRun(_ i0: Int, _ i1: Int) {
        let bi = blocks.count
        pushBlock(.quote, i0..<i1)
        var fence: Fence? = nil
        var list: [ListEntry] = []
        var depths: [Int] = []
        depths.reserveCapacity(i1 - i0)
        var nested: [(Int, Int, String, Character?)] = []
        var prevDepth = 0
        for i in i0..<i1 {
            let s = starts[i]
            let e = end(i)
            let (depth, ps) = quotePrefix(b, s, e) ?? (1, s)
            depths.append(depth)
            let prev = prevDepth
            prevDepth = depth
            let ctx = Ctx(quote: QuotePrefix(depth: depth, range: s..<ps), block: bi)
            if let f = fence {
                if fenceClose(b, ps, e, f) {
                    fence = nil
                    pushBare(i, .codeFence(open: false, lang: ""), ctx)
                } else {
                    pushBare(i, .code, ctx)
                }
                continue
            }
            let (wsEnd, cols) = indent(b, ps, e)
            if wsEnd == e {
                pushBare(i, .blank, ctx)
                continue
            }
            if i == i0 || depth > prev, case let (callout, fold, marker, title)? = calloutHeader(b, ps, e) {
                if i == i0 {
                    blocks[bi].kind = .callout(callout: callout, fold: fold)
                } else {
                    nested.append((i, depth, callout, fold))
                }
                let inl = inlines(title)
                push(i, .calloutHeader(callout: callout, fold: fold, marker: marker, title: title), title, ctx, inlines: inl)
                list.removeAll(keepingCapacity: true)
                continue
            }
            let hr = isHr(b, ps, e)
            let item = hr ? nil : listItem(b, ps, e)
            if cols == 0 && item == nil { list.removeAll(keepingCapacity: true) }
            if case let (f, lang)? = fenceOpen(b, ps, e) {
                fence = f
                pushBare(i, .codeFence(open: true, lang: lang), ctx)
                continue
            }
            if headingLine(i, ps, e, ctx) { continue }
            if hr {
                pushBare(i, .hr, ctx)
                continue
            }
            if let item {
                itemLine(i, ps, item, &list, ctx)
                continue
            }
            tailLine(i, ps, e, wsEnd, cols, list, ctx)
        }
        for (h, d, callout, fold) in nested {
            var end = h + 1
            while end < i1 && depths[end - i0] >= d { end += 1 }
            pushBlock(.callout(callout: callout, fold: fold), h..<end)
        }
    }
}
