// Dedicated scanners for data and markup formats: JSON, YAML, TOML,
// HTML/XML, CSS/SCSS, Markdown and diffs.

// MARK: - JSON

private let jsonConstants = WordTable(["true", "false", "null"])

func json(_ b: Buf, _ out: inout [HighlightToken]) {
    let n = b.count
    var i = 0
    while i < n {
        let c = b[i]
        if isWs(c) {
            i += 1
        } else if at(b, i, Ch.slash, Ch.slash) {
            push(&out, i, n, .comment)
            return
        } else if c == Ch.dquote {
            let end = min(findQuote(b, i + 1, Ch.dquote) ?? n, n)
            let after = skipWs(b, end)
            push(&out, i, end, after < n && b[after] == Ch.colon ? .property : .string)
            i = end
        } else if isDigit(c) || (c == Ch.minus && i + 1 < n && isDigit(b[i + 1])) {
            let end = numberEnd(b, c == Ch.minus ? i + 1 : i)
            push(&out, i, end, .number)
            i = end
        } else if isAlpha(c) {
            let e = identEnd(b, i, false, false)
            if let w = WordKey(b, i, e), jsonConstants.contains(w) {
                push(&out, i, e, .constant)
            }
            i = e
        } else if c == Ch.lbrace || c == Ch.rbrace || c == Ch.lbracket || c == Ch.rbracket || c == Ch.comma
            || c == Ch.colon
        {
            push(&out, i, i + 1, .punctuation)
            i += 1
        } else {
            i = nextChar(b, i)
        }
    }
}

// MARK: - YAML

private let yamlConstants = WordTable(["true", "false", "null", "yes", "no", "on", "off", "~"])
private let yamlNumberWords = WordTable([".inf", "-.inf", ".nan"])

private func yamlScalarKind(_ b: Buf, _ start: Int, _ end: Int) -> TokenKind? {
    let lower = WordKey(b, start, end, lower: true)
    if let lower, yamlConstants.contains(lower) {
        return .constant
    }
    var s = start
    if b[s] == Ch.minus || b[s] == Ch.plus {
        s += 1
    }
    var numeric = s < end && isDigit(b[s])
    var k = s
    while numeric && k < end {
        let c = b[k]
        if isAlpha(c) {
            numeric = isNumberLetter(c)
        } else {
            numeric = isDigit(c) || c == Ch.minus || c == Ch.colon || c == Ch.dot || c == Ch.underscore
                || c == Ch.plus
        }
        k += 1
    }
    if numeric {
        return .number
    }
    if let lower, yamlNumberWords.contains(lower) {
        return .number
    }
    return nil
}

/// Letters allowed in a YAML number: `eExXabcdefABCDEFTZo`.
@inline(__always)
private func isNumberLetter(_ c: UInt16) -> Bool {
    isHexDigit(c) || c == Ch.lowerX || c == Ch.upperX || c == 0x54 /* T */ || c == 0x5A /* Z */ || c == Ch.lowerO
}

/// Tokens of a YAML / TOML value starting at `i`.
private func dataValue(_ b: Buf, _ from: Int, toml: Bool, _ st: inout HighlightState, _ out: inout [HighlightToken]) {
    let n = b.count
    var i = from
    while i < n {
        let c = b[i]
        if isWs(c) {
            i += 1
            continue
        }
        if c == Ch.hash && (i == 0 || isWs(b[i - 1]) || toml) {
            push(&out, i, n, .comment)
            return
        }
        if toml && (c == Ch.dquote || c == Ch.apos) && at(b, i, c, c, c) {
            if let end = findTriple(b, i + 3, c) {
                push(&out, i, end, .string)
                i = end
            } else {
                push(&out, i, n, .string)
                st.set(Mode.triple, UInt32(c))
                return
            }
            continue
        }
        if c == Ch.dquote || c == Ch.apos {
            let end: Int
            if c == Ch.apos {
                end = position(b, i + 1, n, Ch.apos).map { $0 + 1 } ?? n
            } else {
                end = min(findQuote(b, i + 1, Ch.dquote) ?? n, n)
            }
            push(&out, i, end, .string)
            i = end
            continue
        }
        if c == Ch.lbracket || c == Ch.rbracket || c == Ch.lbrace || c == Ch.rbrace || c == Ch.comma {
            push(&out, i, i + 1, .punctuation)
            i += 1
            continue
        }
        if c == Ch.eq || ((c == Ch.pipe || c == Ch.gt) && !toml) {
            push(&out, i, i + 1, .operator)
            i += 1
            continue
        }
        if !toml && (c == Ch.amp || c == Ch.star) && i + 1 < n && !isWs(b[i + 1]) {
            var e = i + 1
            while e < n && !isWs(b[e]) && b[e] != Ch.comma && b[e] != Ch.rbracket && b[e] != Ch.rbrace {
                e += 1
            }
            push(&out, i, e, .attribute)
            i = e
            continue
        }
        if !toml && c == Ch.bang {
            var e = i + 1
            while e < n && !isWs(b[e]) {
                e += 1
            }
            push(&out, i, e, .type)
            i = e
            continue
        }
        // plain word
        var e = i
        while e < n && !isWs(b[e]) && !isPlainWordStop(b[e]) {
            e = nextChar(b, e)
        }
        if e == i {
            i = nextChar(b, i)
            continue
        }
        let after = skipWs(b, e)
        let next: UInt16? = after < n ? b[after] : nil
        if toml && next == Ch.eq {
            push(&out, i, e, .property)
        } else if !toml && b[e - 1] == Ch.colon && e - i > 1 {
            push(&out, i, e - 1, .property)
            push(&out, e - 1, e, .punctuation)
        } else if let k = yamlScalarKind(b, i, e) {
            push(&out, i, e, k)
        }
        i = e
    }
}

