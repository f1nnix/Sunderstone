import AppKit

extension NSAttributedString.Key {
    static let mdInlineCode = NSAttributedString.Key("safire.inlineCode")
    static let mdTag = NSAttributedString.Key("safire.tag")
    static let mdKbd = NSAttributedString.Key("safire.kbd")
    static let mdHighlight = NSAttributedString.Key("safire.highlight")
}

enum PropertiesDisplay: String, CaseIterable, Identifiable {
    case visible, hidden, source
    var id: String { rawValue }
}

/// Applies text attributes to blocks and produces their render data (conceals, widgets, links).
final class MarkdownStyler {
    var theme: EditorTheme
    var resolveWiki: (String) -> Bool = { _ in true }
    var propertiesDisplay: PropertiesDisplay = .visible

    private var psCache: [String: NSParagraphStyle] = [:]

    init(theme: EditorTheme) {
        self.theme = theme
    }

    func invalidateCaches() { psCache.removeAll() }

    // MARK: Paragraph styles

    func paragraphStyle(first: CGFloat = 0, head: CGFloat = 0, tail: CGFloat = 0, before: CGFloat = 0,
                        spacing: CGFloat? = nil, align: NSTextAlignment = .natural, tab: CGFloat? = nil) -> NSParagraphStyle {
        let sp = spacing ?? theme.lineSpacing
        let key = "\(first)|\(head)|\(tail)|\(before)|\(sp)|\(align.rawValue)|\(tab ?? -1)"
        if let p = psCache[key] { return p }
        let p = NSMutableParagraphStyle()
        p.firstLineHeadIndent = first
        p.headIndent = head
        p.tailIndent = tail
        p.paragraphSpacingBefore = before
        p.lineSpacing = sp
        p.alignment = align
        p.lineBreakMode = .byWordWrapping
        if let tab {
            p.tabStops = []
            p.defaultTabInterval = tab
        } else {
            p.defaultTabInterval = theme.indentWidth
        }
        psCache[key] = p
        return p
    }

