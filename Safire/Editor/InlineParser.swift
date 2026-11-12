import Foundation

enum InlineKind {
    case strong, emphasis, strike, highlight
    case code, math, comment
    case wikilink(target: String)
    case embed(target: String, param: String?)
    case link(url: String)
    case image(url: String)
    case url(String)
    case tag(String)
    case footnoteRef(String)
    case inlineFootnote
    case escape
    case blockId
    case html(String)
    case lineBreak
}

struct InlineToken {
    var kind: InlineKind
    var range: NSRange
    var content: NSRange
    var markers: [NSRange]
}

private let BS: unichar = 92, BT: unichar = 96, LB: unichar = 91, RB: unichar = 93
private let LP: unichar = 40, RP: unichar = 41, BANG: unichar = 33, CARET: unichar = 94
private let HASH: unichar = 35, DOLLAR: unichar = 36, PCT: unichar = 37, STAR: unichar = 42
private let UND: unichar = 95, TILDE: unichar = 126, EQ: unichar = 61, LT: unichar = 60, GT: unichar = 62
private let PIPE: unichar = 124, SLASH: unichar = 47, SP: unichar = 32, TAB: unichar = 9

@inline(__always) private func isSpace(_ c: unichar) -> Bool { c == SP || c == TAB || c == 10 || c == 13 || c == 0xA0 }
@inline(__always) private func isASCIIPunct(_ c: unichar) -> Bool {
    (c >= 33 && c <= 47) || (c >= 58 && c <= 64) || (c >= 91 && c <= 96) || (c >= 123 && c <= 126)
}
private let punctSet = CharacterSet.punctuationCharacters.union(.symbols)
@inline(__always) private func isPunct(_ c: unichar) -> Bool {
    if c < 128 { return isASCIIPunct(c) }
    guard let s = Unicode.Scalar(c) else { return false }
    return punctSet.contains(s)
}
@inline(__always) private func isAlnum(_ c: unichar) -> Bool {
    (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122)
}

/// Parses the inline elements of a single line range.
final class InlineParser {
    private let ns: NSString
    private let base: Int
    private var u: [unichar]
    private let n: Int
    private var prot: [Bool]
    private var escaped: [Bool]
    private var tokens: [InlineToken] = []
    private let tableCell: Bool

    init(_ ns: NSString, range: NSRange, tableCell: Bool = false) {
        self.ns = ns
        self.base = range.location
        self.n = range.length
        self.u = [unichar](repeating: 0, count: range.length)
        if range.length > 0 { ns.getCharacters(&u, range: range) }
        self.prot = [Bool](repeating: false, count: range.length)
        self.escaped = [Bool](repeating: false, count: range.length)
        self.tableCell = tableCell
    }

    static func parse(_ ns: NSString, range: NSRange, tableCell: Bool = false) -> [InlineToken] {
        guard range.length > 0 else { return [] }
        let p = InlineParser(ns, range: range, tableCell: tableCell)
        return p.run()
    }

    private func r(_ s: Int, _ e: Int) -> NSRange { NSRange(location: base + s, length: e - s) }
    private func str(_ s: Int, _ e: Int) -> String { ns.substring(with: r(s, e)) }
    private func protect(_ s: Int, _ e: Int) { for k in s..<min(e, n) { prot[k] = true } }
    private func free(_ s: Int, _ e: Int) -> Bool {
        for k in s..<min(e, n) where prot[k] { return false }
        return true
    }

    private func run() -> [InlineToken] {
        markEscapes()
        scanCodeSpans()
        scanComments()
        scanMath()
        scanWikiLinks()
        scanLinks()
        scanAutolinks()
        scanURLs()
        scanHTML()
        scanTags()
        scanBlockId()
        emitEscapes()
        scanEmphasis()
        tokens.sort { $0.range.location < $1.range.location }
        return tokens
    }

    private func markEscapes() {
        var i = 0
        while i < n - 1 {
            if u[i] == BS && isASCIIPunct(u[i + 1]) {
                escaped[i + 1] = true
                i += 2
                continue
            }
            i += 1
        }
    }