@inline(__always)
private func isPlainWordStop(_ c: UInt16) -> Bool {
    c == Ch.comma || c == Ch.rbracket || c == Ch.rbrace || c == Ch.eq || c == Ch.lbracket || c == Ch.lbrace
}

func yaml(_ b: Buf, _ out: inout [HighlightToken]) {
    let n = b.count
    let ws = skipWs(b, 0)
    if ws == n {
        return
    }
    if b[ws] == Ch.hash {
        push(&out, ws, n, .comment)
        return
    }
    let t = trimEnd(b, ws, n)
    if t - ws == 3 && (at(b, ws, Ch.minus, Ch.minus, Ch.minus) || at(b, ws, Ch.dot, Ch.dot, Ch.dot)) {
        push(&out, ws, ws + 3, .punctuation)
        return
    }
    var i = ws
    while i < n && b[i] == Ch.minus && (i + 1 == n || isWs(b[i + 1])) {
        push(&out, i, i + 1, .punctuation)
        i = skipWs(b, i + 1)
    }
    if i < n {
        // key
        var key: (end: Int, colon: Int)? = nil
        if b[i] == Ch.dquote || b[i] == Ch.apos {
            if let found = findQuote(b, i + 1, b[i]) {
                let end = min(found, n)
                let k = skipWs(b, end)
                if k < n && b[k] == Ch.colon && (k + 1 == n || isWs(b[k + 1])) {
                    key = (end, k)
                }
            }
        } else if !isFlowStart(b[i]) {
            var k = i
            while k < n {
                if b[k] == Ch.colon && (k + 1 == n || isWs(b[k + 1])) {
                    var ke = k
                    while ke > i && isWs(b[ke - 1]) {
                        ke -= 1
                    }
                    key = (ke, k)
                    break
                }
                if b[k] == Ch.hash && k > i && isWs(b[k - 1]) {
                    break
                }
                k += 1
            }
        }
        if let key {
            push(&out, i, key.end, .property)
            push(&out, key.colon, key.colon + 1, .punctuation)
            i = key.colon + 1
        }
    }
    var st = HighlightState()
    dataValue(b, i, toml: false, &st, &out)
}

/// `[ { & * ! | >`: a value, not a key, starts here.
@inline(__always)
private func isFlowStart(_ c: UInt16) -> Bool {
    switch c {
    case Ch.lbracket, Ch.lbrace, Ch.amp, Ch.star, Ch.bang, Ch.pipe, Ch.gt: return true
    default: return false
    }
}

// MARK: - TOML

private let doubleCloseBracket = units("]]")
private let closeBracket = units("]")

