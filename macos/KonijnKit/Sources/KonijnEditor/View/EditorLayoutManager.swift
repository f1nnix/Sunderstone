// TextKit 1 layout for Live Preview, driven by the styler's attributes:
//
// * hidden marks get `.null` glyphs; a replacement's first character becomes
//   a control glyph as wide as the replacement (the rest `.null`);
// * each line's height, the space around it and its baseline come from its
//   `LineDecor`, so lines can be hidden (height 0), fixed (fences) or tall
//   (images) while the caret, selection and hit testing stay TextKit's own;
// * block backgrounds, pills, gutters (bullets, checkboxes), quote bars,
//   rules, replacements and images are drawn here.

public import KonijnPlatform

// TextKit 1 lays out and draws on the main thread; the class itself isn't
// main-actor isolated because NSLayoutManager's overridable methods aren't.
public final class EditorLayoutManager: NSLayoutManager, NSLayoutManagerDelegate, @unchecked Sendable {
    /// Images by URL, loaded by the editor.
    public var image: (URL) -> NSImage? = { _ in nil }
    public var dark = false
    /// The item under the pointer that has blocks under it: its chevron shows.
    public var hoverItem: Int?
    /// Block mode's selected blocks: their characters, and the x their
    /// highlight starts at (the first block's bullet slot).
    public var blockHighlight: (range: NSRange, x: CGFloat)?
    /// How far each wide table is scrolled sideways, by its first character
    /// (TableScroll.swift).
    var tableOffsets: [Int: CGFloat] = [:]

