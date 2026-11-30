// Live Preview: the attributes of every line, from the parsed document and
// the selection (docs/spec-editor.md §2). A port of the Rust layout pass
// (src/editor/layout.rs) to text attributes: marks are hidden with
// `.konijnHidden`, replaced text uses `.konijnReplace`, and line geometry and
// decorations travel in `.konijnLine` / `.konijnBlock` for the layout manager.

public import KonijnPlatform
public import KonijnCore
public import KonijnMarkdown
import KonijnHighlight

/// Everything that decides how the text looks, besides the text itself.
public struct StyleInput {
    public var text: NSString
    public var doc: Document
    /// The selection (nil in Reading view: nothing is revealed).
    public var selection: Range<Int>?
    public var style: EditorStyle
    public var dark: Bool
    public var resolver: (any LinkResolver)?
    /// Header offsets of callouts whose fold state was flipped by a click.
    public var folded: Set<Int>
    public var today: LocalDate
    /// Natural sizes of embedded images (nil: not loaded yet).
    public var imageSize: (URL) -> CGSize?
    /// The text column's width.
    public var width: CGFloat
    /// `![[…]]` lines known to point nowhere (an inspector pane's missing
    /// embeds), by the text between the brackets: shown as not found.
    public var missingEmbeds: Set<String> = []
    /// What folded items and the focused block hide.
    public var outline = OutlineView()
    /// Marks hang in the margin (a note's editor; spec-editor.md §2.5):
    /// list markers, numbers and checkboxes, quote bars and a heading's
    /// `#`s sit left of the text's edge, which list items, quotes and
    /// headings share with paragraphs.
    public var hangs = false

    public init(text: NSString, doc: Document, selection: Range<Int>?, style: EditorStyle, dark: Bool,
                resolver: (any LinkResolver)?, folded: Set<Int>, today: LocalDate, width: CGFloat,
                imageSize: @escaping (URL) -> CGSize? = { _ in nil }) {
        self.text = text
        self.doc = doc
        self.selection = selection
        self.style = style
        self.dark = dark
        self.resolver = resolver
        self.folded = folded
        self.today = today
        self.width = width
        self.imageSize = imageSize
    }

    public var reading: Bool { selection == nil }
}

private let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "svg", "tiff", "heic"]

@MainActor
public struct Styler {
    public let input: StyleInput
    private let st: EditorStyle
    private var text: NSString { input.text }
    private var doc: Document { input.doc }

    /// Per-pass caches (UTF-16 units, block hashes, link resolution).
    let cache: StylerCache

    public init(_ input: StyleInput) {
        self.input = input
        self.st = input.style
        self.cache = StylerCache(input.text, blocks: input.doc.blocks.count)
    }

    // MARK: - Touching

    /// The selection touches `r` (inclusive ends: a caret right before or
    /// after an element reveals it).
    func touches(_ r: Range<Int>) -> Bool {
        guard let s = input.selection else { return false }
        return s.lowerBound <= r.upperBound && s.upperBound >= r.lowerBound
    }

    /// A list prefix reveals only when the selection starts or ends strictly
    /// inside it.
    func inPrefix(_ r: Range<Int>) -> Bool {
        guard let s = input.selection else { return false }
        return (r.lowerBound <= s.lowerBound && s.lowerBound < r.upperBound) || (r.lowerBound <= s.upperBound && s.upperBound < r.upperBound)
    }

    func block(_ l: Line) -> Block? { l.block.map { doc.blocks[$0] } }

    func blockRevealed(_ b: Block) -> Bool { touches(b.range) }

    func slice(_ r: Range<Int>) -> String { text.substring(with: NSRange(location: r.lowerBound, length: r.count)) }

    /// The line's range with its newline.
    func fullRange(_ li: Int) -> NSRange {
        let r = doc.lines[li].range
        let end = min(r.upperBound + 1, text.length)
        return NSRange(location: r.lowerBound, length: end - r.lowerBound)
    }

    // MARK: - Line keys

    /// What a line's attributes depend on, independent of its position, so
    /// unchanged lines can be skipped after an edit.
    public func key(_ li: Int) -> Int {
        var h = Hasher()
        let l = doc.lines[li]
        let base = l.range.lowerBound
        h.combine(cache.hash(l.range))
        h.combine(li + 1 < doc.lines.count)
        combineKind(l.kind, base, &h)
        h.combine(l.indentLevel)
        h.combine(l.quote?.depth)
        h.combine(l.list?.level)
        h.combine(l.list?.task?.state)
        let lineTouched = touches(l.range)
        h.combine(lineTouched)
        h.combine(blankHeight(li))
        if let list = l.list { h.combine(inPrefix(list.prefix)) }
        for i in l.inlines {
            h.combine(i.range.lowerBound - base)
            h.combine(i.range.count)
            h.combine(lineTouched && touches(i.range))
            h.combine(i.kind)
            if case let .wikiLink(target, _, _) = i.kind { h.combine(noteExists(target)) }
            if case let .link(url) = i.kind, !url.contains("://") { h.combine(noteExists(url)) }
        }
        if let bi = l.block {
            let b = doc.blocks[bi]
            h.combine(b.kind)
            h.combine(li - b.lines.lowerBound)
            h.combine(b.lines.upperBound - li)
            h.combine(blockRevealed(b))
            switch b.kind {
            case .table, .code, .frontmatter, .callout:
                // Column widths, code highlighting state, property rows and
                // folding depend on the whole block.
                h.combine(cache.blockHash(bi, b.range))
                h.combine(input.folded.contains(b.range.lowerBound))
            default: break
            }
        }
        // Neighbours decide the space above and setext headings.
        h.combine(spaceBefore(li))
        h.combine(setextLevel(li))
        if li + 1 < doc.lines.count, setextLevel(li) != nil { h.combine(touches(doc.lines[li + 1].range)) }
        if isSetextUnderline(li) { h.combine(touches(doc.lines[li - 1].range)) }
        if case let .embed(target, _, _, _) = l.kind, let url = imageURL(target), let size = input.imageSize(url) {
            h.combine(size.width)
            h.combine(size.height)
        }
        if case let .gallery(targets) = l.kind {
            for t in targets {
                let size = imageURL(t).flatMap { input.imageSize($0) }
                h.combine(size?.width)
                h.combine(size?.height)
            }
        }
        h.combine(collapsedByFold(li))
        h.combine(input.outline.foldedItems.contains(li))
        h.combine(input.outline.foldedHeadings.contains(li))
        h.combine(input.outline.focusLevel)
        if case .embed = l.kind { h.combine(isMissingEmbed(l)) }
        return h.finalize()
    }

    /// The kind without its absolute ranges (the text pins those down).
    private func combineKind(_ k: LineKind, _ base: Int, _ h: inout Hasher) {
        switch k {
        case .blank: h.combine(0)
        case .paragraph: h.combine(1)
        case let .heading(level, marker, closing): h.combine(2); h.combine(level); h.combine(marker.count); h.combine(closing?.count)
        case .listItem: h.combine(3)
        case .hr: h.combine(4)
        case let .calloutHeader(callout, fold, marker, title): h.combine(5); h.combine(callout); h.combine(fold); h.combine(marker.count); h.combine(title.count)
        case let .codeFence(open, lang): h.combine(6); h.combine(open); h.combine(lang)
        case .code: h.combine(7)
        case .mathFence: h.combine(8)
        case .math: h.combine(9)
        case .commentFence: h.combine(10)
        case .comment: h.combine(11)
        case .frontmatterFence: h.combine(12)
        case let .frontmatter(key, value, item): h.combine(13); h.combine(key?.count); h.combine(value?.count); h.combine(item?.count)
        case let .tableRow(header, cells, _): h.combine(14); h.combine(header); h.combine(cells.count)
        case .tableDelimiter: h.combine(15)
        case let .embed(target, w, hgt, wiki): h.combine(16); h.combine(target); h.combine(w); h.combine(hgt); h.combine(wiki)
        case let .gallery(targets): h.combine(18); h.combine(targets)
        case let .footnoteDef(label): h.combine(17); h.combine(label.count)
        }
    }

