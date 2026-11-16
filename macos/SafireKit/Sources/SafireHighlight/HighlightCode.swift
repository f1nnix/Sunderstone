// The table-driven engine for C-like and scripting languages.

/// Shell words after which the next word is a command.
private let shellCommandWords = WordTable(["then", "do", "else", "elif", "time", "exec", "eval"])

/// End of a block comment starting at `from` with `depth` levels open, and
/// the depth still open at the end of the line (0 = closed).
private func blockCommentEnd(_ spec: Spec, _ b: Buf, _ from: Int, _ depth: UInt32) -> (Int, UInt32) {
    guard let (open, close) = spec.blockComment else {
        return (b.count, 0)
    }
    var i = from
    var d = max(depth, 1)
    while i < b.count {
        if spec.nestedComments && open.matches(b, i) {
            d += 1
            i += open.count
        } else if close.matches(b, i) {
            d -= 1
            i += close.count
            if d == 0 {
                return (i, 0)
            }
        } else {
            i += 1
        }
    }
    return (b.count, d)
}

@inline(__always)
private func lineCommentAt(_ spec: Spec, _ b: Buf, _ i: Int) -> Bool {
    for lc in spec.lineComments where lc.matches(b, i) {
        let isHash = lc.c0 == Ch.hash && lc.c1 == 0
        if !(isHash && spec.hashNeedsSpace && i > 0 && !isWs(b[i - 1])) {
            return true
        }
    }
    return false
}

@inline(__always)
private func blockCommentAt(_ spec: Spec, _ b: Buf, _ i: Int) -> Bool {
    if let (open, _) = spec.blockComment {
        return open.matches(b, i)
    }
    return false
}

/// Rust char literal starting at `'`; `nil` for a lifetime.
private func rustChar(_ b: Buf, _ i: Int) -> Int? {
    let n = b.count
    if i + 2 >= n {
        return nil
    }
    if b[i + 1] == Ch.backslash {
        let lim = min(i + 14, n)
        return position(b, i + 3, lim, Ch.apos).map { $0 + 1 }
    }
    let (ch, w) = scalar(b, i + 1)
    let k = i + 1 + w
    return ch != "'" && k < n && b[k] == Ch.apos ? k + 1 : nil
}