    private func emitEscapes() {
        for i in 1..<max(1, n) where escaped[i] && !prot[i] && !prot[i - 1] {
            // keep "\|" inside wiki links in tables etc. untouched (they are protected)
            tokens.append(InlineToken(kind: .escape, range: r(i - 1, i + 1), content: r(i, i + 1), markers: [r(i - 1, i)]))
            prot[i - 1] = true
            prot[i] = true
        }
    }

    private func scanCodeSpans() {
        var i = 0
        while i < n {
            if u[i] == BT && !escaped[i] {
                var j = i
                while j < n && u[j] == BT { j += 1 }
                let len = j - i
                var k = j
                var found = -1
                while k < n {
                    if u[k] == BT {
                        var m = k
                        while m < n && u[m] == BT { m += 1 }
                        if m - k == len { found = k; break }
                        k = m
                    } else { k += 1 }
                }
                if found >= 0 {
                    tokens.append(InlineToken(kind: .code, range: r(i, found + len), content: r(j, found),
                                              markers: [r(i, j), r(found, found + len)]))
                    protect(i, found + len)
                    i = found + len
                    continue
                }
                i = j
                continue
            }
            i += 1
        }
    }

    private func scanComments() {
        var i = 0
        while i < n - 1 {
            if u[i] == PCT && u[i + 1] == PCT && !prot[i] {
                var k = i + 2
                var found = -1
                while k < n - 1 {
                    if u[k] == PCT && u[k + 1] == PCT && !prot[k] { found = k; break }
                    k += 1
                }
                if found < 0 { return }
                tokens.append(InlineToken(kind: .comment, range: r(i, found + 2), content: r(i + 2, found),
                                          markers: [r(i, i + 2), r(found, found + 2)]))
                protect(i, found + 2)
                i = found + 2
                continue
            }
            i += 1
        }
    }

    private func scanMath() {
        var i = 0
        while i < n {
            if u[i] == DOLLAR && !prot[i] && !escaped[i] {
                if i + 1 < n && u[i + 1] == DOLLAR {
                    // inline $$...$$
                    var k = i + 2
                    var found = -1
                    while k < n - 1 {
                        if u[k] == DOLLAR && u[k + 1] == DOLLAR { found = k; break }
                        k += 1
                    }
                    if found > i + 2 {
                        tokens.append(InlineToken(kind: .math, range: r(i, found + 2), content: r(i + 2, found),
                                                  markers: [r(i, i + 2), r(found, found + 2)]))
                        protect(i, found + 2)
                        i = found + 2
                        continue
                    }
                    i += 2
                    continue
                }
                guard i + 1 < n, !isSpace(u[i + 1]) else { i += 1; continue }
                var k = i + 1
                var found = -1
                while k < n {
                    if u[k] == DOLLAR && !escaped[k] && !prot[k] {
                        if !isSpace(u[k - 1]) && !(k + 1 < n && u[k + 1] >= 48 && u[k + 1] <= 57) { found = k }
                        break
                    }
                    k += 1
                }
                if found > i + 1 {
                    tokens.append(InlineToken(kind: .math, range: r(i, found + 1), content: r(i + 1, found),
                                              markers: [r(i, i + 1), r(found, found + 1)]))
                    protect(i, found + 1)
                    i = found + 1
                    continue
                }
            }
            i += 1
        }
    }

    private func scanWikiLinks() {
        var i = 0
        while i < n - 1 {
            if u[i] == LB && u[i + 1] == LB && !prot[i] && !escaped[i] {
                var k = i + 2
                var found = -1
                while k < n - 1 {
                    if u[k] == RB && u[k + 1] == RB { found = k; break }
                    if u[k] == LB && u[k + 1] == LB { break }
                    k += 1
                }
                guard found > i + 2 else { i += 2; continue }
                let isEmbed = i > 0 && u[i - 1] == BANG && !prot[i - 1] && !escaped[i - 1]
                let start = isEmbed ? i - 1 : i
                // split alias on the first "|" (also "\|" which is required inside tables)
                var bar = -1
                var barLen = 1
                var m = i + 2
                while m < found {
                    if u[m] == PIPE {
                        bar = m
                        if m > 0 && u[m - 1] == BS { bar = m - 1; barLen = 2 }
                        break
                    }
                    m += 1
                }
                let targetEnd = bar >= 0 ? bar : found
                let target = str(i + 2, targetEnd).trimmingCharacters(in: .whitespaces)
                if isEmbed {
                    let param = bar >= 0 ? str(bar + barLen, found) : nil
                    tokens.append(InlineToken(kind: .embed(target: target, param: param), range: r(start, found + 2),
                                              content: r(i + 2, targetEnd), markers: [r(start, i + 2), r(targetEnd, found + 2)]))
                } else if bar >= 0 {
                    tokens.append(InlineToken(kind: .wikilink(target: target), range: r(start, found + 2),
                                              content: r(bar + barLen, found), markers: [r(start, bar + barLen), r(found, found + 2)]))
                } else {
                    tokens.append(InlineToken(kind: .wikilink(target: target), range: r(start, found + 2),
                                              content: r(i + 2, found), markers: [r(start, i + 2), r(found, found + 2)]))
                }
                protect(start, found + 2)
                i = found + 2
                continue
            }
            i += 1
        }
    }