    public override init() {
        super.init()
        delegate = self
        allowsNonContiguousLayout = true
        usesFontLeading = false
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: - Attribute lookups

    func replacement(at ci: Int) -> (Replacement, NSRange)? {
        guard let s = textStorage, ci < s.length else { return nil }
        var r = NSRange()
        guard let rep = s.attribute(.konijnReplace, at: ci, longestEffectiveRange: &r, in: NSRange(location: 0, length: s.length)) as? Replacement else { return nil }
        return (rep, r)
    }

    func lineDecor(at ci: Int) -> LineDecor? {
        guard let s = textStorage, s.length > 0 else { return nil }
        return s.attribute(.konijnLine, at: min(ci, s.length - 1), effectiveRange: nil) as? LineDecor
    }

    /// Which line a line fragment belongs to. Null glyphs at the start of a
    /// line (hidden marks) are laid out at the end of the previous fragment,
    /// so the fragment's line is that of its first visible glyph.
    struct Fragment {
        /// A character of the line (its first visible one).
        var char: Int
        var line: NSRange
        /// The fragment holds the line's first visible glyph / its end.
        var first: Bool
        var last: Bool
    }

    func fragment(_ gr: NSRange) -> Fragment? {
        guard let s = textStorage, s.length > 0, gr.length > 0 else { return nil }
        let end = NSMaxRange(gr)
        var gi = gr.location
        while gi < end, propertyForGlyph(at: gi) == .null { gi += 1 }
        if gi == end { gi = gr.location }
        let ci = characterIndexForGlyph(at: gi)
        let str = s.string as NSString
        let line = str.paragraphRange(for: NSRange(location: min(ci, s.length - 1), length: 0))
        var firstVisible = glyphIndexForCharacter(at: line.location)
        while firstVisible < gi, propertyForGlyph(at: firstVisible) == .null { firstVisible += 1 }
        let lastChar = max(NSMaxRange(line) - 1, line.location)
        let lastGlyph = glyphIndexForCharacter(at: lastChar)
        return Fragment(char: ci, line: line, first: firstVisible >= gi, last: lastGlyph < end || NSMaxRange(line) >= s.length && end >= numberOfGlyphs)
    }

    // MARK: - Glyphs

    public func layoutManager(_ lm: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
                              properties props: UnsafePointer<NSLayoutManager.GlyphProperty>,
                              characterIndexes: UnsafePointer<Int>, font: NSFont, forGlyphRange range: NSRange) -> Int {
        guard let s = textStorage, range.length > 0 else { return 0 }
        let n = range.length
        var out = [NSLayoutManager.GlyphProperty](unsafeUninitializedCapacity: n) { buf, count in
            for i in 0..<n { buf[i] = props[i] }
            count = n
        }
        var changed = false
        let all = NSRange(location: 0, length: s.length)
        var hiddenRange = NSRange(location: NSNotFound, length: 0)
        var hidden = false
        var repRange = NSRange(location: NSNotFound, length: 0)
        var rep: Replacement?
        for i in 0..<n {
            let ci = characterIndexes[i]
            guard ci < s.length else { continue }
            if !NSLocationInRange(ci, hiddenRange) {
                hidden = (s.attribute(.konijnHidden, at: ci, longestEffectiveRange: &hiddenRange, in: all) as? Bool) ?? false
            }
            if !NSLocationInRange(ci, repRange) {
                rep = s.attribute(.konijnReplace, at: ci, longestEffectiveRange: &repRange, in: all) as? Replacement
            }
            if rep != nil {
                out[i] = ci == repRange.location ? .controlCharacter : .null
                changed = true
            } else if hidden {
                // A line's first hidden character becomes a zero-width
                // control glyph instead of a null one: null glyphs at the start
                // of a line are laid out at the end of the previous line, which
                // would put the line's start (and the caret there) on the line
                // above.
                out[i] = isLineStart(ci, in: s) ? .controlCharacter : .null
                changed = true
            }
        }
        guard changed else { return 0 }
        out.withUnsafeBufferPointer { buf in
            lm.setGlyphs(glyphs, properties: buf.baseAddress!, characterIndexes: characterIndexes, font: font, forGlyphRange: range)
        }
        return n
    }

    public func layoutManager(_ lm: NSLayoutManager, shouldUse action: NSLayoutManager.ControlCharacterAction,
                              forControlCharacterAt ci: Int) -> NSLayoutManager.ControlCharacterAction {
        if let (_, r) = replacement(at: ci), r.location == ci { return .whitespace }
        if let s = textStorage, ci < s.length, (s.attribute(.konijnHidden, at: ci, effectiveRange: nil) as? Bool) == true, isLineStart(ci, in: s) {
            return .zeroAdvancement
        }
        return action
    }

    func isLineStart(_ ci: Int, in s: NSTextStorage) -> Bool {
        ci == 0 || (s.string as NSString).character(at: ci - 1) == 10
    }

    public func layoutManager(_ lm: NSLayoutManager, boundingBoxForControlGlyphAt gi: Int, for tc: NSTextContainer,
                              proposedLineFragment rect: NSRect, glyphPosition: NSPoint, characterIndex ci: Int) -> NSRect {
        guard let (rep, _) = replacement(at: ci) else { return .zero }
        return NSRect(x: glyphPosition.x, y: glyphPosition.y, width: rep.width, height: rect.height)
    }

    // MARK: - Line geometry

    public func layoutManager(_ lm: NSLayoutManager, shouldSetLineFragmentRect rect: UnsafeMutablePointer<NSRect>,
                              lineFragmentUsedRect used: UnsafeMutablePointer<NSRect>, baselineOffset: UnsafeMutablePointer<CGFloat>,
                              in tc: NSTextContainer, forGlyphRange gr: NSRange) -> Bool {
        guard let s = textStorage, let f = fragment(gr), let decor = lineDecor(at: f.char) else { return false }
        let first = f.first, last = f.last
        var h = decor.lineHeight
        var top = first ? decor.spaceBefore : 0
        var bottom = last ? decor.spaceAfter : 0
        var extra: CGFloat = last ? decor.extraBelow : 0
        if let fixed = decor.fixedHeight {
            h = first ? fixed : 0
            extra = 0
            if fixed == 0 {
                top = 0
                bottom = 0
            }
        }
        let y = rect.pointee.origin.y
        rect.pointee.size.height = top + h + extra + bottom
        used.pointee.origin.y = y + top
        used.pointee.size.height = h
        if decor.fixedHeight == 0 { used.pointee.size.width = 0 }
        let font = (s.attribute(.font, at: min(f.char, s.length - 1), effectiveRange: nil) as? NSFont) ?? .systemFont(ofSize: 13)
        let textH = font.ascender - font.descender
        baselineOffset.pointee = top + ((h - textH) / 2).rounded() + font.ascender
        return true
    }

    public func layoutManager(_ lm: NSLayoutManager, shouldBreakLineByWordBeforeCharacterAt ci: Int) -> Bool {
        // Never break inside a replacement.
        if let (_, r) = replacement(at: ci), r.location < ci { return false }
        return true
    }

    // MARK: - Selection

    /// Selection and highlight rectangles cover a line's text, not the space
    /// above and below it.
    public override func fillBackgroundRectArray(_ rects: UnsafePointer<NSRect>, count: Int, forCharacterRange range: NSRange, color: NSColor) {
        // Block mode draws the blocks' highlight instead of the selection,
        // also while the text isn't the key view (the unemphasized colour).
        // (A text background, `==highlight==`, is the text's attribute.)
        if let (block, _) = blockHighlight, range.length > 0, NSIntersectionRange(range, block).length == range.length,
           let storage = textStorage, range.location < storage.length,
           (storage.attribute(.backgroundColor, at: range.location, effectiveRange: nil) as? NSColor) != color {
            return
        }
        var out: [NSRect] = []
        let origin = textViewOrigin
        // Nothing but a scrolled table reaches past the text column; its
        // selection stays inside the column too.
        let column = NSRect(x: origin.x, y: -1e7, width: columnWidth, height: 2e7)
        for i in 0..<count {
            let r = rects[i].intersection(column)
            guard !r.isNull else { continue }
            var clipped = NSRect.null
            let probe = NSRect(x: r.minX - origin.x, y: r.minY - origin.y, width: max(r.width, 1), height: r.height)
            let glyphs = glyphRange(forBoundingRectWithoutAdditionalLayout: probe, in: textContainers[0])
            enumerateLineFragments(forGlyphRange: glyphs) { frag, used, _, _, _ in
                let usedInView = used.offsetBy(dx: origin.x, dy: origin.y)
                let fragInView = frag.offsetBy(dx: origin.x, dy: origin.y)
                guard fragInView.intersects(r), used.height > 0 else { return }
                let band = NSRect(x: r.minX, y: usedInView.minY, width: r.width, height: usedInView.height)
                let piece = band.intersection(NSRect(x: r.minX, y: fragInView.minY, width: r.width, height: fragInView.height))
                if !piece.isEmpty { clipped = clipped.union(piece) }
                if !clipped.isNull, piece.isEmpty == false { out.append(piece) }
            }
            if clipped.isNull, r.height > 0 { out.append(r) }
        }
        out.withUnsafeBufferPointer { buf in
            super.fillBackgroundRectArray(buf.baseAddress!, count: buf.count, forCharacterRange: range, color: color)
        }
    }

    /// The text view's container origin (kept by the text view).
    public var containerOrigin: NSPoint = .zero

    var textViewOrigin: NSPoint { containerOrigin }

    // MARK: - Drawing

    public override func drawBackground(forGlyphRange gr: NSRange, at origin: NSPoint) {
        drawBlockHighlight(gr, origin)
        drawBlocks(gr, origin)
        drawClippingTables(gr, origin) { drawPills($0, origin) }
        drawLineDecorations(gr, origin)
        drawClippingTables(gr, origin) { super.drawBackground(forGlyphRange: $0, at: origin) }
    }

    public override func drawGlyphs(forGlyphRange gr: NSRange, at origin: NSPoint) {
        drawClippingTables(gr, origin) { super.drawGlyphs(forGlyphRange: $0, at: origin) }
        drawReplacements(gr, origin)
        drawGutters(gr, origin)
    }

    /// Block mode: one rounded highlight over the selected blocks' rows.
    func drawBlockHighlight(_ gr: NSRange, _ origin: NSPoint) {
        guard let (range, x) = blockHighlight, let tc = textContainers.first, range.length > 0,
              let s = textStorage, NSMaxRange(range) <= s.length else { return }
        let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard NSIntersectionRange(glyphs, gr).length > 0 || glyphs.location == gr.location else { return }
        var top = CGFloat.greatestFiniteMagnitude, bottom = -CGFloat.greatestFiniteMagnitude
        enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, _, _ in
            guard used.height > 0 else { return }
            top = min(top, used.minY)
            bottom = max(bottom, used.maxY)
        }
        guard top < bottom else { return }
        let rect = NSRect(x: origin.x + x - 6, y: origin.y + top - 2, width: tc.size.width - x + 12, height: bottom - top + 4)
        NSColor.controlAccentColor.withAlphaComponent(dark ? 0.26 : 0.16).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
    }

