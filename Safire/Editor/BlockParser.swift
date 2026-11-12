import AppKit

private let cSpace: unichar = 32
private let cTab: unichar = 9
private let cNL: unichar = 10
private let cCR: unichar = 13
private let cHash: unichar = 35      // #
private let cGT: unichar = 62        // >
private let cDash: unichar = 45      // -
private let cStar: unichar = 42      // *
private let cPlus: unichar = 43      // +
private let cUnder: unichar = 95     // _
private let cBacktick: unichar = 96  // `
private let cTilde: unichar = 126    // ~
private let cPipe: unichar = 124     // |
private let cColon: unichar = 58     // :
private let cLBracket: unichar = 91  // [
private let cRBracket: unichar = 93  // ]
private let cBang: unichar = 33      // !
private let cDollar: unichar = 36    // $
private let cPercent: unichar = 37   // %
private let cCaret: unichar = 94     // ^
private let cEquals: unichar = 61    // =
private let cDot: unichar = 46       // .
private let cRParen: unichar = 41    // )
private let cLParen: unichar = 40    // (
private let cBackslash: unichar = 92 // \

@inline(__always) private func isWS(_ c: unichar) -> Bool { c == cSpace || c == cTab }
@inline(__always) private func isDigit(_ c: unichar) -> Bool { c >= 48 && c <= 57 }

struct FenceInfo {
    var char: unichar
    var count: Int
    var lang: String
}

/// Line-oriented block parser for Obsidian-flavoured Markdown.
/// Produces a contiguous list of blocks covering every line of the document.
final class BlockParser {
    let buf: [unichar]
    let ns: NSString
    let tabSize: Int
    private(set) var lines: [MDLine] = []

    init(_ ns: NSString, tabSize: Int = 4) {
        self.ns = ns
        self.tabSize = tabSize
        let len = ns.length
        var b = [unichar](repeating: 0, count: len)
        if len > 0 { ns.getCharacters(&b, range: NSRange(location: 0, length: len)) }
        self.buf = b
        splitLines()
    }

    private func splitLines() {
        let n = buf.count
        var start = 0
        var i = 0
        while i < n {
            let c = buf[i]
            if c == cNL || c == cCR || c == 0x2028 || c == 0x2029 {
                var end = i + 1
                if c == cCR && i + 1 < n && buf[i + 1] == cNL { end = i + 2 }
                lines.append(MDLine(range: NSRange(location: start, length: i - start),
                                    fullRange: NSRange(location: start, length: end - start)))
                start = end
                i = end
                continue
            }
            i += 1
        }
        // last line (possibly empty)
        lines.append(MDLine(range: NSRange(location: start, length: n - start),
                            fullRange: NSRange(location: start, length: n - start)))
        for l in lines { scanQuotePrefix(l) }
    }

    // MARK: - Small helpers

    func text(_ r: NSRange) -> String { ns.substring(with: r) }

    private func scanQuotePrefix(_ l: MDLine) {
        let end = l.range.max
        var p = l.range.location
        var depth = 0
        var prefixEnd = p
        while true {
            var q = p
            var sp = 0
            while q < end && buf[q] == cSpace && sp < 3 { q += 1; sp += 1 }
            if q < end && buf[q] == cGT {
                depth += 1
                q += 1
                if q < end && isWS(buf[q]) { q += 1 }
                p = q
                prefixEnd = q
            } else { break }
        }
        l.quoteDepth = depth
        l.quotePrefix = NSRange(location: l.range.location, length: prefixEnd - l.range.location)
        l.content = NSRange(location: prefixEnd, length: end - prefixEnd)
    }

    func isBlank(_ r: NSRange) -> Bool {
        var i = r.location
        while i < r.max { if !isWS(buf[i]) { return false }; i += 1 }
        return true
    }

    func trimmedRange(_ r: NSRange) -> NSRange {
        var s = r.location, e = r.max
        while s < e && isWS(buf[s]) { s += 1 }
        while e > s && isWS(buf[e - 1]) { e -= 1 }
        return NSRange(location: s, length: e - s)
    }

    func equals(_ r: NSRange, _ str: String) -> Bool {
        let t = trimmedRange(r)
        let u = Array(str.utf16)
        guard t.length == u.count else { return false }
        for k in 0..<u.count where buf[t.location + k] != u[k] { return false }
        return true
    }