func toml(_ b: Buf, _ st: inout HighlightState, _ out: inout [HighlightToken]) {
    let n = b.count
    var i = 0
    if st.mode == Mode.triple {
        let q = UInt16(st.arg & 0xff)
        if let end = findTriple(b, 0, q) {
            push(&out, 0, end, .string)
            st.clear()
            i = end
        } else {
            push(&out, 0, n, .string)
            return
        }
    } else {
        st.clear()
    }
    i = skipWs(b, i)
    if i < n && b[i] == Ch.lbracket && st.mode == Mode.normal && out.isEmpty {
        let double = i + 1 < n && b[i + 1] == Ch.lbracket
        let open = double ? 2 : 1
        let close = findStr(b, i + open, double ? doubleCloseBracket : closeBracket) ?? n
        push(&out, i, i + open, .punctuation)
        push(&out, i + open, close, .type)
        let after = min(close + open, n)
        push(&out, close, after, .punctuation)
        dataValue(b, after, toml: true, &st, &out)
        return
    }
    dataValue(b, i, toml: true, &st, &out)
}

// MARK: - HTML / XML

private let commentOpen = units("<!--")
private let commentClose = units("-->")

func markup(_ b: Buf, _ st: inout HighlightState, _ out: inout [HighlightToken]) {
    let n = b.count
    var i = 0
    if st.mode == Mode.htmlComment {
        if let p = findStr(b, 0, commentClose) {
            push(&out, 0, p + 3, .comment)
            i = p + 3
            st.clear()
        } else {
            push(&out, 0, n, .comment)
            return
        }
    }
    var inTag = st.mode == Mode.htmlTag
    st.clear()
    while i < n {
        let c = b[i]
        if inTag {
            if isWs(c) {
                i += 1
            } else if at(b, i, Ch.slash, Ch.gt) || at(b, i, Ch.question, Ch.gt) {
                push(&out, i, i + 2, .punctuation)
                inTag = false
                i += 2
            } else if c == Ch.gt {
                push(&out, i, i + 1, .punctuation)
                inTag = false
                i += 1
            } else if c == Ch.dquote || c == Ch.apos {
                let end = position(b, i + 1, n, c).map { $0 + 1 } ?? n
                push(&out, i, end, .string)
                i = end
            } else if c == Ch.eq {
                push(&out, i, i + 1, .operator)
                i += 1
            } else {
                var e = i
                while e < n && !isWs(b[e]) && !isAttributeStop(b[e]) {
                    e = nextChar(b, e)
                }
                if e == i {
                    e = nextChar(b, i)
                }
                push(&out, i, e, .attribute)
                i = e
            }
            continue
        }
        if starts(b, i, commentOpen) {
            if let p = findStr(b, i + 4, commentClose) {
                push(&out, i, p + 3, .comment)
                i = p + 3
            } else {
                push(&out, i, n, .comment)
                st.set(Mode.htmlComment, 0)
                return
            }
            continue
        }
        if c == Ch.lt && i + 1 < n {
            let d = b[i + 1]
            let special = d == Ch.slash || d == Ch.bang || d == Ch.question
            let open = special ? 2 : 1
            let nameStart = i + open
            if nameStart < n && isAlpha(b[nameStart]) {
                var e = nameStart
                while e < n && (isAlnum(b[e]) || b[e] == Ch.colon || b[e] == Ch.underscore || b[e] == Ch.dot
                    || b[e] == Ch.minus)
                {
                    e += 1
                }
                push(&out, i, i + open, .punctuation)
                push(&out, nameStart, e, d == Ch.bang || d == Ch.question ? .keyword : .tag)
                inTag = true
                i = e
                continue
            }
        }
        if c == Ch.amp, let p = position(b, i, min(i + 12, n), Ch.semicolon), p - i > 1,
            isEntityBody(b, i + 1, p)
        {
            push(&out, i, p + 1, .constant)
            i = p + 1
            continue
        }
        i = nextChar(b, i)
    }
    if inTag {
        st.set(Mode.htmlTag, 0)
    }
}

@inline(__always)
private func isAttributeStop(_ c: UInt16) -> Bool {
    c == Ch.eq || c == Ch.gt || c == Ch.slash || c == Ch.dquote || c == Ch.apos
}

private func isEntityBody(_ b: Buf, _ from: Int, _ to: Int) -> Bool {
    for k in from..<to where !(isAlnum(b[k]) || b[k] == Ch.hash) {
        return false
    }
    return true
}

// MARK: - CSS / SCSS

private let important = units("important")
private let cssCommentClose = units("*/")