    /// Code, callout and table backgrounds, each spanning its whole block.
    func drawBlocks(_ gr: NSRange, _ origin: NSPoint) {
        guard let s = textStorage, let tc = textContainers.first else { return }
        let chars = characterRange(forGlyphRange: gr, actualGlyphRange: nil)
        let all = NSRange(location: 0, length: s.length)
        var seen = Set<ObjectIdentifier>()
        s.enumerateAttribute(.konijnBlock, in: chars) { value, _, _ in
            guard let decor = value as? BlockDecor, seen.insert(ObjectIdentifier(decor)).inserted else { return }
            var full = NSRange()
            _ = s.attribute(.konijnBlock, at: chars.location < s.length ? max(chars.location, 0) : 0, longestEffectiveRange: nil, in: all)
            // The block's full extent.
            var probe = NSRange(location: NSNotFound, length: 0)
            s.enumerateAttribute(.konijnBlock, in: all) { v, r, stop in
                if let d = v as? BlockDecor, d === decor {
                    probe = probe.location == NSNotFound ? r : NSUnionRange(probe, r)
                } else if probe.location != NSNotFound, r.location > NSMaxRange(probe) {
                    stop.pointee = true
                }
            }
            full = probe
            guard full.location != NSNotFound else { return }
            var rect = blockRect(full, tc).offsetBy(dx: origin.x, dy: origin.y)
            guard rect.height > 0 else { return }
            if decor.inset > 0 {
                rect.origin.x += decor.inset
                rect.size.width -= decor.inset
            }
            switch decor.kind {
            case .code:
                EditorColors.codeBackground.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill()
            case let .callout(color, depth):
                var r = rect
                if depth > 1 {
                    let inset = 12 - 6 + 18 * CGFloat(depth - 2)
                    r = NSRect(x: r.minX + inset, y: r.minY + 2, width: r.width - 2 * inset, height: r.height - 6)
                }
                color.withAlphaComponent(dark ? 0.12 : 0.08).setFill()
                NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8).fill()
            case let .table(columns, header):
                drawTable(full, columns: columns, header: header, tc: tc, origin: origin, inset: decor.inset)
            }
        }
    }

    /// The rectangle of a block: its lines' fragments, full column width.
    func blockRect(_ chars: NSRange, _ tc: NSTextContainer) -> NSRect {
        let glyphs = glyphRange(forCharacterRange: chars, actualCharacterRange: nil)
        var rect = NSRect.null
        let firstLine = (textStorage!.string as NSString).paragraphRange(for: NSRange(location: chars.location, length: 0))
        enumerateLineFragments(forGlyphRange: glyphs) { frag, _, _, g, _ in
            guard let fr = self.fragment(g), NSLocationInRange(fr.char, chars) || fr.line.location == chars.location,
                  let decor = self.lineDecor(at: fr.char) else { return }
            var f = frag
            // A line's space above belongs outside the box (except where the
            // box itself asks for it, e.g. a callout header's top padding).
            if fr.first, fr.line.location == firstLine.location {
                let outside = decor.spaceBefore - self.innerTop(decor)
                f.origin.y += outside
                f.size.height -= outside
            }
            if fr.last, NSMaxRange(fr.line) >= NSMaxRange(chars) {
                f.size.height -= decor.spaceAfter - self.innerBottom(decor)
            }
            if f.height > 0 { rect = rect.union(f) }
        }
        guard !rect.isNull else { return .zero }
        return NSRect(x: 0, y: rect.minY, width: tc.size.width, height: rect.height)
    }

    /// The part of a block's first line's top space that is inside its box.
    func innerTop(_ d: LineDecor) -> CGFloat { d.boxTop }

    func innerBottom(_ d: LineDecor) -> CGFloat { d.boxBottom }

    func drawTable(_ chars: NSRange, columns: [CGFloat], header: Bool, tc: NSTextContainer, origin: NSPoint, inset: CGFloat = 0) {
        guard !columns.isEmpty else { return }
        let glyphs = glyphRange(forCharacterRange: chars, actualCharacterRange: nil)
        var rows: [NSRect] = []
        enumerateLineFragments(forGlyphRange: glyphs) { frag, _, _, g, _ in
            guard let fr = self.fragment(g), NSLocationInRange(fr.char, chars), let d = self.lineDecor(at: fr.char), !d.isHidden else { return }
            let top = fr.first ? d.spaceBefore - d.boxTop : 0
            var r = frag
            r.origin.y += top
            r.size.height -= top
            if !fr.first, let last = rows.last {
                rows[rows.count - 1] = last.union(r)  // a wrapped row
            } else {
                rows.append(r)
            }
        }
        guard let first = rows.first, let last = rows.last else { return }
        let width = columns.reduce(0, +)
        // A wide table's rows start left of the column by its scroll.
        let frame = NSRect(x: min(first.minX, 0) + inset, y: first.minY, width: width, height: last.maxY - first.minY)
            .offsetBy(dx: origin.x, dy: origin.y)
        let path = NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        NSGraphicsContext.saveGraphicsState()
        let wide = width > tc.size.width
        if wide { NSRect(x: origin.x, y: frame.minY - 2, width: tc.size.width, height: frame.height + 4).clip() }
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        if header {
            EditorColors.tableHeaderBackground.setFill()
            NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: first.height).fill()
        }
        EditorColors.border.setFill()
        for r in rows.dropFirst() {
            NSRect(x: frame.minX, y: r.minY + origin.y, width: frame.width, height: 1).fill()
        }
        var x = frame.minX
        for c in columns.dropLast() {
            x += c
            NSRect(x: x, y: frame.minY, width: 1, height: frame.height).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        EditorColors.border.withAlphaComponent(min(1, EditorColors.border.alphaComponent * 1.3)).setStroke()
        path.lineWidth = 1
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Rounded backgrounds behind inline code and tags.
    func drawPills(_ gr: NSRange, _ origin: NSPoint) {
        guard let s = textStorage, let tc = textContainers.first else { return }
        let chars = characterRange(forGlyphRange: gr, actualGlyphRange: nil)
        s.enumerateAttribute(.konijnPill, in: chars) { value, r, _ in
            guard let color = value as? NSColor else { return }
            // Hidden marks (backticks) at either end have no place of their
            // own: a leading one sits where the previous glyph is, which in a
            // table is the spacer before the cell.
            var g = glyphRange(forCharacterRange: r, actualCharacterRange: nil)
            while g.length > 0, self.propertyForGlyph(at: g.location) == .null {
                g = NSRange(location: g.location + 1, length: g.length - 1)
            }
            while g.length > 0, self.propertyForGlyph(at: NSMaxRange(g) - 1) == .null { g.length -= 1 }
            guard g.length > 0 else { return }
            enumerateEnclosingRects(forGlyphRange: g, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: tc) { rect, _ in
                guard rect.width > 0 else { return }
                let lineFrag = self.lineFragmentUsedRect(forGlyphAt: max(g.location, 0), effectiveRange: nil)
                let inset = (lineFrag.height * 0.14).rounded()
                let pill = NSRect(x: rect.minX - 1, y: lineFrag.minY + inset, width: rect.width + 2, height: max(lineFrag.height - 2 * inset, 4))
                    .offsetBy(dx: origin.x, dy: origin.y)
                color.setFill()
                NSBezierPath(roundedRect: pill, xRadius: 4, yRadius: 4).fill()
            }
        }
    }

    /// Quote bars, list guides, rules and frontmatter separators.
    func drawLineDecorations(_ gr: NSRange, _ origin: NSPoint) {
        enumerateLineFragments(forGlyphRange: gr) { frag, used, _, g, _ in
            guard let fr = self.fragment(g), let d = self.lineDecor(at: fr.char), !d.isHidden else { return }
            let rowTop = used.minY + origin.y
            let rowH = used.height
            if d.quoteBars > 0 {
                NSColor.tertiaryLabelColor.setFill()
                for depth in 0..<d.quoteBars {
                    NSRect(x: origin.x + d.quoteX + EditorStyle.quoteIndent * CGFloat(depth) + 1, y: frag.minY + origin.y, width: 3, height: frag.height).fill()
                }
            }
            if !d.guides.isEmpty {
                EditorColors.border.setFill()
                for gx in d.guides {
                    NSRect(x: origin.x + gx, y: frag.minY + origin.y, width: 1, height: frag.height).fill()
                }
            }
            switch fr.first ? d.rule : .none {
            case .hr:
                EditorColors.border.withAlphaComponent(min(1, EditorColors.border.alphaComponent * 1.6)).setFill()
                NSRect(x: origin.x + used.minX, y: (rowTop + rowH / 2).rounded(), width: (self.textContainers.first?.size.width ?? frag.width) - used.minX, height: 1).fill()
            case let .separator(y):
                EditorColors.border.setFill()
                NSRect(x: origin.x, y: frag.minY + origin.y + y, width: self.textContainers.first?.size.width ?? frag.width, height: 1).fill()
            case .none:
                break
            }
            if fr.first, let label = d.fenceLabel {
                let font = NSFont.systemFont(ofSize: NSFont.systemFontSize * 0.75 * (d.lineHeight / 17))
                let str = NSAttributedString(string: label, attributes: [.font: font, .foregroundColor: EditorColors.muted])
                let w = str.size().width
                let width = self.textContainers.first?.size.width ?? frag.width
                str.draw(at: NSPoint(x: origin.x + width - w - 12, y: frag.minY + origin.y + 6))
            }
        }
    }

    /// Bullets, numbers and checkboxes in list gutters; callout chevrons;
    /// images.
    func drawGutters(_ gr: NSRange, _ origin: NSPoint) {
        guard let s = textStorage else { return }
        enumerateLineFragments(forGlyphRange: gr) { frag, used, _, g, _ in
            guard let fr = self.fragment(g), let d = self.lineDecor(at: fr.char), !d.isHidden else { return }
            let first = fr.first, last = fr.last
            let c = NSRange(location: fr.char, length: 0)
            let top = used.minY + origin.y
            let lh = used.height
            if first {
                let color = d.gutterColor ?? EditorColors.faint
                switch d.gutter {
                case .none: break
                case .bullet:
                    let cx = origin.x + d.gutterX + 11 - 2, cy = top + lh / 2
                    if d.itemFolded {
                        // What is under it is folded away: a halo round the bullet.
                        color.withAlphaComponent(0.28).setFill()
                        NSBezierPath(ovalIn: NSRect(x: cx - 7, y: cy - 7, width: 14, height: 14)).fill()
                    }
                    color.setFill()
                    NSBezierPath(ovalIn: NSRect(x: cx - 2.8, y: cy - 2.8, width: 5.6, height: 5.6)).fill()
                case let .ordered(text):
                    let font = (s.attribute(.font, at: c.location, effectiveRange: nil) as? NSFont) ?? .systemFont(ofSize: 13)
                    let str = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
                    let size = str.size()
                    let baseline = self.location(forGlyphAt: self.glyphIndexForCharacter(at: fr.char)).y
                    str.draw(with: NSRect(x: origin.x + d.gutterX + 22 - 7 - size.width, y: frag.minY + origin.y + baseline - font.ascender,
                                          width: size.width + 1, height: size.height), options: [.usesLineFragmentOrigin])
                case let .task(checked, _):
                    let box = Self.checkboxRect(gutterX: d.gutterX, top: top, lineHeight: lh).offsetBy(dx: origin.x, dy: 0)
                    Self.drawCheckbox(box, checked: checked)
                }
                if let hang = d.hang {
                    // Marks hanging in the margin, on the line's baseline.
                    let font = d.hangFont ?? (s.attribute(.font, at: c.location, effectiveRange: nil) as? NSFont) ?? .systemFont(ofSize: 13)
                    let str = NSAttributedString(string: hang, attributes: [.font: font, .foregroundColor: EditorColors.mark])
                    let size = str.size()
                    let baseline = self.location(forGlyphAt: self.glyphIndexForCharacter(at: fr.char)).y
                    str.draw(with: NSRect(x: origin.x + d.hangRight - size.width, y: frag.minY + origin.y + baseline - font.ascender,
                                          width: size.width + 1, height: size.height), options: [.usesLineFragmentOrigin])
                }
                if let start = d.itemStart, d.itemFolded || self.hoverItem == start {
                    self.drawItemChevron(folded: d.itemFolded, rect: Self.itemChevronRect(gutterX: d.gutterX, top: top, lineHeight: lh).offsetBy(dx: origin.x, dy: 0))
                }
                if let (folded, _) = d.chevron {
                    let size = (d.lineHeight * 0.75).rounded()
                    let width = self.textContainers.first?.size.width ?? frag.width
                    let name = folded ? "chevron.right" : "chevron.down"
                    if let img = NSImage(systemSymbolName: name, accessibilityDescription: folded ? "Expand" : "Collapse")?
                        .withSymbolConfiguration(.init(pointSize: size * 0.8, weight: .semibold)) {
                        let tinted = img.tinted(d.chevronColor ?? EditorColors.faint)
                        let r = NSRect(x: origin.x + width - 12 - size, y: top + (lh - size) / 2, width: size, height: size)
                        tinted.draw(in: r.insetBy(dx: (size - tinted.size.width) / 2, dy: (size - tinted.size.height) / 2))
                    }
                }
            }
            if last, let card = d.file {
                self.drawFileCard(card, in: self.fileCardRect(d, frag: frag, used: used).offsetBy(dx: origin.x, dy: origin.y))
            }
            if last, let url = d.image {
                let size = d.imageSize
                let imgTop = (d.fixedHeight != nil ? frag.minY : used.maxY) + origin.y + 6
                let r = NSRect(x: origin.x + used.minX, y: imgTop, width: size.width, height: size.height)
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).addClip()
                if let image = self.image(url) {
                    image.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                } else {
                    EditorColors.codeBackground.setFill()
                    r.fill()
                }
                NSGraphicsContext.restoreGraphicsState()
            }
            if last, !d.gallery.isEmpty {
                // A gallery's mosaic, under the line or in its place.
                let top = (d.fixedHeight != nil ? frag.minY : used.maxY) + origin.y + 6
                for (url, f) in d.gallery {
                    let r = NSRect(x: origin.x + used.minX + f.minX, y: top + f.minY, width: f.width, height: f.height)
                    NSGraphicsContext.saveGraphicsState()
                    NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).addClip()
                    if let url, let image = self.image(url) {
                        image.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                    } else {
                        EditorColors.codeBackground.setFill()
                        r.fill()
                    }
                    NSGraphicsContext.restoreGraphicsState()
                }
            }
        }
    }

    /// Where a line's file card is (text container coordinates): below the
    /// line's text, or in its place when the line is hidden.
    func fileCardRect(_ d: LineDecor, frag: NSRect, used: NSRect) -> NSRect {
        let top = (d.fixedHeight != nil ? frag.minY : used.maxY) + 6
        let x = max(used.minX, 0)
        return NSRect(x: x, y: top, width: FileCard.width(in: max((textContainers.first?.size.width ?? 0) - x, 120)), height: FileCard.height)
    }

    func drawFileCard(_ card: FileCard, in r: NSRect) {
        let path = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        EditorColors.codeBackground.setFill()
        path.fill()
        EditorColors.border.setStroke()
        path.lineWidth = 1
        path.stroke()
        let icon = MainActor.assumeIsolated { fileIcon(card.url) }
        let side: CGFloat = 32
        icon.draw(in: NSRect(x: r.minX + 10, y: r.midY - side / 2, width: side, height: side),
                  from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        let textX = r.minX + 10 + side + 10
        let width = max(r.maxX - 12 - textX, 10)
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingMiddle
        let name = NSAttributedString(string: card.name, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .medium),
            .foregroundColor: EditorColors.text, .paragraphStyle: para,
        ])
        let detail = NSAttributedString(string: card.detail, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: EditorColors.faint, .paragraphStyle: para,
        ])
        let nameH = ceil(name.size().height), detailH = card.detail.isEmpty ? 0 : ceil(detail.size().height)
        let top = r.midY - (nameH + detailH + (detailH > 0 ? 1 : 0)) / 2
        name.draw(with: NSRect(x: textX, y: top, width: width, height: nameH), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        if detailH > 0 {
            detail.draw(with: NSRect(x: textX, y: top + nameH + 1, width: width, height: detailH), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }

    static func checkboxRect(gutterX: CGFloat, top: CGFloat, lineHeight: CGFloat) -> NSRect {
        // Larger on iOS, for a finger.
        #if os(iOS)
        let size: CGFloat = 17
        #else
        let size: CGFloat = 14
        #endif
        let bx = gutterX + (EditorStyle.indent - size) / 2 - 2
        return NSRect(x: bx, y: (top + (lineHeight - size) / 2).rounded(), width: size, height: size)
    }

    /// Where a click or tap ticks the checkbox of a task whose first line
    /// fragment is `frag` (`used`: its used part): the box and a little
    /// round it on the Mac; on iOS the whole gutter cell, the line's full
    /// height and a little into the text, for a finger (not left of the
    /// gutter when a fold chevron shows there).
    static func checkboxHitRect(gutterX: CGFloat, frag: NSRect, used: NSRect, chevronShown: Bool) -> NSRect {
        #if os(iOS)
        let left = chevronShown ? gutterX - 1 : gutterX - 10
        return NSRect(x: left, y: frag.minY, width: gutterX + EditorStyle.indent + 6 - left, height: frag.height)
        #else
        return checkboxRect(gutterX: gutterX, top: used.minY, lineHeight: used.height).insetBy(dx: -3, dy: -3)
        #endif
    }

    static func drawCheckbox(_ box: NSRect, checked: Bool) {
        let path = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        if checked {
            EditorColors.accent.setFill()
            NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
            let mark = NSAttributedString(string: "✓", attributes: [
                .font: NSFont.systemFont(ofSize: box.height * 0.8, weight: .bold),
                .foregroundColor: NSColor.white,
            ])
            let m = mark.size()
            mark.draw(at: NSPoint(x: box.midX - m.width / 2, y: box.midY - m.height / 2))
        } else {
            EditorColors.muted.setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }

    /// What replacements show: text, callout icons, property values.
    func drawReplacements(_ gr: NSRange, _ origin: NSPoint) {
        guard let s = textStorage, let tc = textContainers.first else { return }
        let chars = characterRange(forGlyphRange: gr, actualGlyphRange: nil)
        s.enumerateAttribute(.konijnReplace, in: chars) { value, r, _ in
            guard let rep = value as? Replacement else { return }
            var full = NSRange()
            _ = s.attribute(.konijnReplace, at: r.location, longestEffectiveRange: &full, in: NSRange(location: 0, length: s.length))
            guard NSLocationInRange(full.location, chars) else { return }
            let gi = glyphIndexForCharacter(at: full.location)
            var lineRange = NSRange()
            let frag = lineFragmentRect(forGlyphAt: gi, effectiveRange: &lineRange)
            let used = lineFragmentUsedRect(forGlyphAt: gi, effectiveRange: nil)
            let loc = location(forGlyphAt: gi)
            let x = origin.x + frag.minX + loc.x + rep.leading
            let baseline = origin.y + frag.minY + loc.y
            let lh = used.height
            let top = origin.y + used.minY
            switch rep.content {
            case let .text(str):
                let font = (str.attribute(.font, at: 0, effectiveRange: nil) as? NSFont) ?? .systemFont(ofSize: 13)
                str.draw(with: NSRect(x: x, y: baseline - font.ascender, width: rep.width + 2, height: font.ascender - font.descender + 2),
                         options: [.usesLineFragmentOrigin])
            case .space:
                break
            case let .calloutHeader(icon, title):
                let font = (icon.attribute(.font, at: 0, effectiveRange: nil) as? NSFont) ?? .systemFont(ofSize: 13)
                let w = icon.size().width
                icon.draw(at: NSPoint(x: x + (18 - w) / 2, y: baseline - font.ascender))
                if let title {
                    title.draw(at: NSPoint(x: x + 26, y: baseline - font.ascender))
                }
            case let .pills(strs, pill):
                var px = x
                for str in strs {
                    let font = (str.attribute(.font, at: 0, effectiveRange: nil) as? NSFont) ?? .systemFont(ofSize: 13)
                    let w = ceil(str.size().width)
                    if let pill {
                        let inset = (lh * 0.14).rounded()
                        pill.setFill()
                        NSBezierPath(roundedRect: NSRect(x: px, y: top + inset, width: w + 8, height: lh - 2 * inset), xRadius: 4, yRadius: 4).fill()
                        str.draw(at: NSPoint(x: px + 4, y: baseline - font.ascender))
                        px += w + 8 + 3 * 4
                    } else {
                        str.draw(at: NSPoint(x: px, y: baseline - font.ascender))
                        px += w
                        if str !== strs.last {
                            let comma = NSAttributedString(string: ", ", attributes: [.font: font, .foregroundColor: EditorColors.text])
                            comma.draw(at: NSPoint(x: px, y: baseline - font.ascender))
                            px += ceil(comma.size().width)
                        }
                    }
                }
            case let .checkbox(checked):
                let box = NSRect(x: x, y: (top + (lh - 14) / 2).rounded(), width: 14, height: 14)
                Self.drawCheckbox(box, checked: checked)
            }
            _ = tc
        }
    }

    /// Where a list item's fold chevron goes: left of its bullet.
    static func itemChevronRect(gutterX: CGFloat, top: CGFloat, lineHeight: CGFloat) -> NSRect {
        let size: CGFloat = 12
        return NSRect(x: gutterX - size - 1, y: top + (lineHeight - size) / 2, width: size, height: size)
    }

    func drawItemChevron(folded: Bool, rect: NSRect) {
        let name = folded ? "chevron.right" : "chevron.down"
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: folded ? "Expand" : "Collapse")?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .bold)) else { return }
        let tinted = img.tinted(EditorColors.faint)
        tinted.draw(in: rect.insetBy(dx: (rect.width - tinted.size.width) / 2, dy: (rect.height - tinted.size.height) / 2))
    }

    // MARK: - Hit testing

    public enum Hit: Equatable {
        /// An embedded file's card: open the file.
        case open(LinkTarget.Kind)
        case checkbox(box: Int)
        case chevron(header: Int)
        /// A list item's fold chevron, left of its bullet (its line start).
        case itemChevron(Int)
        /// A list item's bullet or number: focus on the block.
        case bullet(Int)
        case toggleProperty(Range<Int>)
        case caret(Int)
    }

    /// What a click at `point` (text container coordinates) hits among the
    /// drawn things: checkboxes, chevrons, property checkboxes, rendered
    /// lines that put the caret somewhere.
    public func hit(at point: NSPoint) -> Hit? {
        guard let s = textStorage, let tc = textContainers.first, s.length > 0 else { return nil }
        let gi = glyphIndex(for: point, in: tc, fractionOfDistanceThroughGlyph: nil)
        var fragGlyphs = NSRange()
        let frag = lineFragmentRect(forGlyphAt: gi, effectiveRange: &fragGlyphs)
        guard frag.contains(NSPoint(x: frag.midX, y: point.y)) else { return nil }
        let used = lineFragmentUsedRect(forGlyphAt: gi, effectiveRange: nil)
        guard let fr = fragment(fragGlyphs), let d = lineDecor(at: fr.char) else { return nil }
        if case let .task(_, box) = d.gutter, fr.first {
            let r = Self.checkboxHitRect(gutterX: d.gutterX, frag: frag, used: used, chevronShown: d.itemFolded)
            if r.contains(point) { return .checkbox(box: box) }
        }
        if let start = d.itemStart, fr.first {
            let chevron = Self.itemChevronRect(gutterX: d.gutterX, top: used.minY, lineHeight: used.height).insetBy(dx: -4, dy: -2)
            // (A heading's text starts right after its chevron: the margin only.)
            if chevron.contains(point), !d.headingFold || point.x < d.gutterX { return .itemChevron(start) }
            switch d.gutter {
            case .bullet, .ordered:
                let handle = NSRect(x: d.gutterX + 1, y: used.minY, width: EditorStyle.indent - 3, height: used.height)
                if handle.contains(point) { return .bullet(start) }
            default: break
            }
        }
        if let (_, header) = d.chevron {
            let size = (d.lineHeight * 0.75).rounded()
            let r = NSRect(x: tc.size.width - 12 - size - 8, y: used.minY, width: size + 16, height: used.height)
            if r.contains(point) { return .chevron(header: header) }
        }
        // A property checkbox.
        let ci = characterIndexForGlyph(at: gi)
        if let (rep, _) = replacement(at: ci), let toggles = rep.toggles, case .checkbox = rep.content {
            let loc = location(forGlyphAt: glyphIndexForCharacter(at: replacement(at: ci)!.1.location))
            let box = NSRect(x: frag.minX + loc.x + rep.leading - 3, y: used.minY, width: 20, height: used.height)
            if box.contains(point) { return .toggleProperty(toggles) }
        }
        if let card = d.file, fileCardRect(d, frag: frag, used: used).contains(point) {
            return .open(card.link)
        }
        if let (rep, _) = replacement(at: ci), let target = rep.clickTarget { return .caret(target) }
        if let target = d.clickTarget { return .caret(target) }
        return nil
    }
}

#if os(macOS)
extension NSImage {
    func tinted(_ color: NSColor) -> NSImage {
        let img = NSImage(size: size, flipped: false) { rect in
            self.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        return img
    }
}
#else
extension UIImage {
    func tinted(_ color: UIColor) -> UIImage { withTintColor(color, renderingMode: .alwaysOriginal) }
}
#endif