    func heading(_ r: NSRange) -> (Int, NSRange)? {
        var i = r.location
        var sp = 0
        while i < r.max && buf[i] == cSpace && sp < 3 { i += 1; sp += 1 }
        let hashStart = i
        var level = 0
        while i < r.max && buf[i] == cHash { level += 1; i += 1 }
        guard level >= 1 && level <= 6 else { return nil }
        if i < r.max && !isWS(buf[i]) { return nil }
        while i < r.max && isWS(buf[i]) { i += 1 }
        _ = hashStart
        return (level, NSRange(location: r.location, length: i - r.location))
    }

    func fenceOpen(_ r: NSRange) -> FenceInfo? {
        var i = r.location
        while i < r.max && isWS(buf[i]) { i += 1 }
        guard i < r.max else { return nil }
        let c = buf[i]
        guard c == cBacktick || c == cTilde else { return nil }
        var count = 0
        while i < r.max && buf[i] == c { count += 1; i += 1 }
        guard count >= 3 else { return nil }
        let info = NSRange(location: i, length: r.max - i)
        if c == cBacktick {
            var k = info.location
            while k < info.max { if buf[k] == cBacktick { return nil }; k += 1 }
        }
        let t = trimmedRange(info)
        var lang = t.length > 0 ? text(t) : ""
        if let sp = lang.firstIndex(where: { $0 == " " || $0 == "{" }) { lang = String(lang[..<sp]) }
        return FenceInfo(char: c, count: count, lang: lang.lowercased())
    }

    func fenceCloses(_ r: NSRange, _ f: FenceInfo) -> Bool {
        var i = r.location
        while i < r.max && isWS(buf[i]) { i += 1 }
        var count = 0
        while i < r.max && buf[i] == f.char { count += 1; i += 1 }
        guard count >= f.count else { return false }
        while i < r.max { if !isWS(buf[i]) { return false }; i += 1 }
        return true
    }

    func isHR(_ r: NSRange) -> Bool {
        var i = r.location
        var sp = 0
        while i < r.max && buf[i] == cSpace && sp < 3 { i += 1; sp += 1 }
        guard i < r.max else { return false }
        let c = buf[i]
        guard c == cDash || c == cStar || c == cUnder else { return false }
        var count = 0
        while i < r.max {
            if buf[i] == c { count += 1 } else if !isWS(buf[i]) { return false }
            i += 1
        }
        return count >= 3
    }

    /// Returns 1 for `===` and 2 for `---` underlines.
    func setextLevel(_ r: NSRange) -> Int? {
        var i = r.location
        var sp = 0
        while i < r.max && buf[i] == cSpace && sp < 3 { i += 1; sp += 1 }
        guard i < r.max else { return nil }
        let c = buf[i]
        guard c == cEquals || c == cDash else { return nil }
        var count = 0
        while i < r.max && buf[i] == c { count += 1; i += 1 }
        while i < r.max { if !isWS(buf[i]) { return nil }; i += 1 }
        if c == cEquals { return count >= 2 ? 1 : nil }
        return count >= 3 ? 2 : nil
    }

    func listItem(_ r: NSRange) -> ListInfo? {
        var i = r.location
        var cols = 0
        while i < r.max && isWS(buf[i]) {
            cols += buf[i] == cTab ? tabSize : 1
            i += 1
        }
        let indentRange = NSRange(location: r.location, length: i - r.location)
        guard i < r.max else { return nil }
        let c = buf[i]
        var markerRange: NSRange
        var ordered = false
        var number = 0
        var delim: unichar = 0
        if c == cDash || c == cStar || c == cPlus {
            markerRange = NSRange(location: i, length: 1)
            i += 1
        } else if isDigit(c) {
            let s = i
            while i < r.max && isDigit(buf[i]) && i - s < 9 { i += 1 }
            guard i < r.max, buf[i] == cDot || buf[i] == cRParen else { return nil }
            number = Int(text(NSRange(location: s, length: i - s))) ?? 1
            delim = buf[i]
            i += 1
            markerRange = NSRange(location: s, length: i - s)
            ordered = true
        } else { return nil }
        // a marker must be followed by whitespace or end of line
        if i < r.max && !isWS(buf[i]) { return nil }
        var contentStart = i
        if i < r.max {
            contentStart = i + 1
            while contentStart < r.max && isWS(buf[contentStart]) && contentStart - i < 4 { contentStart += 1 }
        }
        var task: unichar?
        var taskRange: NSRange?
        if contentStart + 3 <= r.max, buf[contentStart] == cLBracket, buf[contentStart + 2] == cRBracket {
            let after = contentStart + 3
            if after == r.max || isWS(buf[after]) {
                task = buf[contentStart + 1]
                taskRange = NSRange(location: contentStart, length: 3)
                contentStart = after < r.max ? after + 1 : after
            }
        }
        return ListInfo(indentRange: indentRange, indentColumns: cols, level: 0, markerRange: markerRange,
                        ordered: ordered, number: number, delimiter: delim, bullet: ordered ? 0 : c,
                        task: task, taskRange: taskRange, contentStart: contentStart)
    }