    /// Whether a link's target exists: a note, or another file of the vault
    /// (`[[report.pdf]]`).
    func linkResolves(_ target: String) -> Bool {
        if noteExists(target) { return true }
        let ext = (target as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, ext != "md" else { return false }
        let key = "file:" + target
        if let v = cache.exists[key] { return v }
        let v = input.resolver?.resolveFile(target) != nil
        cache.exists[key] = v
        return v
    }

    /// Whether a link target is a note (cached for the pass).
    func noteExists(_ target: String) -> Bool {
        var t = target
        while t.hasSuffix(".md") { t.removeLast(3) }
        if t.isEmpty { return true }
        if let v = cache.exists[t] { return v }
        let v = input.resolver?.noteExists(t) ?? true
        cache.exists[t] = v
        return v
    }

    // MARK: - Spacing (§2.4)

    func boxed(_ li: Int) -> Int? {
        guard li >= 0, li < doc.lines.count, let b = doc.lines[li].block else { return nil }
        switch doc.blocks[b].kind {
        case .table, .callout, .code, .quote, .math: return b
        default: return nil
        }
    }

    /// The heading level of line `li` as laid out (ATX or setext).
    func headingLevel(_ li: Int) -> Int? {
        guard li >= 0, li < doc.lines.count else { return nil }
        let l = doc.lines[li]
        if case let .heading(level, _, _) = l.kind { return level }
        if case .paragraph = l.kind, l.quote == nil, l.indentLevel == 0 { return setextLevel(li) }
        return nil
    }

    /// A paragraph underlined by `===` (1) or `---` (2) on the next line.
    func setextLevel(_ li: Int) -> Int? {
        guard li + 1 < doc.lines.count else { return nil }
        let l = doc.lines[li]
        guard case .paragraph = l.kind, l.quote == nil, l.indentLevel == 0 else { return nil }
        if li > 0, case .paragraph = doc.lines[li - 1].kind { return nil }
        let next = doc.lines[li + 1]
        switch next.kind {
        case .paragraph, .hr: break
        default: return nil
        }
        // Only "=" or only "-" (around spaces/tabs).
        var mark: UInt16 = 0
        for i in next.range {
            let c = cache.unit(i)
            if c == 32 || c == 9 { continue }
            if c != 61 && c != 45 { return nil }
            if mark == 0 { mark = c } else if mark != c { return nil }
        }
        return mark == 61 ? 1 : mark == 45 ? 2 : nil
    }

    func isSetextUnderline(_ li: Int) -> Bool { li > 0 && setextLevel(li - 1) != nil }

    /// Space above line `li`: a heading's space (less the blank lines in front
    /// of it), or the gap around boxed blocks and between a list and a
    /// paragraph.
    func spaceBefore(_ li: Int) -> CGFloat {
        var y: CGFloat = 0
        if let level = headingLevel(li) {
            var blank: CGFloat = 0
            var prev = li
            while prev > 0, case .blank = doc.lines[prev - 1].kind {
                prev -= 1
                blank += lineHeightIfShown(prev)
            }
            var first = prev == 0
            if prev > 0, case .frontmatterFence = doc.lines[prev - 1].kind { first = true }
            if !first {
                let under = headingLevel(prev - 1) != nil
                y += max(st.headingSpaceAbove(level) * (under ? 0.4 : 1) - blank, 0)
            }
        }
        guard li > 0 else { return y }
        let gap = (st.lineHeight * 0.5).rounded()
        let prevKind = doc.lines[li - 1].kind, thisKind = doc.lines[li].kind
        let isBlankOrHeading: (LineKind) -> Bool = { k in
            switch k {
            case .blank, .heading: true
            default: false
            }
        }
        let leaves = boxed(li - 1) != nil && boxed(li) != boxed(li - 1) && !isBlankOrHeading(thisKind)
        var prevIsFence = false
        if case .frontmatterFence = prevKind { prevIsFence = true }
        let enters = boxed(li) != nil && boxed(li) != boxed(li - 1) && !isBlankOrHeading(prevKind) && !prevIsFence
        if leaves || enters {
            y += gap
        } else if boxed(li) == nil && boxed(li - 1) == nil {
            func para(_ l: Line) -> Bool {
                if case .paragraph = l.kind { return l.indentLevel == 0 && l.quote == nil }
                return false
            }
            let p = doc.lines[li - 1], t = doc.lines[li]
            var pList = false, tList = false
            if case .listItem = prevKind { pList = true }
            if case .listItem = thisKind { tList = true }
            if (pList && para(t) && headingLevel(li) == nil) || (para(p) && tList && headingLevel(li - 1) == nil) {
                y += (st.lineHeight * 0.3).rounded()
            }
        }
        return y
    }

    private func lineHeightIfShown(_ li: Int) -> CGFloat {
        collapsedByFold(li) ? 0 : blankHeight(li) ?? st.lineHeight
    }

    /// A blank line between blocks is less than a line: a paragraph's
    /// break (0.55 of a line), and less still right under a heading (0.25),
    /// so a heading sits with its text. Nil for other lines (and blanks in
    /// quotes, callouts and the like).
    func blankHeight(_ li: Int) -> CGFloat? {
        let l = doc.lines[li]
        guard case .blank = l.kind, l.quote == nil, l.block == nil else { return nil }
        if li > 0, headingLevel(li - 1) != nil || isSetextUnderline(li - 1) {
            return (st.lineHeight * 0.25).rounded()
        }
        return (st.lineHeight * 0.55).rounded()
    }

    // MARK: - Folding

    /// Whether callout `b` is folded: `-` folds by default, `+` opens by
    /// default, and a click flips it.
    func isFolded(_ b: Block) -> Bool {
        guard case let .callout(_, fold) = b.kind, let fold else { return false }
        return (fold == "-") != input.folded.contains(b.range.lowerBound)
    }

    /// The line is inside a folded callout that isn't revealed (below its
    /// header), under a folded item, or outside the focused block.
    func collapsedByFold(_ li: Int) -> Bool {
        if input.outline.hidden.contains(li) { return true }
        guard let b = block(doc.lines[li]), li > b.lines.lowerBound, isFolded(b), !blockRevealed(b) else { return false }
        return true
    }

    // MARK: - Applying

    /// Style lines `lines` of `storage` (which holds `input.text`).
    public func apply(lines: Range<Int>, to storage: NSMutableAttributedString) {
        BlockDecorCache.shared.reset()
        var li = lines.lowerBound
        while li < lines.upperBound {
            // Tables lay out as one unit (folded away: each row hidden).
            if let b = block(doc.lines[li]), case .table = b.kind {
                if collapsedByFold(li) {
                    for t in b.lines { styleLine(t, into: storage) }
                } else {
                    styleTable(b, into: storage)
                }
                li = b.lines.upperBound
                continue
            }
            styleLine(li, into: storage)
            li += 1
        }
    }

    /// The whole document.
    public func applyAll(to storage: NSMutableAttributedString) {
        apply(lines: 0..<doc.lines.count, to: storage)
    }

    // MARK: - Base attributes

    struct Para {
        var lineHeight: CGFloat
        var firstIndent: CGFloat = 0
        var headIndent: CGFloat = 0
        var tailIndent: CGFloat = 0
        var alignment: NSTextAlignment = .natural
        var font: NSFont
    }

    func paragraphStyle(_ p: Para) -> NSParagraphStyle {
        let key = ParaKey(lineHeight: p.lineHeight, firstIndent: p.firstIndent, headIndent: p.headIndent, tailIndent: p.tailIndent,
                          alignment: p.alignment.rawValue, fontSize: p.font.pointSize)
        if let ps = cache.paragraphStyles[key] { return ps }
        let ps = makeParagraphStyle(p)
        cache.paragraphStyles[key] = ps
        return ps
    }

    func makeParagraphStyle(_ p: Para) -> NSParagraphStyle {
        let ps = NSMutableParagraphStyle()
        ps.minimumLineHeight = p.lineHeight
        ps.maximumLineHeight = p.lineHeight
        ps.firstLineHeadIndent = p.firstIndent
        ps.headIndent = p.headIndent
        ps.tailIndent = p.tailIndent
        ps.alignment = p.alignment
        ps.lineBreakMode = .byWordWrapping
        let space = (" " as NSString).size(withAttributes: [.font: p.font]).width
        ps.tabStops = []
        ps.defaultTabInterval = max(space * 4, 1)
        return ps
    }

    func setBase(_ range: NSRange, font: NSFont, color: NSColor, para: Para, decor: LineDecor, into s: NSMutableAttributedString) {
        s.setAttributes([
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraphStyle(para),
            .konijnLine: decor,
        ], range: range)
    }

    func hide(_ r: Range<Int>, _ s: NSMutableAttributedString) {
        guard !r.isEmpty else { return }
        s.addAttribute(.konijnHidden, value: true, range: NSRange(location: r.lowerBound, length: r.count))
    }

    func color(_ r: Range<Int>, _ c: NSColor, _ s: NSMutableAttributedString) {
        guard !r.isEmpty else { return }
        s.addAttribute(.foregroundColor, value: c, range: NSRange(location: r.lowerBound, length: r.count))
    }

    func replace(_ r: Range<Int>, _ rep: Replacement, _ s: NSMutableAttributedString) {
        guard !r.isEmpty else { return }
        let nr = NSRange(location: r.lowerBound, length: r.count)
        s.removeAttribute(.konijnHidden, range: nr)
        s.addAttribute(.konijnReplace, value: rep, range: nr)
    }

    /// Add font traits over `r`, keeping each run's family and size.
    func addTraits(_ traits: NSFontTraitMask, _ r: Range<Int>, _ s: NSMutableAttributedString) {
        guard !r.isEmpty else { return }
        let nr = NSRange(location: r.lowerBound, length: r.count)
        s.enumerateAttribute(.font, in: nr) { value, sub, _ in
            guard let f = value as? NSFont else { return }
            s.addAttribute(.font, value: cache.font(f, adding: traits), range: sub)
        }
    }

    func setFont(_ r: Range<Int>, _ f: NSFont, _ s: NSMutableAttributedString) {
        guard !r.isEmpty else { return }
        s.addAttribute(.font, value: f, range: NSRange(location: r.lowerBound, length: r.count))
    }

    // MARK: - Lines

    func styleLine(_ li: Int, into s: NSMutableAttributedString) {
        let l = doc.lines[li]
        let range = fullRange(li)
        let lh = st.lineHeight
        let decor = LineDecor(lineHeight: lh)
        decor.spaceBefore = spaceBefore(li)
        var para = Para(lineHeight: lh, font: st.bodyFont)
        var font = st.bodyFont
        var textColor = EditorColors.text
        var x: CGFloat = 0
        let b = block(l)
        let revealedBlock = b.map(blockRevealed) ?? false
        let underItem = l.indentLevel > 0 && b != nil

        if collapsedByFold(li) {
            decor.fixedHeight = 0
            setBase(range, font: font, color: textColor, para: para, decor: decor, into: s)
            hide(l.range, s)
            return
        }

        // A construct that is a list item's content: under the item's text
        // (its indentation hidden once the line is styled).
        if underItem {
            x += underItemShift(l)
            decor.quoteX = x
        }

        // Quote prefix and the indentation of callouts and quotes.
        var inCallout = false, inQuote = false
        if let b {
            switch b.kind {
            case .callout: inCallout = true
            case .quote: inQuote = true
            default: break
            }
        }
        if let q = l.quote {
            if inCallout {
                x += StyleConst.calloutBodyX(depth: q.depth)
            } else {
                x += EditorStyle.quoteIndent * CGFloat(q.depth) + 4
                decor.quoteBars = q.depth
                if input.hangs {
                    // The bars hang: the text starts at the edge.
                    x -= EditorStyle.quoteIndent + 4
                    decor.quoteX -= EditorStyle.quoteIndent + 4
                }
            }
        }

        // Per kind.
        switch l.kind {
        case let .heading(level, marker, closing):
            font = st.headingFont(level)
            para.lineHeight = st.headingLineHeight(level)
            decor.lineHeight = para.lineHeight
            decor.spaceAfter = st.headingSpaceBelow(level)
            if level >= 6 { textColor = EditorColors.faint }
            para.firstIndent = x
            para.headIndent = x
            // The `#`s hang left of the text while they show.
            // (In the body's size: a heading's own would outgrow the margin.)
            let marks = input.hangs && touches(l.range) ? slice(marker).trimmingCharacters(in: .whitespaces) : ""
            let marksFont = st.bodyFont
            let marksWidth = marks.isEmpty ? 0 : (marks as NSString).size(withAttributes: [.font: marksFont]).width + EditorStyle.hangGap
            if l.quote == nil {
                // It folds its section: the chevron left of it (and of its marks).
                decor.itemStart = l.range.lowerBound
                decor.itemFolded = input.outline.foldedHeadings.contains(li)
                decor.headingFold = true
                decor.gutterX = x - marksWidth
            }
            setBase(range, font: font, color: textColor, para: para, decor: decor, into: s)
            if input.hangs {
                hide(marker, s)
                if !marks.isEmpty {
                    decor.hang = marks
                    decor.hangRight = x - EditorStyle.hangGap
                    decor.hangFont = marksFont
                }
                if let closing { if touches(l.range) { color(closing, EditorColors.mark, s) } else { hide(closing, s) } }
            } else if touches(l.range) {
                color(marker, EditorColors.mark, s)
                if let closing { color(closing, EditorColors.mark, s) }
            } else {
                hide(marker, s)
                if let closing { hide(closing, s) }
            }
            quotePrefix(l, revealed: touches(l.range) || (inCallout && revealedBlock), s)
            inlines(l, within: l.content, s)

        case .listItem:
            styleListItem(li, x: x, decor: decor, para: &para, into: s, inCallout: inCallout, revealedBlock: revealedBlock)

        case .hr:
            para.firstIndent = x
            para.headIndent = x
            setBase(range, font: font, color: EditorColors.mark, para: para, decor: decor, into: s)
            if isSetextUnderline(li) {
                styleSetextUnderline(li, decor: decor, into: s)
            } else if !touches(l.range) {
                hide(l.range, s)
                decor.rule = .hr
                decor.clickTarget = l.range.upperBound
            }

        case .calloutHeader:
            styleCalloutHeader(li, x: x, decor: decor, para: &para, into: s)

        case let .codeFence(open, lang):
            styleCode(li, x: x, decor: decor, para: &para, fence: (open, lang), into: s)

        case .code:
            styleCode(li, x: x, decor: decor, para: &para, fence: nil, into: s)

        case .mathFence, .math:
            styleMath(li, x: x, decor: decor, para: &para, into: s)

        case .commentFence, .comment:
            para.firstIndent = x
            para.headIndent = x
            setBase(range, font: font, color: EditorColors.faint, para: para, decor: decor, into: s)
            if input.reading {
                decor.fixedHeight = 0
                hide(l.range, s)
            }

        case .frontmatterFence, .frontmatter:
            styleFrontmatter(li, decor: decor, para: &para, into: s)

        case .tableRow, .tableDelimiter:
            // Tables outside a table block don't occur; style as text.
            para.firstIndent = x
            para.headIndent = x
            setBase(range, font: font, color: textColor, para: para, decor: decor, into: s)

        case let .embed(target, width, _, wiki):
            styleEmbed(li, target: target, width: width, wiki: wiki, x: x, decor: decor, para: &para, into: s)

        case let .gallery(targets):
            styleGallery(li, targets: targets, x: x, decor: decor, para: &para, into: s)

        case let .footnoteDef(label):
            para.firstIndent = x
            para.headIndent = x
            setBase(range, font: font, color: textColor, para: para, decor: decor, into: s)
            color(label, EditorColors.faint, s)
            inlines(l, within: l.content, s)

        case .blank, .paragraph:
            if let h = blankHeight(li) {
                para.lineHeight = h
                decor.lineHeight = h
            }
            if let level = setextLevel(li) {
                font = st.headingFont(level)
                para.lineHeight = st.headingLineHeight(level)
                decor.lineHeight = para.lineHeight
                decor.spaceAfter = st.headingSpaceBelow(level)
            }
            if isSetextUnderline(li) {
                para.firstIndent = x
                para.headIndent = x
                setBase(range, font: font, color: EditorColors.mark, para: para, decor: decor, into: s)
                styleSetextUnderline(li, decor: decor, into: s)
                break
            }
            var textX = x
            if l.indentLevel > 0, !underItem {
                textX += EditorStyle.indent * CGFloat(max(l.indentLevel - input.outline.focusLevel - hangLevels, 0))
            }
            para.firstIndent = textX
            para.headIndent = textX
            setBase(range, font: font, color: textColor, para: para, decor: decor, into: s)
            if l.indentLevel > 0, !underItem {
                // The leading whitespace (after any quote prefix) is hidden.
                let start = l.quote?.range.upperBound ?? l.range.lowerBound
                hide(start..<l.content.lowerBound, s)
            }
            quotePrefix(l, revealed: inCallout ? revealedBlock : touches(l.range), s)
            inlines(l, within: l.content, s)
        }

        if underItem { hideIndentation(li, s) }

        // The last line of a callout closes its box.
        if inCallout, let b, li == b.lines.upperBound - 1 {
            decor.spaceAfter = max(decor.spaceAfter, EditorStyle.calloutPadY)
            decor.boxBottom = decor.spaceAfter
        }
        if inCallout, let b {
            s.addAttribute(.konijnBlock, value: blockDecor(b, .callout(color: EditorColors.callout(calloutType(b)), depth: 1)), range: range)
        }
        _ = inQuote
    }

    /// Hide a quote's `>` prefix unless revealed (Mark colour when shown).
    func quotePrefix(_ l: Line, revealed: Bool, _ s: NSMutableAttributedString) {
        guard let q = l.quote else { return }
        // (Hanging, a quote's `>`s never show: its bars say it; a callout's
        // header still shows them.)
        let hung = input.hangs && block(l).map { if case .callout = $0.kind { false } else { true } } ?? true
        if revealed && !hung { color(q.range, EditorColors.mark, s) } else { hide(q.range, s) }
    }

    /// Levels of list indent the margin takes (hanging: the top level's).
    var hangLevels: Int { input.hangs ? 1 : 0 }

    func styleSetextUnderline(_ li: Int, decor: LineDecor, into s: NSMutableAttributedString) {
        let l = doc.lines[li]
        if touches(l.range) || touches(doc.lines[li - 1].range) {
            color(l.range, EditorColors.mark, s)
        } else {
            decor.fixedHeight = 0
            hide(l.range, s)
        }
    }

    // MARK: - Lists

    func styleListItem(_ li: Int, x: CGFloat, decor: LineDecor, para: inout Para, into s: NSMutableAttributedString, inCallout: Bool, revealedBlock: Bool) {
        let l = doc.lines[li]
        guard let list = l.list else { return }
        let base = input.outline.focusLevel
        let level = CGFloat(max(list.level - base, 0))
        // Hanging: the top level's marker in the margin, its text at the edge.
        let gx = x + EditorStyle.indent * (level - CGFloat(hangLevels))
        decor.itemStart = l.range.lowerBound
        decor.itemFolded = input.outline.foldedItems.contains(li)
        let revealed = inPrefix(list.prefix)
        let textX = revealed && !input.hangs ? gx + 4 : gx + EditorStyle.indent
        para.firstIndent = textX
        para.headIndent = gx + EditorStyle.indent
        var color0 = EditorColors.text
        let checked = list.task?.isChecked ?? false
        if checked { color0 = EditorColors.faint }
        setBase(fullRange(li), font: st.bodyFont, color: color0, para: para, decor: decor, into: s)
        // The indent whitespace is always hidden.
        hide(list.indent, s)
        if revealed && input.hangs {
            // The marker as written, hanging left of the text.
            hide(list.marker.lowerBound..<list.prefix.upperBound, s)
            decor.hang = slice(list.marker.lowerBound..<list.prefix.upperBound).trimmingCharacters(in: .whitespaces)
            decor.hangRight = textX - EditorStyle.hangGap
        } else if revealed {
            color(list.marker.lowerBound..<list.prefix.upperBound, EditorColors.mark, s)
        } else {
            hide(list.marker.lowerBound..<list.prefix.upperBound, s)
            decor.gutterX = gx
            if let task = list.task {
                decor.gutter = .task(checked: task.isChecked, box: task.range.lowerBound)
            } else if list.ordered != nil {
                decor.gutter = .ordered(slice(list.marker))
            } else {
                decor.gutter = .bullet
            }
            decor.gutterColor = EditorColors.faint
        }
        decor.guides = (0..<max(list.level - base, 0)).map { x + EditorStyle.indent * CGFloat($0 - hangLevels) + 11 - 2.5 }
        quotePrefix(l, revealed: inCallout ? revealedBlock : touches(l.range), s)
        if checked {
            s.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue,
                           range: NSRange(location: list.prefix.upperBound, length: l.range.upperBound - list.prefix.upperBound))
        }
        inlines(l, within: l.content, s)
        if list.task != nil { taskFields(l, s) }
        // A heading block (`- ## Plan`): the item's text as that heading.
        if let (level, marks) = itemHeading(l) {
            let font = st.headingFont(level)
            setFont(marks.upperBound..<l.range.upperBound, font, s)
            para.lineHeight = st.headingLineHeight(level)
            para.font = font
            decor.lineHeight = para.lineHeight
            s.addAttribute(.paragraphStyle, value: paragraphStyle(para), range: fullRange(li))
            if touches(marks) { color(marks, EditorColors.mark, s) } else { hide(marks, s) }
        }
    }