    private func scanLinks() {
        var i = 0
        while i < n {
            guard u[i] == LB, !prot[i], !escaped[i] else { i += 1; continue }
            // footnote reference [^id]
            if i + 1 < n && u[i + 1] == CARET {
                var k = i + 2
                while k < n && u[k] != RB && !isSpace(u[k]) { k += 1 }
                if k < n && u[k] == RB && k > i + 2 && !(k + 1 < n && u[k + 1] == 58) {
                    tokens.append(InlineToken(kind: .footnoteRef(str(i + 2, k)), range: r(i, k + 1), content: r(i + 2, k),
                                              markers: [r(i, i + 2), r(k, k + 1)]))
                    protect(i, k + 1)
                    i = k + 1
                    continue
                }
            }
            // find matching ]
            var depth = 0
            var k = i
            var close = -1
            while k < n {
                if prot[k] && k != i { k += 1; continue }
                if u[k] == LB && !escaped[k] { depth += 1 }
                if u[k] == RB && !escaped[k] { depth -= 1; if depth == 0 { close = k; break } }
                k += 1
            }
            guard close > 0, close + 1 < n, u[close + 1] == LP else { i += 1; continue }
            // find matching )
            var pd = 0
            var m = close + 1
            var end = -1
            var inAngle = false
            while m < n {
                let c = u[m]
                if c == LT && m == close + 2 { inAngle = true }
                if inAngle {
                    if c == GT { inAngle = false }
                } else if c == LP && !escaped[m] { pd += 1 }
                else if c == RP && !escaped[m] { pd -= 1; if pd == 0 { end = m; break } }
                m += 1
            }
            guard end > 0 else { i += 1; continue }
            let isImage = i > 0 && u[i - 1] == BANG && !prot[i - 1] && !escaped[i - 1]
            let start = isImage ? i - 1 : i
            var url = str(close + 2, end).trimmingCharacters(in: .whitespaces)
            if url.hasPrefix("<"), let gt = url.firstIndex(of: ">") { url = String(url[url.index(after: url.startIndex)..<gt]) }
            else if let sp = url.firstIndex(of: " ") { url = String(url[..<sp]) }
            let kind: InlineKind = isImage ? .image(url: url) : .link(url: url)
            tokens.append(InlineToken(kind: kind, range: r(start, end + 1), content: r(i + 1, close),
                                      markers: [r(start, i + 1), r(close, end + 1)]))
            protect(close, end + 1)
            protect(start, i + 1)
            if isImage { protect(start, end + 1) }
            i = end + 1
        }
        // inline footnote ^[text]
        i = 0
        while i < n - 1 {
            if u[i] == CARET && u[i + 1] == LB && !prot[i] {
                var k = i + 2
                var depth = 1
                while k < n { if u[k] == LB { depth += 1 }; if u[k] == RB { depth -= 1; if depth == 0 { break } }; k += 1 }
                if k < n {
                    tokens.append(InlineToken(kind: .inlineFootnote, range: r(i, k + 1), content: r(i + 2, k),
                                              markers: [r(i, i + 2), r(k, k + 1)]))
                    protect(i, k + 1)
                    i = k + 1
                    continue
                }
            }
            i += 1
        }
    }