    /// Splits a table row into pipe positions (unescaped, outside code spans).
    func pipes(in r: NSRange) -> [Int] {
        var result: [Int] = []
        var i = r.location
        var inCode = 0
        while i < r.max {
            let c = buf[i]
            if c == cBackslash { i += 2; continue }
            if c == cBacktick {
                var run = 0
                while i < r.max && buf[i] == cBacktick { run += 1; i += 1 }
                if inCode == 0 { inCode = run } else if inCode == run { inCode = 0 }
                continue
            }
            if c == cPipe && inCode == 0 { result.append(i) }
            i += 1
        }
        return result
    }

    func delimiterAlignments(_ r: NSRange) -> [NSTextAlignment]? {
        let t = trimmedRange(r)
        guard t.length > 0 else { return nil }
        var hasPipe = false
        var cells: [NSRange] = []
        var s = t.location
        var i = t.location
        while i <= t.max {
            if i == t.max || buf[i] == cPipe {
                if i < t.max { hasPipe = true }
                cells.append(NSRange(location: s, length: i - s))
                s = i + 1
            }
            i += 1
        }
        guard hasPipe else { return nil }
        if let f = cells.first, trimmedRange(f).length == 0 { cells.removeFirst() }
        if let l = cells.last, trimmedRange(l).length == 0 { cells.removeLast() }
        guard !cells.isEmpty else { return nil }
        var aligns: [NSTextAlignment] = []
        for c in cells {
            let tc = trimmedRange(c)
            guard tc.length >= 1 else { return nil }
            var left = false, right = false, dashes = 0
            for k in tc.location..<tc.max {
                let ch = buf[k]
                if ch == cColon {
                    if k == tc.location { left = true } else if k == tc.max - 1 { right = true } else { return nil }
                } else if ch == cDash { dashes += 1 } else { return nil }
            }
            guard dashes >= 1 else { return nil }
            aligns.append(left && right ? .center : (right ? .right : (left ? .left : .natural)))
        }
        return aligns
    }

    func cellRanges(_ r: NSRange, pipes: [Int]) -> [NSRange] {
        var cells: [NSRange] = []
        var bounds = pipes
        let t = trimmedRange(r)
        let leading = !pipes.isEmpty && pipes.first! == t.location
        let trailing = !pipes.isEmpty && pipes.last! == t.max - 1
        if !leading { bounds.insert(r.location - 1, at: 0) }
        if !trailing { bounds.append(r.max) }
        for k in 0..<(bounds.count - 1) {
            let s = bounds[k] + 1
            let e = bounds[k + 1]
            cells.append(NSRange(location: s, length: Swift.max(0, e - s)))
        }
        return cells
    }

    func isTableStart(_ i: Int) -> [NSTextAlignment]? {
        guard i + 1 < lines.count else { return nil }
        let a = lines[i], b = lines[i + 1]
        guard a.quoteDepth == 0, b.quoteDepth == 0 else { return nil }
        guard !pipes(in: a.range).isEmpty else { return nil }
        guard let aligns = delimiterAlignments(b.range) else { return nil }
        let headerCells = cellRanges(a.range, pipes: pipes(in: a.range))
        guard headerCells.count == aligns.count else { return nil }
        return aligns
    }