    /// A list item whose text starts with `#`…`######` and a space: its
    /// level and those marks (with the space).
    func itemHeading(_ l: Line) -> (Int, Range<Int>)? {
        let c = l.content
        var n = 0
        while c.lowerBound + n < c.upperBound, cache.unit(c.lowerBound + n) == 0x23 { n += 1 }
        guard (1...6).contains(n), c.lowerBound + n < c.upperBound, cache.unit(c.lowerBound + n) == 0x20 else { return nil }
        return (n, c.lowerBound..<(c.lowerBound + n + 1))
    }

    /// Obsidian Tasks fields shown the quiet way, as words rather than
    /// emoji: `21 Nov`, `Due 20 Nov` (red when overdue), `↻ every month`, `!!!`.
    /// Created dates and ids are hidden. A field shows as written while the
    /// caret touches it.
    func taskFields(_ l: Line, _ s: NSMutableAttributedString) {
        let raw = slice(l.range)
        guard let task = Tasks.parseTask(raw) else { return }
        let at = l.range.lowerBound
        let open = task.isOpen
        let small = st.bodyFont
        func day(_ v: String) -> String? {
            guard let d = LocalDate(v) else { return nil }
            return shortDate(d, withYear: d.year != input.today.year)
        }
        var shown = 0
        let rawNS = raw as NSString
        for f in task.fields {
            let range = (at + f.range.lowerBound)..<(at + f.range.upperBound)
            if !input.reading && touches(range) {
                shown += 1
                continue
            }
            let value = rawNS.substring(with: NSRange(location: f.value.lowerBound, length: f.value.count))
            // The space in front belongs to the replacement, so a done
            // task's line-through stops at its description.
            let before = rawNS.substring(to: f.range.lowerBound)
            let trimmed = before.trimmingTrailingWhitespace().utf16.count
            let start = max(trimmed, task.description.upperBound)
            var out: (String, NSColor)?
            switch f.field {
            case .scheduled: out = day(value).map { ($0, EditorColors.faint) }
            case .due:
                out = day(value).map { d in
                    let late = open && (task.due.map { $0 < input.today } ?? false)
                    return ("Due \(d)", late ? EditorColors.red : EditorColors.faint)
                }
            case .start: out = day(value).map { ("From \($0)", EditorColors.faint) }
            case .done: out = day(value).map { ("Done \($0)", EditorColors.faint) }
            case .cancelled: out = day(value).map { ("Cancelled \($0)", EditorColors.faint) }
            case .recurrence: out = ("↻ \(value.trimmingCharacters(in: .whitespaces))", EditorColors.faint)
            case .priority:
                let marks: String = switch task.priority {
                case .highest, .high: "!!!"
                case .medium: "!!"
                default: "!"
                }
                out = (marks, EditorColors.orange)
            case .created, .id, .dependsOn, .onCompletion:
                hide((at + start)..<range.upperBound, s)
                continue
            }
            guard let (shownText, c) = out else {
                shown += 1  // An invalid date: left as written.
                continue
            }
            let lead = start == f.range.lowerBound ? "" : " "
            let t = shown > 0 ? "\(lead)· \(shownText)" : "\(lead)\(shownText)"
            shown += 1
            let str = NSAttributedString(string: t, attributes: [.font: small, .foregroundColor: c])
            replace((at + start)..<range.upperBound, .text(str), s)
            s.removeAttribute(.strikethroughStyle, range: NSRange(location: at + start, length: range.upperBound - at - start))
        }
    }