    private func scanAutolinks() {
        var i = 0
        while i < n {
            if u[i] == LT && !prot[i] {
                var k = i + 1
                while k < n && u[k] != GT && !isSpace(u[k]) && u[k] != LT { k += 1 }
                if k < n && u[k] == GT {
                    let s = str(i + 1, k)
                    if s.contains("://") || s.hasPrefix("mailto:") || (s.contains("@") && s.contains(".")) {
                        let url = s.contains("@") && !s.contains(":") ? "mailto:" + s : s
                        tokens.append(InlineToken(kind: .url(url), range: r(i, k + 1), content: r(i + 1, k),
                                                  markers: [r(i, i + 1), r(k, k + 1)]))
                        protect(i, k + 1)
                        i = k + 1
                        continue
                    }
                }
            }
            i += 1
        }
    }

    private static let schemes: [[unichar]] = ["https://", "http://", "obsidian://", "file://"].map { Array($0.utf16) }

    private func scanURLs() {
        var i = 0
        while i < n {
            if !prot[i] && (u[i] == 104 || u[i] == 111 || u[i] == 102) && (i == 0 || isSpace(u[i - 1]) || u[i - 1] == LP || u[i - 1] == 42 || u[i - 1] == UND) {
                var matched = 0
                for s in InlineParser.schemes where i + s.count <= n {
                    var ok = true
                    for (k, c) in s.enumerated() where u[i + k] != c { ok = false; break }
                    if ok { matched = s.count; break }
                }
                if matched > 0 {
                    var k = i + matched
                    var parens = 0
                    while k < n && !isSpace(u[k]) && u[k] != LT && !prot[k] {
                        if u[k] == LP { parens += 1 }
                        if u[k] == RP { if parens == 0 { break }; parens -= 1 }
                        k += 1
                    }
                    // trim trailing punctuation
                    while k > i + matched {
                        let c = u[k - 1]
                        if c == 46 || c == 44 || c == 59 || c == 58 || c == 33 || c == 63 || c == 39 || c == 34 || c == 42 || c == UND { k -= 1 } else { break }
                    }
                    if k > i + matched {
                        tokens.append(InlineToken(kind: .url(str(i, k)), range: r(i, k), content: r(i, k), markers: []))
                        protect(i, k)
                        i = k
                        continue
                    }
                }
            }
            i += 1
        }
    }

    private static let htmlTags: Set<String> = ["u", "b", "i", "s", "strong", "em", "mark", "sub", "sup", "kbd", "del", "ins", "span", "small", "big", "font", "a", "br", "cite", "code"]

    private func scanHTML() {
        var stack: [(name: String, start: Int, end: Int)] = []
        var i = 0
        while i < n {
            guard u[i] == LT, !prot[i], !escaped[i] else { i += 1; continue }
            var k = i + 1
            var closing = false
            if k < n && u[k] == SLASH { closing = true; k += 1 }
            let nameStart = k
            while k < n && isAlnum(u[k]) { k += 1 }
            guard k > nameStart else { i += 1; continue }
            let name = str(nameStart, k).lowercased()
            guard InlineParser.htmlTags.contains(name) else { i += 1; continue }
            while k < n && u[k] != GT { k += 1 }
            guard k < n else { i += 1; continue }
            let tagEnd = k + 1
            if name == "br" {
                tokens.append(InlineToken(kind: .lineBreak, range: r(i, tagEnd), content: r(i, i), markers: [r(i, tagEnd)]))
                protect(i, tagEnd)
            } else if !closing {
                stack.append((name, i, tagEnd))
            } else if let idx = stack.lastIndex(where: { $0.name == name }) {
                let open = stack[idx]
                stack.removeSubrange(idx...)
                tokens.append(InlineToken(kind: .html(name), range: r(open.start, tagEnd), content: r(open.end, i),
                                          markers: [r(open.start, open.end), r(i, tagEnd)]))
                protect(open.start, open.end)
                protect(i, tagEnd)
            }
            i = tagEnd
        }
    }

    private func isTagChar(_ c: unichar) -> Bool {
        if isAlnum(c) || c == UND || c == 45 || c == SLASH { return true }
        if c < 128 { return false }
        if isSpace(c) { return false }
        guard let s = Unicode.Scalar(c) else { return true } // surrogate halves (emoji) count as tag chars
        if CharacterSet.punctuationCharacters.contains(s) { return false }
        return true
    }