    var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: theme.textFont, .foregroundColor: Palette.text, .paragraphStyle: paragraphStyle()]
    }

    // MARK: Block styling

    func style(_ b: MDBlock, in s: NSTextStorage, ns: NSString) {
        b.conceals.removeAll()
        b.widgets.removeAll()
        b.links.removeAll()
        b.heading = nil
        s.setAttributes(baseAttributes, range: b.range)

        switch b.kind {
        case .blank:
            break
        case .paragraph:
            for l in b.lines {
                if let e = l.embed {
                    styleEmbedLine(l, embed: e, block: b, s: s)
                } else {
                    styleInline(l.content, s: s, ns: ns, block: b)
                }
            }
        case .heading(let level):
            styleHeading(b.lines[0], level: level, block: b, s: s, ns: ns)
        case .setextHeading(let level):
            styleSetext(b, level: level, s: s, ns: ns)
        case .horizontalRule:
            let l = b.lines[0]
            s.addAttribute(.foregroundColor, value: Palette.faint, range: l.range)
            b.conceals.append(Conceal(range: l.range, action: .hide, reveal: l.range))
            b.widgets.append(Widget(kind: .horizontalRule, range: l.range, reveal: l.range))
        case .code(let lang):
            styleCode(b, lang: lang, s: s)
        case .math:
            styleMath(b, s: s)
        case .comment:
            s.addAttribute(.foregroundColor, value: Palette.comment, range: b.range)
            for l in b.lines {
                l.readingHidden = true
                if l.range.length > 0 { b.conceals.append(Conceal(range: l.range, action: .hide, reveal: nil, readingOnly: true)) }
            }
        case .quote:
            styleQuote(b, s: s, ns: ns)
        case .callout:
            styleCallout(b, s: s, ns: ns)
        case .list:
            styleList(b.lines, block: b, s: s, ns: ns, baseIndent: 0)
        case .table:
            styleTable(b, s: s, ns: ns)
        case .frontmatter:
            styleFrontmatter(b, s: s, ns: ns)
        case .footnote:
            styleFootnote(b, s: s, ns: ns)
        }

        normalizeConceals(b)
        b.styled = true
    }

    private func normalizeConceals(_ b: MDBlock) {
        b.conceals.sort { $0.range.location < $1.range.location }
        var out: [Conceal] = []
        var lastEnd = -1
        for c in b.conceals where c.range.length > 0 {
            if c.range.location >= lastEnd {
                out.append(c)
                lastEnd = c.range.max
            }
        }
        b.conceals = out
    }

    // MARK: Headings

    private func styleHeading(_ l: MDLine, level: Int, block b: MDBlock, s: NSTextStorage, ns: NSString) {
        let font = theme.headingFont(level)
        let before = l.range.location == 0 ? 0 : (theme.fontSize * (level <= 2 ? 0.9 : 0.6)).rounded()
        s.addAttributes([.font: font, .paragraphStyle: paragraphStyle(before: before)], range: l.fullRange)
        if let m = l.headingMarker {
            s.addAttribute(.foregroundColor, value: Palette.faint, range: m)
            b.conceals.append(Conceal(range: m, action: .hide, reveal: l.range))
        }
        styleInline(l.content, s: s, ns: ns, block: b, baseFont: font)
        let text = ns.substring(with: l.content).trimmingCharacters(in: .whitespaces)
        b.heading = HeadingInfo(level: level, text: stripTrailingHashes(text), lineRange: l.fullRange)
    }

    private func stripTrailingHashes(_ t: String) -> String {
        var s = t
        while s.hasSuffix("#") { s.removeLast() }
        return s.trimmingCharacters(in: .whitespaces)
    }

    private func styleSetext(_ b: MDBlock, level: Int, s: NSTextStorage, ns: NSString) {
        let font = theme.headingFont(level)
        var texts: [String] = []
        for l in b.lines.dropLast() {
            s.addAttributes([.font: font, .paragraphStyle: paragraphStyle(before: l.range.location == 0 ? 0 : theme.fontSize * 0.8)], range: l.fullRange)
            styleInline(l.content, s: s, ns: ns, block: b, baseFont: font)
            texts.append(ns.substring(with: l.content).trimmingCharacters(in: .whitespaces))
        }
        let u = b.lines.last!
        s.addAttribute(.foregroundColor, value: Palette.faint, range: u.range)
        b.conceals.append(Conceal(range: u.range, action: .hide, reveal: b.range))
        u.concealedHeight = 0
        u.concealReveal = b.range
        b.heading = HeadingInfo(level: level, text: texts.joined(separator: " "), lineRange: b.range)
    }

    // MARK: Code & math

    private func styleCode(_ b: MDBlock, lang: String, s: NSTextStorage) {
        let mono = theme.monoFont
        let spaceW = NSAttributedString(string: " ", attributes: [.font: mono]).size().width
        let ps = paragraphStyle(first: theme.codePad, head: theme.codePad, tail: -theme.codePad, spacing: (theme.fontSize * 0.28).rounded(), tab: spaceW * CGFloat(theme.tabSize))
        s.addAttributes([.font: mono, .foregroundColor: Palette.codeText, .paragraphStyle: ps], range: b.range)
        for (k, l) in b.lines.enumerated() where l.isFence {
            s.addAttribute(.foregroundColor, value: Palette.faint, range: l.range)
            b.conceals.append(Conceal(range: l.range, action: .hide, reveal: b.range))
            l.concealedHeight = k == 0 ? theme.codePad * 0.7 : theme.codePad * 0.7
            l.concealReveal = b.range
        }
        let contentLines = b.lines.filter { !$0.isFence }
        if let f = contentLines.first, let last = contentLines.last {
            let r = NSRange(location: f.range.location, length: last.range.max - f.range.location)
            CodeHighlighter.highlight(s, range: r, language: lang)
        }
        if let first = b.lines.first {
            first.padTop = 0
            b.widgets.append(Widget(kind: .codeHeader(language: lang, block: b.range), range: first.range, reveal: nil))
        }
        if b.lines.count == 1 { b.lines[0].padBottom = 4 }
    }

    private func styleMath(_ b: MDBlock, s: NSTextStorage) {
        let base = theme.textFont
        let mathFont = (NSFont(name: "Times New Roman", size: theme.fontSize * 1.1) ?? base).adding(.italic)
        s.addAttributes([.font: mathFont, .foregroundColor: Palette.math,
                         .paragraphStyle: paragraphStyle(first: theme.codePad, head: theme.codePad, tail: -theme.codePad, align: .center)], range: b.range)
        let ns = s.string as NSString
        var tex = ""
        var contentLines: [MDLine] = []
        if b.lines.count == 1 {
            let l = b.lines[0]
            let t = ns.substring(with: l.range) as NSString
            let open = t.range(of: "$$"), close = t.range(of: "$$", options: .backwards)
            if open.location != NSNotFound, close.location != NSNotFound, close.location > open.location {
                tex = t.substring(with: NSRange(location: open.max, length: close.location - open.max))
            }
            contentLines = [l]
        } else {
            for l in b.lines where l.isFence {
                s.addAttribute(.foregroundColor, value: Palette.faint, range: l.range)
                let t = ns.substring(with: l.range).trimmingCharacters(in: .whitespaces)
                if t == "$$" {
                    b.conceals.append(Conceal(range: l.range, action: .hide, reveal: b.range))
                    l.concealedHeight = 4
                    l.concealReveal = b.range
                }
            }
            contentLines = b.lines.filter { !$0.isFence }
            tex = contentLines.map { ns.substring(with: $0.range) }.joined(separator: " ")
        }
        guard let first = contentLines.first, !tex.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let rendered = MathRenderer.render(tex, font: NSFont.systemFont(ofSize: theme.fontSize * 1.15), color: Palette.text)
        let w = ceil(rendered.size().width)
        if first.range.length > 0 {
            b.conceals.append(Conceal(range: first.range, action: .space(w), reveal: b.range))
            b.widgets.append(Widget(kind: .math(rendered), range: first.range, reveal: b.range))
        }
        first.padTop = theme.fontSize * 0.4
        first.padBottom = theme.fontSize * 0.4
        for l in contentLines.dropFirst() {
            l.concealedHeight = 0
            l.concealReveal = b.range
            if l.range.length > 0 { b.conceals.append(Conceal(range: l.range, action: .hide, reveal: b.range)) }
        }
    }

    // MARK: Embeds

    private func styleEmbedLine(_ l: MDLine, embed e: EmbedInfo, block b: MDBlock, s: NSTextStorage) {
        s.addAttribute(.foregroundColor, value: Palette.link, range: e.range)
        b.conceals.append(Conceal(range: e.range, action: .hide, reveal: l.range))
        b.widgets.append(Widget(kind: .embed(e), range: l.range, reveal: nil))
        if e.isWiki { b.links.append(ActiveLink(range: e.range, target: .wiki(e.target))) }
    }

    // MARK: Quotes & callouts

    private func styleQuote(_ b: MDBlock, s: NSTextStorage, ns: NSString) {
        var inCode = false
        for (k, l) in b.lines.enumerated() {
            if let ni = nestedIndex(b, line: k) {
                let x = CGFloat(Swift.max(1, b.nested[ni].info.depth - 1)) * theme.quoteIndent
                b.nested[ni].x = x
                styleNestedLine(l, k, b.nested[ni], block: b, s: s, ns: ns, left: x + theme.calloutPad, right: theme.calloutPad, outerCollapsed: nil)
                continue
            }
            let indent = CGFloat(l.quoteDepth) * theme.quoteIndent
            s.addAttribute(.paragraphStyle, value: paragraphStyle(first: theme.quoteBarGap, head: indent), range: l.fullRange)
            if l.quotePrefix.length > 0 {
                s.addAttribute(.foregroundColor, value: Palette.faint, range: l.quotePrefix)
                b.conceals.append(Conceal(range: l.quotePrefix, action: .space(Swift.max(1, indent - theme.quoteBarGap)), reveal: l.range))
            }
            if l.isFence { inCode.toggle(); s.addAttribute(.foregroundColor, value: Palette.faint, range: l.content); continue }
            if inCode {
                s.addAttributes([.font: theme.monoFont, .foregroundColor: Palette.codeText], range: l.content)
                continue
            }
            styleQuoteContentLine(l, block: b, s: s, ns: ns, indent: indent)
        }
    }

    private func styleQuoteContentLine(_ l: MDLine, block b: MDBlock, s: NSTextStorage, ns: NSString, indent: CGFloat) {
        if let e = l.embed {
            styleEmbedLine(l, embed: e, block: b, s: s)
            return
        }
        if l.headingLevel > 0 {
            let font = theme.headingFont(l.headingLevel)
            s.addAttribute(.font, value: font, range: l.range)
            if let m = l.headingMarker {
                s.addAttribute(.foregroundColor, value: Palette.faint, range: m)
                b.conceals.append(Conceal(range: m, action: .hide, reveal: l.range))
            }
            styleInline(l.content, s: s, ns: ns, block: b, baseFont: font)
        } else if l.list != nil {
            styleList([l], block: b, s: s, ns: ns, baseIndent: indent, firstIndent: theme.quoteBarGap)
        } else {
            styleInline(l.content, s: s, ns: ns, block: b)
        }
    }

    private func nestedIndex(_ b: MDBlock, line k: Int) -> Int? {
        b.nested.firstIndex { k >= $0.first && k <= $0.last }
    }

    /// Hides a callout body line (used for folded callouts).
    private func collapse(_ l: MDLine, reveal: NSRange, block b: MDBlock) {
        l.concealedHeight = 0
        l.concealReveal = reveal
        let start = l.quotePrefix.length > 0 ? l.quotePrefix.max : l.range.location
        if l.range.max > start {
            b.conceals.append(Conceal(range: NSRange(location: start, length: l.range.max - start), action: .hide, reveal: reveal))
        }
    }

    private func styleCalloutHeader(_ l: MDLine, _ c: CalloutInfo, block b: MDBlock, s: NSTextStorage, ns: NSString) {
        let info = CalloutStyle.info(for: c.type)
        let titleFont = theme.textFont.adding(.bold)
        s.addAttributes([.font: titleFont, .foregroundColor: info.color], range: l.content)
        s.addAttribute(.foregroundColor, value: Palette.faint, range: c.markerRange)
        var title: String?
        var width = theme.fontSize * 1.6
        if c.titleRange.length == 0 {
            let t = c.type.prefix(1).uppercased() + c.type.dropFirst()
            title = t
            width += NSAttributedString(string: t, attributes: [.font: titleFont]).size().width
        }
        b.conceals.append(Conceal(range: c.markerRange, action: .space(width), reveal: l.range))
        b.widgets.append(Widget(kind: .calloutHeader(type: c.type, title: title), range: c.markerRange, reveal: l.range))
        if c.titleRange.length > 0 {
            styleInline(c.titleRange, s: s, ns: ns, block: b, baseFont: titleFont)
        }
    }

    private func styleNestedLine(_ l: MDLine, _ k: Int, _ n: NestedCallout, block b: MDBlock, s: NSTextStorage, ns: NSString,
                                 left: CGFloat, right: CGFloat, outerCollapsed: NSRange?) {
        s.addAttribute(.paragraphStyle, value: paragraphStyle(first: left, head: left, tail: -right), range: l.fullRange)
        if l.quotePrefix.length > 0 {
            s.addAttribute(.foregroundColor, value: Palette.faint, range: l.quotePrefix)
            b.conceals.append(Conceal(range: l.quotePrefix, action: .hide, reveal: l.range))
        }
        let nestedRange = NSRange(location: b.lines[n.first].fullRange.location, length: b.lines[n.last].fullRange.max - b.lines[n.first].fullRange.location)
        if k == n.first { l.padTop = 6 }
        if k == n.last { l.padBottom = 6 }
        if let outer = outerCollapsed {
            collapse(l, reveal: outer, block: b)
        } else if n.info.fold == 45 && k != n.first {
            collapse(l, reveal: nestedRange, block: b)
        }
        if k == n.first {
            styleCalloutHeader(l, n.info, block: b, s: s, ns: ns)
            return
        }
        if l.concealedHeight == 0 { return }
        styleQuoteContentLine(l, block: b, s: s, ns: ns, indent: left)
    }

    private func styleCallout(_ b: MDBlock, s: NSTextStorage, ns: NSString) {
        guard let c = b.callout else { return styleQuote(b, s: s, ns: ns) }
        let pad = theme.calloutPad
        let collapsed = c.fold == 45 // "-"
        var inCode = false
        for (k, l) in b.lines.enumerated() {
            if k > 0, let ni = nestedIndex(b, line: k) {
                b.nested[ni].x = pad
                styleNestedLine(l, k, b.nested[ni], block: b, s: s, ns: ns, left: pad * 2, right: pad * 2, outerCollapsed: collapsed ? b.range : nil)
                continue
            }
            let nested = CGFloat(Swift.max(0, l.quoteDepth - c.depth)) * theme.quoteIndent
            s.addAttribute(.paragraphStyle, value: paragraphStyle(first: pad, head: pad + nested, tail: -pad), range: l.fullRange)
            if l.quotePrefix.length > 0 {
                s.addAttribute(.foregroundColor, value: Palette.faint, range: l.quotePrefix)
                let action: ConcealAction = nested > 0 ? .space(nested) : .hide
                b.conceals.append(Conceal(range: l.quotePrefix, action: action, reveal: l.range))
            }
            if k == 0 {
                l.padTop = 8
                styleCalloutHeader(l, c, block: b, s: s, ns: ns)
                continue
            }
            if collapsed { collapse(l, reveal: b.range, block: b) }
            if l.isFence { inCode.toggle(); s.addAttribute(.foregroundColor, value: Palette.faint, range: l.content); continue }
            if inCode {
                s.addAttributes([.font: theme.monoFont, .foregroundColor: Palette.codeText], range: l.content)
                continue
            }
            if !collapsed { styleQuoteContentLine(l, block: b, s: s, ns: ns, indent: pad + nested) }
        }
        if let last = b.lines.last { last.padBottom += 8 }
    }

    // MARK: Lists

    func styleList(_ lines: [MDLine], block b: MDBlock, s: NSTextStorage, ns: NSString, baseIndent: CGFloat, firstIndent: CGFloat = 0) {
        var lastTextIndent: CGFloat = baseIndent
        let font = theme.textFont
        for l in lines {
            if let li = l.list {
                let levelIndent = baseIndent + CGFloat(li.level) * theme.indentWidth
                let markerSpan = NSRange(location: li.markerRange.location, length: li.contentStart - li.markerRange.location)
                var markerWidth: CGFloat
                if li.task != nil {
                    markerWidth = theme.checkboxWidth
                    b.conceals.append(Conceal(range: markerSpan, action: .space(markerWidth), reveal: markerSpan, strict: true))
                    b.widgets.append(Widget(kind: .checkbox(state: li.task!), range: markerSpan, reveal: markerSpan, strict: true))
                    s.addAttribute(.foregroundColor, value: Palette.faint, range: markerSpan)
                    if let st = li.task, st != 32 {
                        let content = NSRange(location: li.contentStart, length: l.range.max - li.contentStart)
                        if content.length > 0 {
                            s.addAttribute(.foregroundColor, value: Palette.muted, range: content)
                            if st == 120 || st == 88 || st == 45 {
                                s.addAttributes([.strikethroughStyle: NSUnderlineStyle.single.rawValue, .strikethroughColor: Palette.faint], range: content)
                            }
                        }
                    }
                } else if li.ordered {
                    let str = ns.substring(with: markerSpan)
                    markerWidth = Swift.max(theme.bulletWidth, NSAttributedString(string: str, attributes: [.font: font]).size().width)
                    s.addAttribute(.foregroundColor, value: Palette.muted, range: li.markerRange)
                    // pad the marker area so wrapped lines align with the text
                    let natural = NSAttributedString(string: str, attributes: [.font: font]).size().width
                    if markerWidth > natural, markerSpan.length > 0 {
                        let lastSpace = NSRange(location: markerSpan.max - 1, length: 1)
                        if ns.character(at: lastSpace.location) == 32 {
                            let spaceW = NSAttributedString(string: " ", attributes: [.font: font]).size().width
                            b.conceals.append(Conceal(range: lastSpace, action: .space(spaceW + markerWidth - natural), reveal: nil))
                        }
                    }
                } else {
                    markerWidth = theme.bulletWidth
                    b.conceals.append(Conceal(range: markerSpan, action: .space(markerWidth), reveal: markerSpan, strict: true))
                    b.widgets.append(Widget(kind: .bullet(level: li.level), range: markerSpan, reveal: markerSpan, strict: true))
                    s.addAttribute(.foregroundColor, value: Palette.faint, range: markerSpan)
                }
                if li.indentRange.length > 0 {
                    let w = CGFloat(li.level) * theme.indentWidth
                    b.conceals.append(Conceal(range: li.indentRange, action: w > 0 ? .space(w) : .hide, reveal: nil))
                }
                let head = levelIndent + markerWidth
                lastTextIndent = head
                s.addAttribute(.paragraphStyle, value: paragraphStyle(first: firstIndent, head: head), range: l.fullRange)
                if l.headingLevel == 0 {
                    styleInline(NSRange(location: li.contentStart, length: l.range.max - li.contentStart), s: s, ns: ns, block: b)
                }
            } else {
                // continuation line: align with the previous item's text
                var p = l.content.location
                while p < l.range.max, ns.character(at: p) == 32 || ns.character(at: p) == 9 { p += 1 }
                let ws = NSRange(location: l.content.location, length: p - l.content.location)
                if ws.length > 0 {
                    b.conceals.append(Conceal(range: ws, action: .space(Swift.max(1, lastTextIndent - baseIndent)), reveal: nil))
                }
                s.addAttribute(.paragraphStyle, value: paragraphStyle(first: firstIndent, head: lastTextIndent), range: l.fullRange)
                styleInline(NSRange(location: p, length: l.range.max - p), s: s, ns: ns, block: b)
            }
        }
    }

    // MARK: Tables

    private func styleTable(_ b: MDBlock, s: NSTextStorage, ns: NSString) {
        guard var t = b.table else { return }
        let pad = theme.tablePad
        let bold = theme.textFont.adding(.bold)
        let rowPad = (theme.fontSize * 0.35).rounded()
        // style rows and parse cells
        var cellMarkers: [Int: [NSRange]] = [:] // cell location -> hidden marker ranges
        for row in t.rows {
            let l = b.lines[row.lineIndex]
            s.addAttribute(.paragraphStyle, value: paragraphStyle(spacing: 0), range: l.fullRange)
            if row.kind == .delimiter {
                s.addAttribute(.foregroundColor, value: Palette.faint, range: l.range)
                b.conceals.append(Conceal(range: l.range, action: .hide, reveal: l.range))
                l.concealedHeight = 0
                l.concealReveal = l.range
                continue
            }
            l.padTop = rowPad
            l.padBottom = rowPad
            let font = row.kind == .header ? bold : theme.textFont
            s.addAttribute(.font, value: font, range: l.range)
            for p in row.pipes { s.addAttribute(.foregroundColor, value: Palette.faint, range: NSRange(location: p, length: 1)) }
            for c in row.cells {
                let before = b.conceals.count
                styleInline(c, s: s, ns: ns, block: b, baseFont: font, tableCell: true)
                cellMarkers[c.location] = b.conceals[before...].filter { $0.action == .hide }.map { $0.range }
            }
        }
        // measure columns: content width (without padding spaces and hidden markup)
        let cols = t.rows.map { $0.cells.count }.max() ?? 0
        var widths = [CGFloat](repeating: theme.fontSize * 2, count: cols)
        struct CellMetrics { var lead: CGFloat; var content: CGFloat; var trail: CGFloat }
        var metrics: [Int: CellMetrics] = [:]
        func width(_ r: NSRange) -> CGFloat { r.length > 0 ? s.attributedSubstring(from: r).size().width : 0 }
        for row in t.rows where row.kind != .delimiter {
            for (k, c) in row.cells.enumerated() {
                var a = c.location, e = c.max
                while a < e, ns.character(at: a) == 32 || ns.character(at: a) == 9 { a += 1 }
                while e > a, ns.character(at: e - 1) == 32 || ns.character(at: e - 1) == 9 { e -= 1 }
                let content = NSRange(location: a, length: e - a)
                var w = width(content)
                for m in cellMarkers[c.location] ?? [] where m.length > 0 { w -= width(m) }
                let m = CellMetrics(lead: width(NSRange(location: c.location, length: a - c.location)), content: Swift.max(0, w),
                                    trail: width(NSRange(location: e, length: c.max - e)))
                metrics[c.location] = m
                widths[k] = Swift.max(widths[k], m.content)
            }
        }
        t.columnWidths = widths
        // pipe widths
        for row in t.rows where row.kind != .delimiter {
            let l = b.lines[row.lineIndex]
            let trimmedStart = firstNonSpace(ns, l.range)
            let leading = row.pipes.first == trimmedStart
            func align(_ k: Int) -> NSTextAlignment { k < t.alignments.count ? t.alignments[k] : .left }
            func offset(_ k: Int) -> CGFloat {
                guard k < row.cells.count, let m = metrics[row.cells[k].location] else { return 0 }
                let free = widths[k] - m.content
                switch align(k) {
                case .center: return (free / 2).rounded()
                case .right: return free
                default: return 0
                }
            }
            func beforePad(_ k: Int) -> CGFloat {
                guard k < row.cells.count, let m = metrics[row.cells[k].location] else { return 0 }
                return offset(k) - m.lead
            }
            func afterPad(_ k: Int) -> CGFloat {
                guard k < row.cells.count, let m = metrics[row.cells[k].location] else { return 0 }
                return widths[k] - m.content - offset(k) - m.trail
            }
            var pipeIndex = 0
            if leading {
                let p = row.pipes[0]
                b.conceals.append(Conceal(range: NSRange(location: p, length: 1), action: .space(Swift.max(1, pad + beforePad(0))), reveal: nil))
                pipeIndex = 1
            } else {
                s.addAttribute(.paragraphStyle, value: paragraphStyle(first: Swift.max(0, pad + beforePad(0)), spacing: 0), range: l.fullRange)
            }
            var cellIndex = 0
            while pipeIndex < row.pipes.count {
                let p = row.pipes[pipeIndex]
                let isTrailing = pipeIndex == row.pipes.count - 1 && p == lastNonSpace(ns, l.range)
                let w: CGFloat = isTrailing ? afterPad(cellIndex) + pad : afterPad(cellIndex) + 2 * pad + beforePad(cellIndex + 1)
                b.conceals.append(Conceal(range: NSRange(location: p, length: 1), action: .space(Swift.max(1, w)), reveal: nil))
                pipeIndex += 1
                cellIndex += 1
            }
        }
        b.table = t
    }

    private func firstNonSpace(_ ns: NSString, _ r: NSRange) -> Int {
        var i = r.location
        while i < r.max, ns.character(at: i) == 32 || ns.character(at: i) == 9 { i += 1 }
        return i
    }

    private func lastNonSpace(_ ns: NSString, _ r: NSRange) -> Int {
        var i = r.max - 1
        while i > r.location, ns.character(at: i) == 32 || ns.character(at: i) == 9 { i -= 1 }
        return i
    }

    // MARK: Frontmatter (Properties)

    private func styleFrontmatter(_ b: MDBlock, s: NSTextStorage, ns: NSString) {
        let small = theme.smallFont(0.9)
        let mono = theme.monoFont
        if propertiesDisplay == .source {
            s.addAttributes([.font: mono, .foregroundColor: Palette.muted], range: b.range)
            return
        }
        let pad = theme.calloutPad
        let keyW = theme.propertyKeyWidth
        s.addAttributes([.font: small, .paragraphStyle: paragraphStyle(first: pad, head: pad + keyW, tail: -pad, spacing: 4)], range: b.range)
        for (k, l) in b.lines.enumerated() {
            if l.isFence {
                s.addAttribute(.foregroundColor, value: Palette.faint, range: l.range)
                b.conceals.append(Conceal(range: l.range, action: .hide, reveal: b.range))
                l.concealReveal = b.range
                if propertiesDisplay == .hidden {
                    l.concealedHeight = 0
                } else if k == 0 {
                    l.concealedHeight = theme.fontSize * 2.1
                    b.widgets.append(Widget(kind: .propertiesHeader, range: l.range, reveal: b.range))
                } else {
                    l.concealedHeight = 8
                }
                continue
            }
            if propertiesDisplay == .hidden {
                l.concealedHeight = 0
                l.concealReveal = b.range
                b.conceals.append(Conceal(range: l.range, action: .hide, reveal: b.range))
                continue
            }
            let str = ns.substring(with: l.range)
            let trimmed = str.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- ") || trimmed == "-" {
                // list value under a key
                let dash = (str as NSString).range(of: "-")
                let valueStart = l.range.location + dash.location + Swift.min(2, trimmed.count)
                let lead = NSRange(location: l.range.location, length: Swift.max(0, valueStart - l.range.location))
                s.addAttribute(.foregroundColor, value: Palette.faint, range: lead)
                b.conceals.append(Conceal(range: lead, action: .space(keyW), reveal: b.range))
                styleInline(NSRange(location: valueStart, length: l.range.max - valueStart), s: s, ns: ns, block: b, baseFont: small)
                continue
            }
            let colon = (str as NSString).range(of: ":")
            if colon.location != NSNotFound {
                let keyRange = NSRange(location: l.range.location, length: colon.location)
                var valueStart = l.range.location + colon.location + 1
                while valueStart < l.range.max && ns.character(at: valueStart) == 32 { valueStart += 1 }
                let keyWidth = NSAttributedString(string: ns.substring(with: keyRange), attributes: [.font: small]).size().width
                s.addAttribute(.foregroundColor, value: Palette.muted, range: keyRange)
                let sep = NSRange(location: keyRange.max, length: valueStart - keyRange.max)
                s.addAttribute(.foregroundColor, value: Palette.faint, range: sep)
                b.conceals.append(Conceal(range: sep, action: .space(Swift.max(8, keyW - keyWidth)), reveal: b.range))
                if valueStart < l.range.max {
                    styleInline(NSRange(location: valueStart, length: l.range.max - valueStart), s: s, ns: ns, block: b, baseFont: small)
                }
            }
        }
    }

    private func styleFootnote(_ b: MDBlock, s: NSTextStorage, ns: NSString) {
        guard let first = b.lines.first else { return }
        let str = ns.substring(with: first.range) as NSString
        let close = str.range(of: "]:")
        let small = theme.smallFont(0.92)
        s.addAttribute(.font, value: small, range: b.range)
        if close.location != NSNotFound {
            let marker = NSRange(location: first.range.location, length: close.max)
            s.addAttribute(.foregroundColor, value: Palette.link, range: marker)
            styleInline(NSRange(location: marker.max, length: first.range.max - marker.max), s: s, ns: ns, block: b, baseFont: small)
        }
        for l in b.lines.dropFirst() { styleInline(l.range, s: s, ns: ns, block: b, baseFont: small) }
    }

    // MARK: Inline

    private func addTraits(_ traits: NSFontDescriptor.SymbolicTraits, _ r: NSRange, _ s: NSTextStorage) {
        s.enumerateAttribute(.font, in: r, options: []) { v, rr, _ in
            guard let f = v as? NSFont else { return }
            s.addAttribute(.font, value: f.adding(traits), range: rr)
        }
    }

    private func isExternal(_ url: String) -> Bool {
        if let u = URL(string: url), let scheme = u.scheme, !scheme.isEmpty, scheme.count > 1 { return true }
        return url.hasPrefix("www.")
    }

    func styleInline(_ range: NSRange, s: NSTextStorage, ns: NSString, block b: MDBlock, baseFont: NSFont? = nil, tableCell: Bool = false) {
        guard range.length > 0 else { return }
        let font = baseFont ?? theme.textFont
        let tokens = InlineParser.parse(ns, range: range, tableCell: tableCell)
        for t in tokens {
            switch t.kind {
            case .strong:
                addTraits(.bold, t.range, s)
            case .emphasis:
                addTraits(.italic, t.range, s)
            case .strike:
                s.addAttributes([.strikethroughStyle: NSUnderlineStyle.single.rawValue], range: t.content)
            case .highlight:
                var color = Palette.highlight
                if t.content.length >= 2 {
                    let first = ns.substring(with: NSRange(location: t.content.location, length: 2))
                    if let c = Palette.highlightColors[first] {
                        color = c
                        let emoji = NSRange(location: t.content.location, length: 2)
                        b.conceals.append(Conceal(range: emoji, action: .hide, reveal: t.range))
                    }
                }
                s.addAttribute(.mdHighlight, value: color, range: t.content)
            case .code:
                let mono = theme.monoFont.withSize((font.pointSize * 0.88).rounded())
                s.addAttributes([.font: mono, .foregroundColor: Palette.inlineCodeText], range: t.range)
                s.addAttribute(.mdInlineCode, value: true, range: t.content)
            case .math:
                let f = (NSFont(name: "Times New Roman", size: font.pointSize * 1.08) ?? font).adding(.italic)
                s.addAttributes([.font: f, .foregroundColor: Palette.math], range: t.content)
                s.addAttribute(.foregroundColor, value: Palette.faint, range: t.markers[0])
                s.addAttribute(.foregroundColor, value: Palette.faint, range: t.markers[1])
                let rendered = MathRenderer.render(ns.substring(with: t.content), font: font, color: Palette.text)
                b.conceals.append(Conceal(range: t.range, action: .space(ceil(rendered.size().width) + 2), reveal: t.range))
                b.widgets.append(Widget(kind: .math(rendered), range: t.range, reveal: t.range))
                continue
            case .comment:
                s.addAttribute(.foregroundColor, value: Palette.comment, range: t.range)
                b.conceals.append(Conceal(range: t.range, action: .hide, reveal: nil, readingOnly: true))
                continue
            case .wikilink(let target):
                let resolved = target.hasPrefix("#") || resolveWiki(target)
                s.addAttribute(.foregroundColor, value: resolved ? Palette.link : Palette.unresolvedLink, range: t.content)
                b.links.append(ActiveLink(range: t.range, target: .wiki(target)))
            case .embed(let target, _):
                s.addAttribute(.foregroundColor, value: Palette.link, range: t.content)
                b.links.append(ActiveLink(range: t.range, target: .wiki(target)))
            case .link(let url):
                s.addAttribute(.foregroundColor, value: Palette.link, range: t.content)
                if isExternal(url) {
                    s.addAttributes([.underlineStyle: NSUnderlineStyle.single.rawValue, .underlineColor: Palette.link.withAlphaComponent(0.35)], range: t.content)
                    b.links.append(ActiveLink(range: t.range, target: .url(url)))
                } else {
                    var target = url.removingPercentEncoding ?? url
                    if target.lowercased().hasSuffix(".md") { target = String(target.dropLast(3)) }
                    b.links.append(ActiveLink(range: t.range, target: .wiki(target)))
                }
            case .image:
                s.addAttribute(.foregroundColor, value: Palette.link, range: t.content)
            case .url(let url):
                s.addAttributes([.foregroundColor: Palette.link, .underlineStyle: NSUnderlineStyle.single.rawValue,
                                 .underlineColor: Palette.link.withAlphaComponent(0.35)], range: t.content)
                b.links.append(ActiveLink(range: t.range, target: .url(url)))
            case .tag(let name):
                s.addAttributes([.foregroundColor: Palette.tagText, .mdTag: true], range: t.range)
                s.addAttribute(.kern, value: 6, range: NSRange(location: t.range.max - 1, length: 1))
                b.links.append(ActiveLink(range: t.range, target: .tag(name)))
            case .footnoteRef(let id):
                let small = font.withSize((font.pointSize * 0.72).rounded())
                s.addAttributes([.font: small, .baselineOffset: font.pointSize * 0.36, .foregroundColor: Palette.link], range: t.range)
                b.links.append(ActiveLink(range: t.range, target: .footnote(id)))
            case .inlineFootnote:
                s.addAttribute(.foregroundColor, value: Palette.muted, range: t.range)
            case .escape:
                break
            case .blockId:
                s.addAttributes([.foregroundColor: Palette.faint, .font: font.withSize((font.pointSize * 0.85).rounded())], range: t.range)
                b.conceals.append(Conceal(range: t.range, action: .hide, reveal: nil, readingOnly: true))
            case .html(let name):
                styleHTML(name, t.content, s: s, font: font)
            case .lineBreak:
                break
            }
            for m in t.markers where m.length > 0 {
                s.addAttribute(.foregroundColor, value: Palette.faint, range: m)
                b.conceals.append(Conceal(range: m, action: .hide, reveal: t.range))
            }
        }
    }

    private func styleHTML(_ name: String, _ r: NSRange, s: NSTextStorage, font: NSFont) {
        guard r.length > 0 else { return }
        switch name {
        case "u", "ins": s.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: r)
        case "b", "strong": addTraits(.bold, r, s)
        case "i", "em", "cite": addTraits(.italic, r, s)
        case "s", "del": s.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: r)
        case "mark": s.addAttribute(.mdHighlight, value: Palette.highlight, range: r)
        case "sub": s.addAttributes([.font: font.withSize(font.pointSize * 0.75), .baselineOffset: -font.pointSize * 0.2], range: r)
        case "sup": s.addAttributes([.font: font.withSize(font.pointSize * 0.75), .baselineOffset: font.pointSize * 0.35], range: r)
        case "kbd", "code":
            s.addAttributes([.font: theme.monoFont.withSize(font.pointSize * 0.85), .mdInlineCode: true], range: r)
        case "small": s.addAttribute(.font, value: font.withSize(font.pointSize * 0.85), range: r)
        case "big": s.addAttribute(.font, value: font.withSize(font.pointSize * 1.2), range: r)
        default: break
        }
    }
}