    // MARK: - Callouts

    func styleCalloutHeader(_ li: Int, x: CGFloat, decor: LineDecor, para: inout Para, into s: NSMutableAttributedString) {
        let l = doc.lines[li]
        guard case let .calloutHeader(type, fold, marker, title) = l.kind, let b = block(l) else { return }
        let tint = EditorColors.callout(type)
        let revealed = blockRevealed(b)
        let depth = l.quote?.depth ?? 1
        let bodyX = x
        decor.spaceBefore += EditorStyle.calloutPadY
        decor.boxTop = EditorStyle.calloutPadY
        para.firstIndent = bodyX
        para.headIndent = bodyX
        setBase(fullRange(li), font: st.bodyFont, color: EditorColors.text, para: para, decor: decor, into: s)
        s.addAttribute(.konijnBlock, value: blockDecor(b, .callout(color: tint, depth: depth)), range: fullRange(li))
        quotePrefix(l, revealed: revealed, s)
        if revealed {
            color(marker, EditorColors.mark, s)
            inlines(l, within: title, s)
        } else {
            let iconFont = NSFont.systemFont(ofSize: st.bodySize, weight: .bold)
            let icon = NSAttributedString(string: calloutIcon(type), attributes: [.font: iconFont, .foregroundColor: tint])
            let titleFont = NSFont.systemFont(ofSize: st.bodySize, weight: .bold)
            var defaultTitle: NSAttributedString?
            if title.isEmpty {
                defaultTitle = NSAttributedString(string: defaultCalloutTitle(type), attributes: [.font: titleFont, .foregroundColor: tint])
            }
            let width: CGFloat = 26 + (defaultTitle.map { ceil($0.size().width) } ?? 0)
            replace(marker, Replacement(.calloutHeader(icon: icon, title: defaultTitle), width: width), s)
            setFont(title, titleFont, s)
            color(title, tint, s)
            inlines(l, within: title, s)
            // Keep the title bold and tinted over link colours.
            addTraits(.boldFontMask, title, s)
            if fold != nil {
                let folded = isFolded(b)
                decor.chevron = (folded, l.range.lowerBound)
                decor.chevronColor = tint.withAlphaComponent(0.85)
                if folded {
                    decor.spaceAfter = max(decor.spaceAfter, EditorStyle.calloutPadY)
                    decor.boxBottom = decor.spaceAfter
                }
            }
        }
    }