    private func scanTags() {
        var i = 0
        while i < n {
            if u[i] == HASH && !prot[i] && !escaped[i] && (i == 0 || isSpace(u[i - 1]) || u[i - 1] == LP || u[i - 1] == 44) {
                var k = i + 1
                var nonDigit = false
                while k < n && isTagChar(u[k]) {
                    if !(u[k] >= 48 && u[k] <= 57) { nonDigit = true }
                    k += 1
                }
                if k > i + 1 && nonDigit {
                    tokens.append(InlineToken(kind: .tag(str(i + 1, k)), range: r(i, k), content: r(i, k), markers: []))
                    protect(i, k)
                    i = k
                    continue
                }
            }
            i += 1
        }
    }

    private func scanBlockId() {
        var e = n
        while e > 0 && isSpace(u[e - 1]) { e -= 1 }
        var k = e
        while k > 0 && (isAlnum(u[k - 1]) || u[k - 1] == 45) { k -= 1 }
        guard k < e, k > 0, u[k - 1] == CARET, !prot[k - 1] else { return }
        let caret = k - 1
        guard caret == 0 || isSpace(u[caret - 1]) else { return }
        tokens.append(InlineToken(kind: .blockId, range: r(caret, e), content: r(caret, e), markers: []))
        protect(caret, e)
    }

    // MARK: Emphasis (CommonMark-style delimiter runs)

    private struct Delim {
        var ch: unichar
        var pos: Int
        var len: Int
        let orig: Int
        let canOpen: Bool
        let canClose: Bool
        var active = true
    }

    private func scanEmphasis() {
        var delims: [Delim] = []
        var i = 0
        while i < n {
            let c = u[i]
            guard (c == STAR || c == UND || c == TILDE || c == EQ), !prot[i], !escaped[i] else { i += 1; continue }
            var j = i
            while j < n && u[j] == c && !prot[j] && !escaped[j] { j += 1 }
            let len = j - i
            if (c == TILDE || c == EQ) && len != 2 { i = j; continue }
            let prev: unichar = i > 0 ? u[i - 1] : SP
            let next: unichar = j < n ? u[j] : SP
            let left = !isSpace(next) && (!isPunct(next) || isSpace(prev) || isPunct(prev))
            let right = !isSpace(prev) && (!isPunct(prev) || isSpace(next) || isPunct(next))
            var canOpen = left, canClose = right
            if c == UND {
                canOpen = left && (!right || isPunct(prev))
                canClose = right && (!left || isPunct(next))
            }
            if canOpen || canClose {
                delims.append(Delim(ch: c, pos: i, len: len, orig: len, canOpen: canOpen, canClose: canClose))
            }
            i = j
        }
        guard delims.count > 1 else { return }

        var ci = 0
        while ci < delims.count {
            guard delims[ci].canClose, delims[ci].active, delims[ci].len > 0 else { ci += 1; continue }
            var oi = ci - 1
            var matched = false
            while oi >= 0 {
                let o = delims[oi]
                let cl = delims[ci]
                if o.active && o.len > 0 && o.canOpen && o.ch == cl.ch {
                    let oddRule = (o.canClose || cl.canOpen) && (o.orig + cl.orig) % 3 == 0 && !(o.orig % 3 == 0 && cl.orig % 3 == 0)
                    if !(oddRule && (o.ch == STAR || o.ch == UND)) { matched = true; break }
                }
                oi -= 1
            }
            if !matched { ci += 1; continue }
            var o = delims[oi]
            var cl = delims[ci]
            let use: Int
            let kind: InlineKind
            switch cl.ch {
            case TILDE: use = 2; kind = .strike
            case EQ: use = 2; kind = .highlight
            default:
                use = (o.len >= 2 && cl.len >= 2) ? 2 : 1
                kind = use == 2 ? .strong : .emphasis
            }
            let openStart = o.pos + o.len - use
            let closeStart = cl.pos
            tokens.append(InlineToken(kind: kind, range: r(openStart, closeStart + use), content: r(openStart + use, closeStart),
                                      markers: [r(openStart, openStart + use), r(closeStart, closeStart + use)]))
            o.len -= use
            cl.pos += use
            cl.len -= use
            delims[oi] = o
            delims[ci] = cl
            if oi + 1 < ci { for k in (oi + 1)..<ci { delims[k].active = false } }
            if cl.len == 0 { ci += 1 }
        }
    }
}