    func isFootnoteDef(_ r: NSRange) -> Bool {
        guard r.length >= 5, buf[r.location] == cLBracket, buf[r.location + 1] == cCaret else { return false }
        var i = r.location + 2
        while i < r.max && buf[i] != cRBracket { if isWS(buf[i]) { return false }; i += 1 }
        return i + 1 < r.max && buf[i + 1] == cColon && i > r.location + 2
    }

    func isMathOpen(_ r: NSRange) -> Bool {
        let t = trimmedRange(r)
        return t.length >= 2 && buf[t.location] == cDollar && buf[t.location + 1] == cDollar
    }

    func isSingleLineMath(_ r: NSRange) -> Bool {
        let t = trimmedRange(r)
        return t.length >= 4 && buf[t.max - 1] == cDollar && buf[t.max - 2] == cDollar
    }

    func containsDoubleDollar(_ r: NSRange) -> Bool {
        var i = r.location
        while i + 1 < r.max { if buf[i] == cDollar && buf[i + 1] == cDollar { return true }; i += 1 }
        return false
    }

    func isCommentOpen(_ r: NSRange) -> Bool {
        let t = trimmedRange(r)
        guard t.length >= 2, buf[t.location] == cPercent, buf[t.location + 1] == cPercent else { return false }
        // closed on the same line → inline comment, not a block
        var i = t.location + 2
        while i + 1 < t.max { if buf[i] == cPercent && buf[i + 1] == cPercent { return false }; i += 1 }
        return true
    }

    func containsDoublePercent(_ r: NSRange) -> Bool {
        var i = r.location
        while i + 1 < r.max { if buf[i] == cPercent && buf[i + 1] == cPercent { return true }; i += 1 }
        return false
    }

    func callout(_ l: MDLine) -> CalloutInfo? {
        let r = l.content
        guard r.length >= 4, buf[r.location] == cLBracket, buf[r.location + 1] == cBang else { return nil }
        var i = r.location + 2
        let typeStart = i
        while i < r.max && buf[i] != cRBracket {
            if isWS(buf[i]) { return nil }
            i += 1
        }
        guard i < r.max, i > typeStart else { return nil }
        let type = text(NSRange(location: typeStart, length: i - typeStart))
        i += 1
        var fold: unichar?
        if i < r.max && (buf[i] == cPlus || buf[i] == cDash) { fold = buf[i]; i += 1 }
        let markerRange = NSRange(location: r.location, length: i - r.location)
        while i < r.max && isWS(buf[i]) { i += 1 }
        let titleRange = NSRange(location: i, length: r.max - i)
        return CalloutInfo(type: type.lowercased(), fold: fold, markerRange: markerRange, titleRange: titleRange, depth: l.quoteDepth)
    }

    func embedOnly(_ r: NSRange) -> EmbedInfo? {
        let t = trimmedRange(r)
        guard t.length >= 5, buf[t.location] == cBang, buf[t.location + 1] == cLBracket else { return nil }
        if buf[t.location + 2] == cLBracket {
            guard buf[t.max - 1] == cRBracket, buf[t.max - 2] == cRBracket else { return nil }
            let inner = NSRange(location: t.location + 3, length: t.length - 5)
            guard inner.length > 0 else { return nil }
            var k = inner.location
            while k + 1 < inner.max { if buf[k] == cRBracket && buf[k + 1] == cRBracket { return nil }; k += 1 }
            let s = text(inner)
            var target = s, param: String?
            if let bar = s.firstIndex(of: "|") {
                target = String(s[..<bar])
                param = String(s[s.index(after: bar)...])
            }
            return EmbedInfo(target: target.trimmingCharacters(in: .whitespaces), param: param, isWiki: true, range: t)
        }
        // ![alt](url)
        guard buf[t.max - 1] == cRParen else { return nil }
        var depth = 0
        var k = t.location + 1
        var closeBracket = -1
        while k < t.max {
            if buf[k] == cLBracket { depth += 1 }
            if buf[k] == cRBracket { depth -= 1; if depth == 0 { closeBracket = k; break } }
            k += 1
        }
        guard closeBracket > 0, closeBracket + 1 < t.max, buf[closeBracket + 1] == cLParen else { return nil }
        let alt = text(NSRange(location: t.location + 2, length: closeBracket - t.location - 2))
        var url = text(NSRange(location: closeBracket + 2, length: t.max - 1 - closeBracket - 2)).trimmingCharacters(in: .whitespaces)
        if url.hasPrefix("<") && url.hasSuffix(">") { url = String(url.dropFirst().dropLast()) }
        if let sp = url.firstIndex(of: " ") { url = String(url[..<sp]) }
        var param: String?
        if let bar = alt.lastIndex(of: "|") { param = String(alt[alt.index(after: bar)...]) }
        else if !alt.isEmpty, alt.allSatisfy({ $0.isNumber || $0 == "x" }) { param = alt }
        return EmbedInfo(target: url.removingPercentEncoding ?? url, param: param, isWiki: false, range: t)
    }