    private var blockDecors: BlockDecorCache { BlockDecorCache.shared }

    /// One `BlockDecor` per block per styling pass, so a block's lines share it.
    func blockDecor(_ b: Block, _ kind: BlockDecor.Kind) -> BlockDecor {
        let d = blockDecors.decor(for: b.range.lowerBound, kind: kind)
        if b.lines.lowerBound < doc.lines.count { d.inset = underItemShift(doc.lines[b.lines.lowerBound]) }
        return d
    }

    /// How far right a line under a list item (its continuation text, or a
    /// construct that is the item's content) starts: under the item's text.
    func underItemShift(_ l: Line) -> CGFloat {
        l.indentLevel > 0 ? EditorStyle.indent * CGFloat(max(l.indentLevel - input.outline.focusLevel - hangLevels, 0)) : 0
    }

    /// The indentation that puts a construct under its item is hidden (a
    /// code line keeps what it has beyond its fence's).
    func hideIndentation(_ li: Int, _ s: NSMutableAttributedString) {
        let l = doc.lines[li]
        var ws = 0
        let blank: (UInt16) -> Bool = { $0 == 0x20 || $0 == 0x09 }
        while l.range.lowerBound + ws < l.range.upperBound, blank(cache.unit(l.range.lowerBound + ws)) { ws += 1 }
        if case .code = l.kind, let b = block(l) {
            let fence = doc.lines[b.lines.lowerBound]
            var fw = 0
            while fence.range.lowerBound + fw < fence.range.upperBound, blank(cache.unit(fence.range.lowerBound + fw)) { fw += 1 }
            ws = min(ws, fw)
        }
        if ws > 0 { hide(l.range.lowerBound..<(l.range.lowerBound + ws), s) }
    }

    // MARK: - Code

    func styleCode(_ li: Int, x: CGFloat, decor: LineDecor, para: inout Para, fence: (open: Bool, lang: String)?, into s: NSMutableAttributedString) {
        let l = doc.lines[li]
        let range = fullRange(li)
        guard let b = block(l), case let .code(lang, closed) = b.kind else {
            para.firstIndent = x
            para.headIndent = x
            setBase(range, font: st.monoFont, color: EditorColors.text, para: para, decor: decor, into: s)
            return
        }
        let quoted = l.quote != nil
        let revealed = blockRevealed(b) || quoted
        let mono = st.monoFont
        para.lineHeight = st.monoLineHeight
        decor.lineHeight = para.lineHeight
        para.font = mono
        if quoted {
            para.firstIndent = x
            para.headIndent = x
        } else {
            para.firstIndent = x + EditorStyle.codePadX
            para.headIndent = x + EditorStyle.codePadX
            para.tailIndent = -EditorStyle.codePadX
        }
        setBase(range, font: mono, color: EditorColors.text, para: para, decor: decor, into: s)
        if !quoted {
            s.addAttribute(.konijnBlock, value: blockDecor(b, .code), range: range)
        }
        quotePrefix(l, revealed: touches(l.range), s)
        if let fence {
            if revealed {
                color(l.range, EditorColors.mark, s)
            } else {
                decor.fixedHeight = 8
                hide(l.range, s)
                if fence.open, !lang.isEmpty { decor.fenceLabel = lang }
            }
        } else {
            highlightCode(li, block: b, lang: lang, s)
            // An unclosed block's last line closes the box.
            if !closed, li == b.lines.upperBound - 1 {
                decor.spaceAfter = max(decor.spaceAfter, EditorStyle.codePadY)
                decor.boxBottom = decor.spaceAfter
            }
        }
    }

    /// Syntax colours for a code line, carrying the highlighter's state from
    /// the block's first code line. The block's code lines are highlighted
    /// together once per pass (one call into the Rust highlighter).
    func highlightCode(_ li: Int, block b: Block, lang: String, _ s: NSMutableAttributedString) {
        let l = doc.lines[li]
        guard let bi = l.block else { return }
        let byLine: [Int: [HighlightToken]]
        if let cached = cache.codeTokens[bi] {
            byLine = cached
        } else {
            let code = b.lines.filter { i in if case .code = doc.lines[i].kind { true } else { false } }
            var state = HighlightState()
            let tokens = cache.units.withUnsafeBufferPointer { units in
                highlightLines(utf16: units, lines: code.map { doc.lines[$0].range }, lang: lang, state: &state)
            }
            byLine = Dictionary(uniqueKeysWithValues: zip(code, tokens))
            cache.codeTokens[bi] = byLine
        }
        for t in byLine[li] ?? [] {
            guard let c = CodeColors.color(t.kind, dark: input.dark) else { continue }
            color((l.range.lowerBound + t.range.lowerBound)..<(l.range.lowerBound + t.range.upperBound), c, s)
        }
    }

    // MARK: - Math

    func styleMath(_ li: Int, x: CGFloat, decor: LineDecor, para: inout Para, into s: NSMutableAttributedString) {
        let l = doc.lines[li]
        guard let b = block(l), case let .math(tex) = b.kind else {
            setBase(fullRange(li), font: st.monoFont, color: EditorColors.faint, para: para, decor: decor, into: s)
            return
        }
        if blockRevealed(b) || input.reading == false && touches(b.range) {
            para.firstIndent = x
            para.headIndent = x
            para.lineHeight = st.monoLineHeight
            decor.lineHeight = para.lineHeight
            setBase(fullRange(li), font: st.monoFont, color: EditorColors.faint, para: para, decor: decor, into: s)
            return
        }
        // The first math line (or the block start) shows the rendered TeX.
        let firstMath = b.lines.first { i in if case .math = doc.lines[i].kind { true } else { false } } ?? b.lines.lowerBound
        if li != firstMath {
            decor.fixedHeight = 0
            setBase(fullRange(li), font: st.bodyFont, color: EditorColors.text, para: para, decor: decor, into: s)
            hide(l.range, s)
            return
        }
        let italic = NSFontManager.shared.convert(NSFont.systemFont(ofSize: st.bodySize * 1.15), toHaveTrait: .italicFontMask)
        let rendered = NSAttributedString(string: renderTeX(tex), attributes: [.font: italic, .foregroundColor: EditorColors.text])
        let h = ceil(rendered.size().height)
        para.alignment = .center
        para.lineHeight = h + 16
        decor.lineHeight = para.lineHeight
        decor.clickTarget = l.range.lowerBound
        setBase(fullRange(li), font: st.bodyFont, color: EditorColors.text, para: para, decor: decor, into: s)
        if l.range.isEmpty { return }
        replace(l.range, .text(rendered), s)
    }