func code(_ spec: Spec, _ b: Buf, _ st: inout HighlightState, _ out: inout [HighlightToken]) {
    let n = b.count
    var i = 0
    switch st.mode {
    case Mode.blockComment:
        let (end, depth) = blockCommentEnd(spec, b, 0, st.arg)
        push(&out, 0, end, .comment)
        if depth > 0 {
            st.set(Mode.blockComment, depth)
            return
        }
        st.clear()
        i = end
    case Mode.triple:
        let q = UInt16(st.arg & 0xff)
        if let end = findTriple(b, 0, q) {
            push(&out, 0, end, .string)
            st.clear()
            i = end
        } else {
            push(&out, 0, n, .string)
            return
        }
    case Mode.backtick, Mode.dq:
        let q = st.mode == Mode.backtick ? Ch.backtick : Ch.dquote
        if let end = findQuote(b, 0, q) {
            push(&out, 0, min(end, n), .string)
            st.clear()
            i = min(end, n)
        } else {
            push(&out, 0, n, .string)
            return
        }
    default:
        st.clear()
    }

    let first = skipWs(b, 0)
    var pending: TokenKind? = nil
    var prev: UInt16 = 0 // last significant code unit
    var cmdPos = spec.shell
    while i < n {
        let c = b[i]
        if isWs(c) {
            i += 1
            continue
        }
        if lineCommentAt(spec, b, i) {
            push(&out, i, n, .comment)
            return
        }
        if blockCommentAt(spec, b, i) {
            let open = spec.blockComment?.open.count ?? 2
            let (end, depth) = blockCommentEnd(spec, b, i + open, 1)
            push(&out, i, end, .comment)
            if depth > 0 {
                st.set(Mode.blockComment, depth)
                return
            }
            i = end
            continue
        }
        // strings
        if spec.tripleQuotes.contains(c) && at(b, i, c, c, c) {
            if let end = findTriple(b, i + 3, c) {
                push(&out, i, end, .string)
                i = end
            } else {
                push(&out, i, n, .string)
                st.set(Mode.triple, UInt32(c))
                return
            }
            prev = c
            pending = nil
            cmdPos = false
            continue
        }
        if c == Ch.apos && spec.rust {
            if let end = rustChar(b, i) {
                push(&out, i, end, .string)
                i = end
                prev = c
                continue
            }
            if i + 1 < n && isIdentStart(b, i + 1, false) {
                let e = identEnd(b, i + 1, false, false)
                push(&out, i, e, .attribute)
                i = e
                prev = 0x61 // a
                continue
            }
        }
        if spec.quotes.contains(c) {
            if let found = findQuote(b, i + 1, c) {
                let end = min(found, n)
                push(&out, i, end, .string)
                i = end
            } else {
                push(&out, i, n, .string)
                if c == Ch.backtick && spec.multilineBacktick {
                    st.set(Mode.backtick, 0)
                } else if c == Ch.dquote && spec.multilineDQ {
                    st.set(Mode.dq, 0)
                }
                return
            }
            prev = c
            pending = nil
            cmdPos = false
            continue
        }
        // numbers
        let prevUnit = i > 0 ? b[i - 1] : Ch.space
        let identBefore = isAlnum(prevUnit) || prevUnit == Ch.underscore
        if !identBefore
            && (isDigit(c) || (c == Ch.dot && i + 1 < n && isDigit(b[i + 1]) && prev != Ch.dot))
        {
            let end = numberEnd(b, i)
            push(&out, i, end, .number)
            i = end
            prev = Ch.zero
            cmdPos = false
            continue
        }
        // attributes, preprocessor, variables
        if c == Ch.at, let kind = spec.atKind {
            let s = i + 1 < n && b[i + 1] == Ch.at ? i + 2 : i + 1
            if s < n && isIdentStart(b, s, false) {
                let e = identEnd(b, s, false, false)
                push(&out, i, e, kind)
                i = e
                prev = 0x61
                continue
            }
        }
        if c == Ch.hash && spec.rust && i + 1 < n
            && (b[i + 1] == Ch.lbracket || (b[i + 1] == Ch.bang && i + 2 < n && b[i + 2] == Ch.lbracket))
        {
            var depth = 0
            var k = i
            while k < n {
                if b[k] == Ch.lbracket {
                    depth += 1
                } else if b[k] == Ch.rbracket {
                    depth -= 1
                    if depth == 0 {
                        k += 1
                        break
                    }
                }
                k += 1
            }
            k = min(k, n)
            push(&out, i, k, .attribute)
            i = k
            continue
        }
        if c == Ch.hash && spec.preprocessor && i == first {
            let s = skipWs(b, i + 1)
            let e = identEnd(b, s, false, false)
            push(&out, i, e, .attribute)
            i = e
            let t = skipWs(b, i)
            if t < n && b[t] == Ch.lt, let p = position(b, t, n, Ch.gt) {
                push(&out, t, p + 1, .string)
                i = p + 1
            }
            continue
        }
        if c == Ch.dollar && spec.dollarVars && i + 1 < n {
            let d = b[i + 1]
            let end: Int
            if d == Ch.lbrace {
                end = position(b, i, n, Ch.rbrace).map { $0 + 1 } ?? n
            } else if isIdentStart(b, i + 1, false) {
                end = identEnd(b, i + 1, false, false)
            } else if isDigit(d) || isShellSpecialVar(d) {
                end = i + 2
            } else {
                end = i
            }
            if end > i {
                push(&out, i, end, .property)
                i = end
                prev = 0x61
                cmdPos = false
                continue
            }
        }
        if spec.shell && c == Ch.minus && (i == 0 || isWs(b[i - 1])) && i + 1 < n
            && (isAlpha(b[i + 1]) || b[i + 1] == Ch.minus)
        {
            var e = i + 1
            while e < n && (isAlnum(b[e]) || b[e] == Ch.minus || b[e] == Ch.underscore) {
                e += 1
            }
            push(&out, i, e, .attribute)
            i = e
            prev = 0x61
            continue
        }
        if spec.rubySymbols && c == Ch.colon && i + 1 < n && !identBefore && prevUnit != Ch.colon
            && isIdentStart(b, i + 1, false)
        {
            let e = identEnd(b, i + 1, false, false)
            push(&out, i, e, .constant)
            i = e
            prev = 0x61
            continue
        }
        // identifiers
        if isIdentStart(b, i, spec.identDollar) {
            let e = identEnd(b, i, spec.identDollar, spec.shell)
            let after = skipWs(b, e)
            let next = after < n ? b[after] : 0
            if spec.rust && e + 1 < n && b[e] == Ch.bang
                && (b[e + 1] == Ch.lparen || b[e + 1] == Ch.lbracket || b[e + 1] == Ch.lbrace)
            {
                push(&out, i, e + 1, .function)
                i = e + 1
                prev = Ch.bang
                continue
            }
            if let k = classifyWord(spec, b, i, e, next: next, prev: prev, pending: &pending, cmdPos: &cmdPos) {
                push(&out, i, e, k)
            }
            i = e
            prev = 0x61
            continue
        }
        if isOperator(c) {
            var e = i + 1
            while e < n && isOperator(b[e]) && !lineCommentAt(spec, b, e) && !blockCommentAt(spec, b, e) {
                e += 1
            }
            push(&out, i, e, .operator)
            if spec.shell && (position(b, i, e, Ch.pipe) != nil || position(b, i, e, Ch.amp) != nil) {
                cmdPos = true
            }
            pending = nil
            prev = b[e - 1]
            i = e
            continue
        }
        if isPunctuation(c) {
            push(&out, i, i + 1, .punctuation)
            if spec.shell && (c == Ch.semicolon || c == Ch.lparen || c == Ch.lbrace) {
                cmdPos = true
            }
            pending = nil
            prev = c
            i += 1
            continue
        }
        prev = c
        i = nextChar(b, i)
    }
}