func css(_ b: Buf, _ scss: Bool, _ st: inout HighlightState, _ out: inout [HighlightToken]) {
    let n = b.count
    var i = 0
    if st.mode == Mode.blockComment {
        if let p = findStr(b, 0, cssCommentClose) {
            push(&out, 0, p + 2, .comment)
            i = p + 2
            st.clear()
        } else {
            push(&out, 0, n, .comment)
            return
        }
    }
    st.clear()
    let t = trimEnd(b, 0, n)
    var decl = !(t > 0 && (b[t - 1] == Ch.lbrace || b[t - 1] == Ch.comma)) && position(b, 0, t, Ch.colon) != nil
    while i < n {
        let c = b[i]
        if isWs(c) {
            i += 1
            continue
        }
        if at(b, i, Ch.slash, Ch.star) {
            if let p = findStr(b, i + 2, cssCommentClose) {
                push(&out, i, p + 2, .comment)
                i = p + 2
            } else {
                push(&out, i, n, .comment)
                st.set(Mode.blockComment, 1)
                return
            }
            continue
        }
        if scss && at(b, i, Ch.slash, Ch.slash) {
            push(&out, i, n, .comment)
            return
        }
        if c == Ch.dquote || c == Ch.apos {
            let end = min(findQuote(b, i + 1, c) ?? n, n)
            push(&out, i, end, .string)
            i = end
            continue
        }
        if c == Ch.at && i + 1 < n && isAlpha(b[i + 1]) {
            let e = identEnd(b, i + 1, false, true)
            push(&out, i, e, .keyword)
            i = e
            continue
        }
        if c == Ch.bang {
            // Rust skips Unicode whitespace to find `important` but only ASCII
            // whitespace to place the token's end; here both use the former, so
            // the token always ends right after `important`.
            let s = trimStart(b, i + 1, n)
            if starts(b, s, important) {
                push(&out, i, s + important.count, .keyword)
                i = s + important.count
                continue
            }
        }
        if c == Ch.hash && i + 1 < n {
            let e = identEnd(b, i + 1, false, true)
            if e > i + 1 {
                let len = e - i - 1
                let hex = (len == 3 || len == 4 || len == 6 || len == 8) && allHex(b, i + 1, e)
                push(&out, i, e, hex && decl ? .number : .type)
                i = e
                continue
            }
        }
        // Rust's `i + 2 < n` counted UTF-8 bytes; in code units `$` plus a
        // one-unit non-ASCII letter at the end of a line is no longer a variable
        // (just as `$a` there never was).
        if (c == Ch.dollar || (c == Ch.minus && i + 1 < n && b[i + 1] == Ch.minus)) && i + 2 < n {
            let s = c == Ch.dollar ? i + 1 : i + 2
            let e = identEnd(b, s, false, true)
            if e > s {
                push(&out, i, e, .property)
                i = e
                continue
            }
        }
        let numStart = isDigit(c) || ((c == Ch.dot || c == Ch.minus) && i + 1 < n && isDigit(b[i + 1]))
        if numStart && (i == 0 || !isAlnum(b[i - 1])) {
            var e = i + 1
            while e < n && (isDigit(b[e]) || b[e] == Ch.dot) {
                e += 1
            }
            while e < n && (isAlpha(b[e]) || b[e] == Ch.percent) {
                e += 1
            }
            push(&out, i, e, .number)
            i = e
            continue
        }
        if c == Ch.dot && !decl && i + 1 < n && (isAlpha(b[i + 1]) || b[i + 1] == Ch.underscore || b[i + 1] == Ch.minus) {
            let e = identEnd(b, i + 1, false, true)
            push(&out, i, e, .type)
            i = e
            continue
        }
        if isIdentStart(b, i, false) || c == Ch.minus {
            let e = max(identEnd(b, c == Ch.minus ? i + 1 : i, false, true), i + 1)
            let after = skipWs(b, e)
            let next: UInt16? = after < n ? b[after] : nil
            let kind: TokenKind?
            if next == Ch.lparen {
                kind = .function
            } else if decl && next == Ch.colon {
                kind = .property
            } else if !decl && i > 0 && b[i - 1] == Ch.colon {
                kind = .keyword
            } else if !decl {
                kind = .tag
            } else {
                kind = nil
            }
            if let kind {
                push(&out, i, e, kind)
            }
            i = e
            continue
        }
        switch c {
        case Ch.lbrace:
            decl = true
            push(&out, i, i + 1, .punctuation)
        case Ch.rbrace:
            decl = false
            push(&out, i, i + 1, .punctuation)
        case Ch.semicolon, Ch.colon, Ch.comma, Ch.lparen, Ch.rparen, Ch.lbracket, Ch.rbracket:
            push(&out, i, i + 1, .punctuation)
        case Ch.gt, Ch.plus, Ch.tilde, Ch.star, Ch.eq, Ch.amp:
            push(&out, i, i + 1, .operator)
        default:
            break
        }
        i = nextChar(b, i)
    }
}