    // MARK: - Frontmatter

    func styleFrontmatter(_ li: Int, decor: LineDecor, para: inout Para, into s: NSMutableAttributedString) {
        let l = doc.lines[li]
        let range = fullRange(li)
        let revealed = block(l).map(blockRevealed) ?? touches(l.range)
        if revealed {
            para.lineHeight = st.monoLineHeight
            decor.lineHeight = para.lineHeight
            setBase(range, font: st.monoFont, color: EditorColors.text, para: para, decor: decor, into: s)
            switch l.kind {
            case .frontmatterFence: color(l.range, EditorColors.mark, s)
            case let .frontmatter(key, _, _): if let key { color(key, EditorColors.accent, s) }
            default: break
            }
            return
        }
        setBase(range, font: st.calloutFont, color: EditorColors.faint, para: para, decor: decor, into: s)
        hide(l.range, s)
        switch l.kind {
        case .frontmatterFence:
            let opening = block(l).map { li == $0.lines.lowerBound } ?? true
            if opening {
                decor.fixedHeight = 4
            } else {
                decor.fixedHeight = 18
                decor.rule = .separator(y: 9)
            }
        case let .frontmatter(key, value, _):
            guard let key else {
                decor.fixedHeight = 0  // list items, comments, blank lines
                return
            }
            let row = max(st.calloutLineHeight, st.lineHeight) + 4
            para.lineHeight = row
            decor.lineHeight = row
            s.addAttribute(.paragraphStyle, value: paragraphStyle(para), range: range)
            // The key, faint, then the value at the property column.
            s.removeAttribute(.konijnHidden, range: NSRange(location: key.lowerBound, length: key.count))
            let keyWidth = ceil(NSAttributedString(string: slice(key), attributes: [.font: st.calloutFont]).size().width)
            let values = propertyValues(li, key: slice(key), value: value)
            let restStart = key.upperBound
            let rest = restStart..<l.range.upperBound
            let lead = max(EditorStyle.propertyKeyColumn - keyWidth, 8)
            let rep: Replacement
            if let v = value.map(slice)?.lowercased(), v == "true" || v == "false" {
                rep = Replacement(.checkbox(checked: v == "true"), width: lead + 14)
            } else {
                let pill = ["tags", "tag", "aliases", "alias", "cssclasses"].contains(slice(key).lowercased())
                let strs = values.map { NSAttributedString(string: $0, attributes: [.font: st.bodyFont, .foregroundColor: pill ? EditorColors.accent : EditorColors.text]) }
                let gap: CGFloat = pill ? 3 * (" " as NSString).size(withAttributes: [.font: st.bodyFont]).width : 0
                let joiner = NSAttributedString(string: ", ", attributes: [.font: st.bodyFont, .foregroundColor: EditorColors.text])
                let w = pill ? strs.reduce(0) { $0 + ceil($1.size().width) + 8 } + gap * CGFloat(max(strs.count - 1, 0))
                    : strs.reduce(0) { $0 + ceil($1.size().width) } + ceil(joiner.size().width) * CGFloat(max(strs.count - 1, 0))
                rep = Replacement(.pills(strs, pill: pill ? EditorColors.accentSoft : nil), width: lead + w)
            }
            rep.leading = lead
            rep.clickTarget = value.map { _ in l.range.upperBound } ?? l.range.upperBound
            if let value, ["true", "false"].contains(slice(value).lowercased()) { rep.toggles = value }
            if !rest.isEmpty {
                replace(rest, rep, s)
            }
        default:
            decor.fixedHeight = 0
        }
    }

    /// A property's values: an inline `[a, b]` list, the scalar, and the
    /// `- item` lines below the key.
    func propertyValues(_ li: Int, key: String, value: Range<Int>?) -> [String] {
        var out: [String] = []
        if let value {
            var v = slice(value).trimmingCharacters(in: .whitespaces)
            if v.hasPrefix("["), v.hasSuffix("]") {
                v = String(v.dropFirst().dropLast())
                out += v.split(separator: ",").map { unquote(String($0)) }.filter { !$0.isEmpty }
            } else if !v.isEmpty {
                out.append(unquote(v))
            }
        }
        var i = li + 1
        while i < doc.lines.count, case let .frontmatter(k, _, item) = doc.lines[i].kind, k == nil {
            if let item { out.append(unquote(slice(item))) }
            i += 1
        }
        return out
    }

    func unquote(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.count >= 2, (t.hasPrefix("\"") && t.hasSuffix("\"")) || (t.hasPrefix("'") && t.hasSuffix("'")) {
            return String(t.dropFirst().dropLast())
        }
        return t
    }

    // MARK: - Embeds

    func imageURL(_ target: String) -> URL? {
        let ext = (target as NSString).pathExtension.lowercased()
        guard imageExtensions.contains(ext) else { return nil }
        if target.hasPrefix("http://") || target.hasPrefix("https://") { return URL(string: target) }
        return input.resolver?.resolveFile(target)
    }

    /// A `![[…]]` line the host says is missing.
    func isMissingEmbed(_ l: Line) -> Bool {
        guard !input.missingEmbeds.isEmpty, l.range.count > 5 else { return false }
        let inner = slice(l.range.lowerBound + 3..<l.range.upperBound - 2)
        return slice(l.range).hasPrefix("![[") && input.missingEmbeds.contains(inner)
    }

    func styleEmbed(_ li: Int, target: String, width: Int?, wiki: Bool, x: CGFloat, decor: LineDecor, para: inout Para, into s: NSMutableAttributedString) {
        let l = doc.lines[li]
        para.firstIndent = x
        para.headIndent = x
        setBase(fullRange(li), font: st.bodyFont, color: EditorColors.text, para: para, decor: decor, into: s)
        if isMissingEmbed(l) {
            // What it names, in secondary text, and that it isn't there;
            // as written while the caret is on it.
            color(l.range, EditorColors.faint, s)
            if !touches(l.range) {
                hide(l.range.lowerBound..<l.range.lowerBound + 3, s)
                let note = NSAttributedString(string: " – not found", attributes: [.font: st.bodyFont, .foregroundColor: EditorColors.faint])
                replace(l.range.upperBound - 2..<l.range.upperBound, .text(note), s)
            }
            return
        }
        guard let url = imageURL(target) else {
            // Another file of the vault: a card. Notes (and files that
            // aren't there) render as links.
            let ext = (target as NSString).pathExtension.lowercased()
            if !ext.isEmpty, ext != "md", !target.contains("://"), let file = input.resolver?.resolveFile(target) {
                decor.file = FileCard(url: file, link: .note(target))
                decor.extraBelow = 6 + FileCard.height + 6
                if touches(l.range) {
                    color(l.range, EditorColors.mark, s)
                } else {
                    hide(l.range, s)
                    decor.fixedHeight = decor.extraBelow
                }
                return
            }
            inlines(l, within: l.range, s)
            return
        }
        var size = input.imageSize(url) ?? CGSize(width: 0, height: 120)
        let available = max(input.width - x, 40)
        if let width, size.width > 0 {
            size = CGSize(width: CGFloat(width), height: size.height * CGFloat(width) / size.width)
        }
        if size.width > available, size.width > 0 {
            size = CGSize(width: available, height: size.height * available / size.width)
        }
        decor.image = url
        decor.imageSize = size
        decor.extraBelow = 6 + size.height + 6
        if touches(l.range) {
            color(l.range, EditorColors.mark, s)
        } else {
            hide(l.range, s)
            decor.fixedHeight = decor.extraBelow
            decor.clickTarget = l.range.upperBound
        }
    }

    /// A gallery: its images as a mosaic filling the column (`Mosaic`),
    /// under its source while the caret is on it, else in its place. An
    /// image still loading, missing, or a file that isn't one, takes a 4:3
    /// placeholder.
    func styleGallery(_ li: Int, targets: [String], x: CGFloat, decor: LineDecor, para: inout Para, into s: NSMutableAttributedString) {
        let l = doc.lines[li]
        para.firstIndent = x
        para.headIndent = x
        setBase(fullRange(li), font: st.bodyFont, color: EditorColors.text, para: para, decor: decor, into: s)
        let urls = targets.map(imageURL)
        let aspects = urls.map { u -> CGFloat in
            guard let u, let size = input.imageSize(u), size.width > 0, size.height > 0 else { return 4.0 / 3.0 }
            return size.width / size.height
        }
        let frames = Mosaic.layout(aspects: aspects, width: max(input.width - x, 40))
        decor.gallery = Array(zip(urls, frames)).map { (url: $0.0, frame: $0.1) }
        decor.extraBelow = 6 + Mosaic.height(frames) + 6
        if touches(l.range) {
            color(l.range, EditorColors.mark, s)
        } else {
            hide(l.range, s)
            decor.fixedHeight = decor.extraBelow
            decor.clickTarget = l.range.upperBound
        }
    }