/// `$@ $# $? $$ $! $* $-`.
@inline(__always)
private func isShellSpecialVar(_ c: UInt16) -> Bool {
    switch c {
    case Ch.at, Ch.hash, Ch.question, Ch.dollar, Ch.bang, Ch.star, Ch.minus: return true
    default: return false
    }
}

private func classifyWord(
    _ spec: Spec,
    _ b: Buf,
    _ start: Int,
    _ end: Int,
    next: UInt16,
    prev: UInt16,
    pending: inout TokenKind?,
    cmdPos: inout Bool
) -> TokenKind? {
    let wasCmd = cmdPos
    cmdPos = false
    // Exact and (for case-insensitive languages) lowercased keys; nil for
    // words that cannot be in any table.
    let exact = WordKey(b, start, end)
    let key = spec.caseInsensitive ? WordKey(b, start, end, lower: true) : exact
    let isKeyword = key.map { spec.keywords.contains($0) } ?? false
    if let k = pending {
        pending = nil
        if !isKeyword {
            return k
        }
    }
    if isKeyword {
        if let exact {
            if spec.fnKeywords.contains(exact) {
                pending = .function
            } else if spec.typeKeywords.contains(exact) {
                pending = .type
            }
            if spec.shell && shellCommandWords.contains(exact) {
                cmdPos = true
            }
        }
        return .keyword
    }
    if let key {
        if spec.constants.contains(key) {
            return .constant
        }
        if spec.types.contains(key) {
            return .type
        }
    }
    if spec.shell {
        if next == Ch.eq {
            cmdPos = wasCmd
            return .property
        }
        return wasCmd ? .function : nil
    }
    let upper = startsUppercase(b, start)
    if next == Ch.lparen {
        return spec.capTypes && upper && prev != Ch.dot ? .type : .function
    }
    if prev == Ch.dot {
        return .property
    }
    if spec.capTypes && upper {
        return isAllCaps(b, start, end) ? .constant : .type
    }
    return nil
}

@inline(__always)
private func startsUppercase(_ b: Buf, _ i: Int) -> Bool {
    let c = b[i]
    if c < 0x80 {
        return c &- 0x41 < 26
    }
    return scalar(b, i).0.properties.isUppercase
}

/// More than one character, all upper case, ASCII digits or `_`.
///
/// Rust checked `word.len() > 1` in UTF-8 bytes, which made a lone non-ASCII
/// capital (`Ж`) a constant; counting characters makes it a type, like `T`.
private func isAllCaps(_ b: Buf, _ start: Int, _ end: Int) -> Bool {
    var k = start
    var chars = 0
    while k < end {
        let c = b[k]
        if c < 0x80 {
            if !(c &- 0x41 < 26 || isDigit(c) || c == Ch.underscore) {
                return false
            }
            k += 1
        } else {
            let (s, w) = scalar(b, k)
            if !s.properties.isUppercase {
                return false
            }
            k += w
        }
        chars += 1
    }
    return chars > 1
}