    // MARK: - Parse

    func parse() -> [MDBlock] {
        var blocks: [MDBlock] = []
        let n = lines.count
        var i = 0

        // Frontmatter: must start at the very first line.
        if n > 1, lines[0].quoteDepth == 0, equals(lines[0].range, "---"), lines[0].range.location == 0 {
            var j = 1
            while j < n && !(equals(lines[j].range, "---") || equals(lines[j].range, "...")) { j += 1 }
            if j < n {
                lines[0].isFence = true
                lines[j].isFence = true
                blocks.append(MDBlock(kind: .frontmatter, lines: Array(lines[0...j])))
                i = j + 1
            }
        }

        while i < n {
            let L = lines[i]
            if L.quoteDepth > 0 {
                var j = i
                while j + 1 < n && lines[j + 1].quoteDepth > 0 { j += 1 }
                let group = Array(lines[i...j])
                classifyQuoteLines(group)
                let b: MDBlock
                if let c = callout(L) {
                    b = MDBlock(kind: .callout, lines: group)
                    b.callout = c
                } else {
                    b = MDBlock(kind: .quote, lines: group)
                }
                // nested callouts (deeper quote levels starting with [!type])
                let base = b.callout?.depth ?? 1
                var k = b.callout != nil ? 1 : 0
                while k < group.count {
                    let l = group[k]
                    if l.quoteDepth > base, let c = callout(l) {
                        var e = k + 1
                        while e < group.count && group[e].quoteDepth >= l.quoteDepth { e += 1 }
                        l.callout = c
                        b.nested.append(NestedCallout(info: c, first: k, last: e - 1))
                        k = e
                        continue
                    }
                    k += 1
                }
                blocks.append(b)
                i = j + 1
                continue
            }

            if let fence = fenceOpen(L.range) {
                var j = i + 1
                var closed = false
                while j < n {
                    if fenceCloses(lines[j].range, fence) { closed = true; break }
                    j += 1
                }
                let endIdx = closed ? j : n - 1
                L.isFence = true
                if closed { lines[j].isFence = true }
                let b = MDBlock(kind: .code(fence.lang), lines: Array(lines[i...endIdx]))
                b.codeClosed = closed
                blocks.append(b)
                i = endIdx + 1
                continue
            }

            if isMathOpen(L.range) {
                var endIdx = i
                if !isSingleLineMath(L.range) {
                    var j = i + 1
                    while j < n && !containsDoubleDollar(lines[j].range) { j += 1 }
                    endIdx = Swift.min(j, n - 1)
                }
                L.isFence = true
                if endIdx != i { lines[endIdx].isFence = true }
                blocks.append(MDBlock(kind: .math, lines: Array(lines[i...endIdx])))
                i = endIdx + 1
                continue
            }

            if isCommentOpen(L.range) {
                var j = i + 1
                while j < n && !containsDoublePercent(lines[j].range) { j += 1 }
                let endIdx = Swift.min(j, n - 1)
                blocks.append(MDBlock(kind: .comment, lines: Array(lines[i...endIdx])))
                i = endIdx + 1
                continue
            }

            if let (level, marker) = heading(L.range) {
                L.headingLevel = level
                L.headingMarker = marker
                L.content = NSRange(location: marker.max, length: L.range.max - marker.max)
                blocks.append(MDBlock(kind: .heading(level), lines: [L]))
                i += 1
                continue
            }

            if isHR(L.range) {
                blocks.append(MDBlock(kind: .horizontalRule, lines: [L]))
                i += 1
                continue
            }

            if let aligns = isTableStart(i) {
                var j = i + 2
                while j < n && lines[j].quoteDepth == 0 && !isBlank(lines[j].range) && !pipes(in: lines[j].range).isEmpty { j += 1 }
                let group = Array(lines[i..<j])
                var rows: [TableRow] = []
                for (k, l) in group.enumerated() {
                    let p = pipes(in: l.range)
                    let kind: TableRowKind = k == 0 ? .header : (k == 1 ? .delimiter : .body)
                    rows.append(TableRow(lineIndex: k, kind: kind, pipes: p, cells: cellRanges(l.range, pipes: p)))
                }
                let b = MDBlock(kind: .table, lines: group)
                b.table = TableInfo(alignments: aligns, rows: rows)
                blocks.append(b)
                i = j
                continue
            }

            if listItem(L.range) != nil {
                var j = i
                var stack: [Int] = []
                while j < n {
                    let l = lines[j]
                    if j > i {
                        if l.quoteDepth > 0 || isBlank(l.range) || fenceOpen(l.range) != nil || heading(l.range) != nil { break }
                        if isHR(l.range) && listItem(l.range) == nil { break }
                    }
                    if var li = listItem(l.range) {
                        while let top = stack.last, top >= li.indentColumns { stack.removeLast() }
                        li.level = stack.count
                        stack.append(li.indentColumns)
                        l.list = li
                        l.content = NSRange(location: li.contentStart, length: l.range.max - li.contentStart)
                    }
                    j += 1
                }
                blocks.append(MDBlock(kind: .list, lines: Array(lines[i..<j])))
                i = j
                continue
            }

            if isFootnoteDef(L.range) {
                var j = i + 1
                while j < n && !isBlank(lines[j].range) && lines[j].range.length > 0 && isWS(buf[lines[j].range.location]) { j += 1 }
                blocks.append(MDBlock(kind: .footnote, lines: Array(lines[i..<j])))
                i = j
                continue
            }

            if isBlank(L.range) {
                var j = i
                while j + 1 < n && lines[j + 1].quoteDepth == 0 && isBlank(lines[j + 1].range) { j += 1 }
                blocks.append(MDBlock(kind: .blank, lines: Array(lines[i...j])))
                i = j + 1
                continue
            }

            // Paragraph
            var j = i
            var setext = 0
            while j + 1 < n {
                let nx = lines[j + 1]
                if nx.quoteDepth > 0 || isBlank(nx.range) { break }
                if let lvl = setextLevel(nx.range) { setext = lvl; break }
                if fenceOpen(nx.range) != nil || heading(nx.range) != nil || isHR(nx.range) || listItem(nx.range) != nil
                    || isMathOpen(nx.range) || isCommentOpen(nx.range) || isFootnoteDef(nx.range) || isTableStart(j + 1) != nil {
                    break
                }
                if embedOnly(nx.range) != nil || embedOnly(lines[j].range) != nil { break }
                j += 1
            }
            if setext > 0 {
                let group = Array(lines[i...(j + 1)])
                for l in group.dropLast() { l.headingLevel = setext }
                lines[j + 1].isFence = true
                blocks.append(MDBlock(kind: .setextHeading(setext), lines: group))
                i = j + 2
                continue
            }
            let group = Array(lines[i...j])
            if group.count == 1, let e = embedOnly(L.range) { L.embed = e }
            blocks.append(MDBlock(kind: .paragraph, lines: group))
            i = j + 1
        }
        return blocks
    }

    private func classifyQuoteLines(_ group: [MDLine]) {
        var fence: FenceInfo?
        var stack: [Int] = []
        for l in group {
            if let f = fence {
                if fenceCloses(l.content, f) { l.isFence = true; fence = nil }
                continue
            }
            if let f = fenceOpen(l.content) { fence = f; l.isFence = true; continue }
            if let (level, marker) = heading(l.content) {
                l.headingLevel = level
                l.headingMarker = marker
                l.content = NSRange(location: marker.max, length: l.range.max - marker.max)
                continue
            }
            if var li = listItem(l.content) {
                while let top = stack.last, top >= li.indentColumns { stack.removeLast() }
                li.level = stack.count
                stack.append(li.indentColumns)
                l.list = li
                l.content = NSRange(location: li.contentStart, length: l.range.max - li.contentStart)
                continue
            }
            if let e = embedOnly(l.content) { l.embed = e }
        }
    }
}