    // MARK: - Tables

    func styleTable(_ b: Block, into s: NSMutableAttributedString) {
        guard case let .table(aligns) = b.kind else { return }
        let cellFont = st.bodyFont
        let headerFont = NSFont.systemFont(ofSize: st.bodySize, weight: .bold)
        // Pass 1: each row styled, cells measured.
        var widths: [[CGFloat]] = []
        for li in b.lines {
            let l = doc.lines[li]
            let decor = LineDecor(lineHeight: st.cellLineHeight)
            decor.spaceBefore = li == b.lines.lowerBound ? spaceBefore(li) : 0
            var para = Para(lineHeight: st.cellLineHeight, font: cellFont)
            let range = fullRange(li)
            switch l.kind {
            case let .tableRow(header, cells, pipes):
                decor.spaceBefore += EditorStyle.cellPadY
                decor.spaceAfter = EditorStyle.cellPadY
                decor.boxTop = EditorStyle.cellPadY
                decor.boxBottom = EditorStyle.cellPadY
                para.lineHeight = st.cellLineHeight
                let shift = underItemShift(l)
                para.firstIndent = shift
                para.headIndent = shift
                setBase(range, font: header ? headerFont : cellFont, color: EditorColors.text, para: para, decor: decor, into: s)
                if l.indentLevel > 0, let p0 = pipes.first, p0.lowerBound > l.range.lowerBound {
                    hide(l.range.lowerBound..<p0.lowerBound, s)
                }
                s.addAttribute(.konijnBlock, value: blockDecor(b, .table(columns: [], header: true)), range: range)
                // Pipes and the spaces around cells make the column stops.
                for (pi, p) in pipes.enumerated() {
                    let after = pi < cells.count ? cells[pi].lowerBound : l.range.upperBound
                    hide(p.upperBound..<max(p.upperBound, after), s)
                    if pi < cells.count {
                        let next = pi + 1 < pipes.count ? pipes[pi + 1].lowerBound : l.range.upperBound
                        hide(cells[pi].upperBound..<max(cells[pi].upperBound, next), s)
                    }
                }
                // Text outside the pipes (no leading pipe): left as is.
                inlines(l, within: l.range, s)
                var rowWidths: [CGFloat] = []
                for c in cells {
                    rowWidths.append(visibleWidth(c, s))
                }
                widths.append(rowWidths.prefix(aligns.count).map { $0 })
            default:
                // The delimiter row has no height.
                decor.fixedHeight = 0
                setBase(range, font: cellFont, color: EditorColors.mark, para: para, decor: decor, into: s)
                hide(l.range, s)
                widths.append([])
            }
        }
        // Column widths: natural. A table wider than the text column
        // scrolls sideways (TableScroll.swift) rather than squeezing cells
        // that can't wrap.
        let cols = aligns.count
        var col = [CGFloat](repeating: 40, count: cols)
        for row in widths {
            for (i, w) in row.enumerated() where i < cols {
                col[i] = max(col[i], w + 2 * EditorStyle.cellPadX + 2)
            }
        }
        let decorShared = blockDecor(b, .table(columns: [], header: true))
        decorShared.kind = .table(columns: col, header: true)
        if let first = b.lines.first, let last = b.lines.last {
            let start = fullRange(first).location
            decorShared.range = NSRange(location: start, length: NSMaxRange(fullRange(last)) - start)
        }
        // Pass 2: column stops.
        for (ri, li) in b.lines.enumerated() {
            let l = doc.lines[li]
            guard case let .tableRow(_, cells, pipes) = l.kind else { continue }
            s.addAttribute(.konijnBlock, value: decorShared, range: fullRange(li))
            let rowW = widths[ri]
            for (pi, p) in pipes.enumerated() {
                // The pipe before cell `pi` (or the closing pipe).
                let width: CGFloat
                if pi == 0 {
                    width = EditorStyle.cellPadX + alignOffset(aligns, pi, col, rowW)
                } else if pi - 1 < cols {
                    let prev = pi - 1
                    let used = EditorStyle.cellPadX + alignOffset(aligns, prev, col, rowW) + (prev < rowW.count ? rowW[prev] : 0)
                    let nextLead = pi < cols ? EditorStyle.cellPadX + alignOffset(aligns, pi, col, rowW) : 0
                    width = max(col[prev] - used + nextLead, 2)
                } else {
                    // Pipes beyond the column count: extra cells are dropped.
                    hide(p, s)
                    if pi < cells.count { hide(cells[pi], s) }
                    continue
                }
                let rep = Replacement(.space, width: width)
                replace(p, rep, s)
            }
            if pipes.isEmpty || (cells.first.map { $0.lowerBound < (pipes.first?.lowerBound ?? 0) } ?? false) {
                // No leading pipe: indent the first cell.
                let ps = (s.attribute(.paragraphStyle, at: l.range.lowerBound, effectiveRange: nil) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
                if let ps {
                    ps.firstLineHeadIndent = EditorStyle.cellPadX
                    s.addAttribute(.paragraphStyle, value: ps, range: fullRange(li))
                }
            }
        }
    }

    /// How far a cell's text is pushed right by its column's alignment.
    func alignOffset(_ aligns: [Align], _ c: Int, _ col: [CGFloat], _ row: [CGFloat]) -> CGFloat {
        guard c < aligns.count, c < col.count, c < row.count else { return 0 }
        let free = max(col[c] - 2 * EditorStyle.cellPadX - 2 - row[c], 0)
        switch aligns[c] {
        case .center: return (free / 2).rounded()
        case .right: return free
        default: return 0
        }
    }

    /// The drawn width of `r` (hidden runs skipped, replacements counted).
    func visibleWidth(_ r: Range<Int>, _ s: NSMutableAttributedString) -> CGFloat {
        guard !r.isEmpty else { return 0 }
        var w: CGFloat = 0
        let nr = NSRange(location: r.lowerBound, length: r.count)
        s.enumerateAttributes(in: nr) { attrs, sub, _ in
            if attrs[.konijnHidden] != nil { return }
            if let rep = attrs[.konijnReplace] as? Replacement {
                if sub.location == (s.attribute(.konijnReplace, at: sub.location, longestEffectiveRange: nil, in: nr) != nil ? sub.location : -1) {
                    w += rep.width
                }
                return
            }
            w += s.attributedSubstring(from: sub).size().width
        }
        return ceil(w)
    }

    // MARK: - Inlines (§2.5)

    func inlines(_ l: Line, within: Range<Int>, _ s: NSMutableAttributedString) {
        var marks: [(Range<Int>, Bool)] = []
        for inline in l.inlines where inline.range.lowerBound >= within.lowerBound && inline.range.upperBound <= within.upperBound {
            let revealed = !input.reading && touches(inline.range)
            decorate(inline, revealed: revealed, s, marks: &marks)
        }
        // Marks last, so they win over the element's colours.
        for (m, revealed) in marks {
            if revealed { color(m, EditorColors.mark, s) } else { hide(m, s) }
        }
    }

    func decorate(_ inline: Inline, revealed: Bool, _ s: NSMutableAttributedString, marks: inout [(Range<Int>, Bool)]) {
        let content = inline.content
        func addMarks() {
            for m in inline.marks { marks.append((m, revealed)) }
        }
        switch inline.kind {
        case .strong:
            addTraits(.boldFontMask, content, s)
            addMarks()
        case .emphasis:
            addTraits(.italicFontMask, content, s)
            addMarks()
        case .strike:
            s.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: NSRange(location: content.lowerBound, length: content.count))
            addMarks()
        case .highlight:
            s.addAttribute(.backgroundColor, value: EditorColors.highlight(dark: input.dark), range: NSRange(location: content.lowerBound, length: content.count))
            addMarks()
        case .code:
            setFont(inline.range, monoFontMatching(at: inline.range.lowerBound, s), s)
            color(inline.range, CodeColors.inlineCode(dark: input.dark), s)
            s.addAttribute(.konijnPill, value: EditorColors.codeBackground, range: NSRange(location: inline.range.lowerBound, length: inline.range.count))
            addMarks()
        case .math:
            if revealed {
                setFont(content, monoFontMatching(at: content.lowerBound, s), s)
                color(content, CodeColors.inlineCode(dark: input.dark), s)
                addMarks()
            } else {
                let base = (s.attribute(.font, at: inline.range.lowerBound, effectiveRange: nil) as? NSFont) ?? st.bodyFont
                let italic = NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
                let str = NSAttributedString(string: renderTeX(slice(content)), attributes: [.font: italic, .foregroundColor: EditorColors.text])
                replace(inline.range, .text(str), s)
            }
        case .comment:
            if input.reading {
                var start = inline.range.lowerBound
                let before = start > 0 && text.character(at: start - 1) == 0x20
                let after = inline.range.upperBound < text.length && text.character(at: inline.range.upperBound) == 0x20
                if before && after { start -= 1 }
                hide(start..<inline.range.upperBound, s)
            } else {
                color(inline.range, EditorColors.faint, s)
            }
        case .blockId:
            if input.reading || !revealed {
                var start = inline.range.lowerBound
                if start > 0, text.character(at: start - 1) == 0x20 { start -= 1 }
                hide(start..<inline.range.upperBound, s)
            } else {
                color(inline.range, EditorColors.faint, s)
            }
        case let .wikiLink(target, _, _):
            let resolved = linkResolves(target)
            color(content, resolved ? EditorColors.link : EditorColors.unresolvedLink, s)
            link(.note(target), inline, revealed: revealed, s)
            addMarks()
        case let .link(url), let .image(url):
            let isInternal = !url.contains("://") && !url.hasPrefix("mailto:")
            var stem = url
            while stem.hasSuffix(".md") { stem.removeLast(3) }
            let resolved = !isInternal || linkResolves(stem.replacing("%20", with: " "))
            color(content, resolved ? EditorColors.link : EditorColors.unresolvedLink, s)
            link(isInternal ? .note(stem.replacing("%20", with: " ")) : .url(url), inline, revealed: revealed, s)
            addMarks()
        case let .autolink(url), let .url(url):
            color(content, EditorColors.link, s)
            let full = url.contains("@") && !url.contains("://") && !url.hasPrefix("mailto:") ? "mailto:\(url)" : url
            link(.url(full), inline, revealed: revealed, s)
            addMarks()
        case .tag:
            color(inline.range, EditorColors.accent, s)
            s.addAttribute(.konijnPill, value: EditorColors.accentSoft, range: NSRange(location: inline.range.lowerBound, length: inline.range.count))
        case .footnoteRef:
            if revealed {
                color(content, EditorColors.accent, s)
                addMarks()
            } else {
                let base = (s.attribute(.font, at: inline.range.lowerBound, effectiveRange: nil) as? NSFont) ?? st.bodyFont
                let str = NSAttributedString(string: superscript(slice(content)), attributes: [.font: base, .foregroundColor: EditorColors.accent])
                replace(inline.range, .text(str), s)
            }
        case .inlineFootnote:
            color(content, EditorColors.faint, s)
            addMarks()
        case .escape:
            addMarks()
        case .html:
            color(inline.range, EditorColors.faint, s)
        }
    }