private func allHex(_ b: Buf, _ from: Int, _ to: Int) -> Bool {
    for k in from..<to where !isHexDigit(b[k]) {
        return false
    }
    return true
}

// MARK: - Markdown

private let wikiClose = units("]]")

func markdown(_ b: Buf, _ out: inout [HighlightToken]) {
    let n = b.count
    let ws = skipWs(b, 0)
    if ws == n {
        return
    }
    var hashes = 0
    while ws + hashes < n && b[ws + hashes] == Ch.hash {
        hashes += 1
    }
    if ws <= 3 && (1...6).contains(hashes) && (ws + hashes == n || isWs(b[ws + hashes])) {
        push(&out, ws, n, .keyword)
        return
    }
    if at(b, ws, Ch.backtick, Ch.backtick, Ch.backtick) || at(b, ws, Ch.tilde, Ch.tilde, Ch.tilde) {
        push(&out, ws, n, .punctuation)
        return
    }
    if b[ws] == Ch.gt {
        push(&out, ws, n, .comment)
        return
    }
    var i = ws
    if (b[i] == Ch.minus || b[i] == Ch.star || b[i] == Ch.plus) && (i + 1 == n || isWs(b[i + 1])) {
        push(&out, i, i + 1, .punctuation)
        i += 1
    } else if isDigit(b[i]) {
        var k = i
        while k < n && isDigit(b[k]) {
            k += 1
        }
        if k < n && (b[k] == Ch.dot || b[k] == Ch.rparen) && (k + 1 == n || isWs(b[k + 1])) {
            push(&out, i, k + 1, .punctuation)
            i = k + 1
        }
    }
    while i < n {
        let c = b[i]
        if c == Ch.backtick {
            var run = 0
            while i + run < n && b[i + run] == Ch.backtick {
                run += 1
            }
            let end = findStr(b, i + run, Array(b[i..<(i + run)])).map { $0 + run } ?? n
            push(&out, i, end, .string)
            i = end
        } else if at(b, i, Ch.star, Ch.star) || at(b, i, Ch.underscore, Ch.underscore) {
            if let p = findStr(b, i + 2, [c, c]) {
                push(&out, i, p + 2, .type)
                i = p + 2
            } else {
                i += 2
            }
        } else if at(b, i, Ch.lbracket, Ch.lbracket) {
            let end = findStr(b, i + 2, wikiClose).map { $0 + 2 } ?? n
            push(&out, i, end, .function)
            i = end
        } else if c == Ch.lbracket, let close = position(b, i, n, Ch.rbracket), close + 1 < n,
            b[close + 1] == Ch.lparen
        {
            let end = position(b, close, n, Ch.rparen).map { $0 + 1 } ?? n
            push(&out, i, close + 1, .function)
            push(&out, close + 1, end, .string)
            i = end
        } else if c == Ch.hash && (i == 0 || isWs(b[i - 1])) && i + 1 < n && isAlnum(b[i + 1]) {
            let e = identEnd(b, i + 1, false, true)
            push(&out, i, e, .attribute)
            i = e
        } else {
            i = nextChar(b, i)
        }
    }
}

// MARK: - diff

private let diffHeaders = ["diff ", "index ", "new file", "deleted file", "similarity", "rename ", "old mode", "new mode"]
    .map(units)

func diff(_ b: Buf, _ out: inout [HighlightToken]) {
    let n = b.count
    if n == 0 {
        return
    }
    if at(b, 0, Ch.at, Ch.at) {
        let end = findStr(b, 2, [Ch.at, Ch.at]).map { $0 + 2 } ?? n
        push(&out, 0, end, .function)
        return
    }
    let kind: TokenKind
    if at(b, 0, Ch.plus, Ch.plus, Ch.plus) || at(b, 0, Ch.minus, Ch.minus, Ch.minus) {
        kind = .type
    } else if diffHeaders.contains(where: { starts(b, 0, $0) }) {
        kind = .keyword
    } else if b[0] == Ch.plus {
        kind = .string
    } else if b[0] == Ch.minus {
        kind = .attribute
    } else if b[0] == Ch.backslash {
        kind = .comment
    } else {
        return
    }
    push(&out, 0, n, kind)
}