    /// Clickable link text: a plain click opens rendered links; ⌘-click opens
    /// any link (the whole element's range is kept for that).
    func link(_ kind: LinkTarget.Kind, _ inline: Inline, revealed: Bool, _ s: NSMutableAttributedString) {
        let target = LinkTarget(kind, range: inline.range)
        s.addAttribute(.konijnLink, value: target, range: NSRange(location: inline.range.lowerBound, length: inline.range.count))
        if revealed {
            s.addAttribute(.konijnRevealed, value: true, range: NSRange(location: inline.range.lowerBound, length: inline.range.count))
        }
    }

    func monoFontMatching(at offset: Int, _ s: NSMutableAttributedString) -> NSFont {
        let base = (s.attribute(.font, at: offset, effectiveRange: nil) as? NSFont) ?? st.bodyFont
        let size = base.pointSize * 12 / 13
        let bold = NSFontManager.shared.traits(of: base).contains(.boldFontMask)
        return .monospacedSystemFont(ofSize: size, weight: bold ? .bold : .regular)
    }
}

func calloutType(_ b: Block) -> String {
    if case let .callout(type, _) = b.kind { return type }
    return "note"
}

enum StyleConst {
    /// x of a callout body's text at `depth`.
    static func calloutBodyX(depth: Int) -> CGFloat {
        EditorStyle.calloutPadX + 18 * CGFloat(depth - 1)
    }
}

private let monthNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

/// `21 Nov`, or `21 Nov 2027` with the year.
func shortDate(_ d: LocalDate, withYear: Bool) -> String {
    let m = monthNames[max(0, min(11, d.month - 1))]
    return withYear ? "\(d.day) \(m) \(d.year)" : "\(d.day) \(m)"
}

/// Unicode superscript digits for a numeric footnote label, else `[label]`.
func superscript(_ label: String) -> String {
    let map: [Character: Character] = ["0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹"]
    guard !label.isEmpty, label.allSatisfy({ $0.isASCII && $0.isNumber }) else { return "[\(label)]" }
    return String(label.compactMap { map[$0] })
}

/// One `BlockDecor` per block start while a styling pass runs.
@MainActor
final class BlockDecorCache {
    static let shared = BlockDecorCache()
    private var decors: [Int: BlockDecor] = [:]
    private var generation = 0

    func reset() {
        decors.removeAll(keepingCapacity: true)
        generation += 1
    }

    func decor(for start: Int, kind: BlockDecor.Kind) -> BlockDecor {
        if let d = decors[start] { return d }
        let d = BlockDecor(kind)
        decors[start] = d
        return d
    }
}

extension String {
    func trimmingTrailingWhitespace() -> String {
        var s = self
        while let last = s.last, last.isWhitespace { s.removeLast() }
        return s
    }
}

/// What one styling pass computes once: the text's UTF-16 units, block
/// text hashes, link resolution.
struct ParaKey: Hashable {
    var lineHeight: CGFloat
    var firstIndent: CGFloat
    var headIndent: CGFloat
    var tailIndent: CGFloat
    var alignment: Int
    var fontSize: CGFloat
}

final class StylerCache {
    let units: [UInt16]
    var blockHashes: [Int?]
    var exists: [String: Bool] = [:]
    var paragraphStyles: [ParaKey: NSParagraphStyle] = [:]
    /// A code block's highlighted lines, by block index, then line index.
    var codeTokens: [Int: [Int: [HighlightToken]]] = [:]
    private var converted: [FontTraitKey: NSFont] = [:]

    struct FontTraitKey: Hashable {
        var font: NSFont
        var traits: UInt
    }

    /// `font` with traits added (NSFontManager's conversion, cached).
    func font(_ font: NSFont, adding traits: NSFontTraitMask) -> NSFont {
        let k = FontTraitKey(font: font, traits: traits.rawValue)
        if let f = converted[k] { return f }
        let f = NSFontManager.shared.convert(font, toHaveTrait: traits)
        converted[k] = f
        return f
    }

    init(_ text: NSString, blocks: Int) {
        var u = [UInt16](repeating: 0, count: text.length)
        u.withUnsafeMutableBufferPointer { buf in
            if let base = buf.baseAddress { text.getCharacters(base, range: NSRange(location: 0, length: text.length)) }
        }
        units = u
        blockHashes = Array(repeating: nil, count: blocks)
    }

    func unit(_ i: Int) -> UInt16 { i < units.count ? units[i] : 0 }

    /// FNV-1a over a range of UTF-16 units.
    func hash(_ r: Range<Int>) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        let lo = max(r.lowerBound, 0), hi = min(r.upperBound, units.count)
        if lo < hi {
            units.withUnsafeBufferPointer { buf in
                for i in lo..<hi {
                    h = (h ^ UInt64(buf[i])) &* 0x100000001b3
                }
            }
        }
        return h ^ UInt64(r.count)
    }

    func blockHash(_ b: Int, _ r: Range<Int>) -> UInt64 {
        if let h = blockHashes[b] { return UInt64(bitPattern: Int64(h)) }
        let h = hash(r)
        blockHashes[b] = Int(Int64(bitPattern: h))
        return h
    }
}
