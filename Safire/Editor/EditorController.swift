import AppKit

enum EditorMode: String, CaseIterable, Identifiable {
    case live, source, reading
    var id: String { rawValue }
    var title: String {
        switch self {
        case .live: return "Live Preview"
        case .source: return "Source mode"
        case .reading: return "Reading view"
        }
    }
}

protocol EditorNavigator: AnyObject {
    func editor(_ c: EditorController, openLink target: String, newTab: Bool)
    func editor(_ c: EditorController, openURL url: URL)
    func editor(_ c: EditorController, searchTag tag: String)
    func editorDidChangeSelection(_ c: EditorController)
    func editorDidBecomeActive(_ c: EditorController)
    func editor(_ c: EditorController, renameNoteTo name: String)
}

final class MarkdownLayoutManager: NSLayoutManager {
    weak var controller: EditorController?

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        controller?.drawBlockBackgrounds(glyphRange: glyphsToShow, origin: origin)
        controller?.drawInlineBackgrounds(glyphRange: glyphsToShow, origin: origin)
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }

    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)
        controller?.drawWidgets(glyphRange: glyphsToShow, origin: origin)
    }
}

/// Owns one view onto a `NoteDocument`: the TextKit 1 stack, Live Preview concealment,
/// decorations, folding and mouse interaction.
final class EditorController: NSObject, NSLayoutManagerDelegate, NSTextViewDelegate {
    let document: NoteDocument
    let layoutManager = MarkdownLayoutManager()
    let textContainer: NSTextContainer
    private(set) var textView: MarkdownTextView?
    private(set) var scrollView: NSScrollView?
    weak var navigator: EditorNavigator?
    let interactive: Bool
    let suggestions = SuggestionController()

    var mode: EditorMode {
        didSet { if oldValue != mode { modeDidChange() } }
    }

    var theme: EditorTheme { document.styler.theme }
    var model: MarkdownModel { document.model }
    var storage: NSTextStorage { document.storage }

    private var selections: [NSRange] = [NSRange(location: 0, length: 0)]
    private var lastScope: NSRange?
    private(set) var folds = Set<Int>()
    private var foldRanges: [NSRange] = []
    private var hoverFoldLine: Int?
    private(set) var hoverCodeBlock: NSRange?
    private var observers: [NSObjectProtocol] = []
    private var previewPopover: NSPopover?
    private var previewWork: DispatchWorkItem?

    init(document: NoteDocument, mode: EditorMode, interactive: Bool = true, width: CGFloat = 600) {
        self.document = document
        self.mode = mode
        self.interactive = interactive
        self.textContainer = NSTextContainer(size: NSSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        super.init()
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)
        layoutManager.delegate = self
        layoutManager.controller = self
        layoutManager.allowsNonContiguousLayout = false
        layoutManager.usesFontLeading = true
        document.storage.addLayoutManager(layoutManager)
        document.attach(self)
        if interactive { buildViews() }
        suggestions.controller = self
        observers.append(NotificationCenter.default.addObserver(forName: .safireEmbedLoaded, object: nil, queue: .main) { [weak self] _ in
            self?.invalidateEmbeds()
        })
        observers.append(NotificationCenter.default.addObserver(forName: .safireEditorSettingsChanged, object: nil, queue: .main) { [weak self] _ in
            self?.applySettings()
        })
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        document.storage.removeLayoutManager(layoutManager)
        document.detach(self)
    }

    // MARK: View setup

    private func buildViews() {
        textContainer.widthTracksTextView = true
        let tv = MarkdownTextView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), textContainer: textContainer)
        tv.controller = self
        tv.delegate = self
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.smartInsertDeleteEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.drawsBackground = true
        tv.backgroundColor = .textBackgroundColor
        tv.insertionPointColor = Palette.accent
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.linkTextAttributes = [:]
        tv.typingAttributes = document.styler.baseAttributes
        tv.selectedTextAttributes = [.backgroundColor: NSColor.selectedTextBackgroundColor]
        tv.registerForDraggedTypes([.fileURL, .URL, .string, .png, .tiff])
        textView = tv

        let sv = NSScrollView()
        sv.documentView = tv
        sv.hasVerticalScroller = true
        sv.hasHorizontalScroller = false
        sv.autohidesScrollers = true
        sv.drawsBackground = true
        sv.backgroundColor = .textBackgroundColor
        sv.borderType = .noBorder
        sv.scrollerStyle = .overlay
        scrollView = sv
        applySettings()
        modeDidChange()
        if let fm = model.blocks.first, fm.kind == .frontmatter {
            tv.setSelectedRange(NSRange(location: Swift.min(fm.range.max, storage.length), length: 0))
        }
        if document.url != nil && !document.isTransient {
            tv.inlineTitle = document.title
            tv.onTitleCommit = { [weak self] name in
                guard let self else { return }
                self.navigator?.editor(self, renameNoteTo: name)
                self.textView?.inlineTitle = self.document.title
            }
        }
    }

    func applySettings() {
        guard let tv = textView else { return }
        tv.configureTitle()
        tv.isContinuousSpellCheckingEnabled = AppSettings.shared.spellcheck && mode != .reading
        tv.updateInsets()
        invalidateAll()
    }

    // MARK: Document callbacks

    func documentDidEdit(range: NSRange, delta: Int) {
        if !folds.isEmpty {
            let oldEnd = range.max - delta
            var newFolds = Set<Int>()
            for f in folds {
                if f < range.location { newFolds.insert(f) }
                else if f >= oldEnd { newFolds.insert(f + delta) }
            }
            folds = newFolds
            recomputeFoldRanges()
        }
        lastScope = nil
    }

    func documentDidApplyStyles(_ ranges: [NSRange]) {
        recomputeFoldRanges()
        // block-level reveal state may depend on the new structure
        lastScope = nil
        if let tv = textView { selections = tv.selectedRanges.map { $0.rangeValue } }
        suggestions.update()
    }

    func documentDidRestyle() {
        recomputeFoldRanges()
        textView?.typingAttributes = document.styler.baseAttributes
        textView?.configureTitle()
        invalidateAll()
    }

    func invalidateAll() {
        let full = NSRange(location: 0, length: storage.length)
        layoutManager.invalidateGlyphs(forCharacterRange: full, changeInLength: 0, actualCharacterRange: nil)
        layoutManager.invalidateLayout(forCharacterRange: full, actualCharacterRange: nil)
        textView?.needsDisplay = true
    }

    private func invalidate(_ r: NSRange) {
        let len = storage.length
        let loc = Swift.min(r.location, len)
        let rr = NSRange(location: loc, length: Swift.min(r.length, len - loc))
        layoutManager.invalidateGlyphs(forCharacterRange: rr, changeInLength: 0, actualCharacterRange: nil)
        layoutManager.invalidateLayout(forCharacterRange: rr, actualCharacterRange: nil)
        if let tv = textView {
            let gr = layoutManager.glyphRange(forCharacterRange: rr, actualCharacterRange: nil)
            var rect = layoutManager.boundingRect(forGlyphRange: gr, in: textContainer)
            rect.origin.x = 0
            rect.size.width = tv.bounds.width
            rect = rect.offsetBy(dx: 0, dy: tv.textContainerOrigin.y).insetBy(dx: 0, dy: -40)
            tv.setNeedsDisplay(rect)
            tv.needsDisplay = true
        }
    }

    private func invalidateEmbeds() {
        for b in model.blocks where b.widgets.contains(where: { if case .embed = $0.kind { return true }; return false }) {
            invalidate(b.range)
        }
    }

    private func modeDidChange() {
        if let tv = textView {
            tv.isEditable = mode != .reading
            tv.isContinuousSpellCheckingEnabled = AppSettings.shared.spellcheck && mode != .reading
        }
        suggestions.close()
        invalidateAll()
    }

    // MARK: Reveal logic

    func isRevealed(_ reveal: NSRange?, strict: Bool) -> Bool {
        switch mode {
        case .source: return true
        case .reading: return false
        case .live: break
        }
        guard let reveal, interactive else { return false }
        // A range ending with a line break does not reach the next line's start.
        let len = storage.length
        let endsWithBreak = reveal.length > 0 && reveal.max <= len && reveal.max > 0 && document.nsText.character(at: reveal.max - 1) == 10
        for sel in selections {
            if strict {
                if sel.location > reveal.location && sel.max < reveal.max { return true }
            } else if endsWithBreak {
                if sel.location < reveal.max && sel.max >= reveal.location { return true }
            } else if reveal.touches(sel) {
                return true
            }
        }
        return false
    }

    @inline(__always) func isRevealed(_ c: Conceal) -> Bool {
        if c.readingOnly { return mode != .reading }
        return isRevealed(c.reveal, strict: c.strict)
    }
    @inline(__always) func isRevealed(_ w: Widget) -> Bool { isRevealed(w.reveal, strict: w.strict) }

    private func revealScope(for sels: [NSRange]) -> NSRange? {
        let ns = document.nsText
        guard ns.length > 0 else { return nil }
        var scope: NSRange?
        for sel in sels {
            let loc = Swift.min(sel.location, ns.length)
            let r = NSRange(location: loc, length: Swift.min(sel.length, ns.length - loc))
            var s = ns.paragraphRange(for: r)
            if loc == ns.length, loc > 0 { s = s.union(ns.paragraphRange(for: NSRange(location: loc - 1, length: 0))) }
            // include the previous line end when the caret sits at a line start (touch semantics)
            if loc > 0 { s = s.union(NSRange(location: loc - 1, length: 1)) }
            for b in model.blocks(intersecting: s) where b.isRevealScopeBlock { s = s.union(b.range) }
            // embed lines and multi-line elements in the same block
            scope = scope.map { $0.union(s) } ?? s
        }
        return scope
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard let tv = textView else { return }
        let new = tv.selectedRanges.map { $0.rangeValue }
        let newScope = revealScope(for: new)
        let oldScope = lastScope
        selections = new
        lastScope = newScope
        if mode == .live {
            if let o = oldScope { invalidate(o) }
            if let n = newScope, n != oldScope { invalidate(n) }
        }
        suggestions.update()
        navigator?.editorDidChangeSelection(self)
    }

    func textView(_ textView: NSTextView, willChangeSelectionFromCharacterRanges oldSelectedCharRanges: [NSValue],
                  toCharacterRanges newSelectedCharRanges: [NSValue]) -> [NSValue] {
        guard !foldRanges.isEmpty, newSelectedCharRanges.count == 1 else { return newSelectedCharRanges }
        let new = newSelectedCharRanges[0].rangeValue
        guard new.length == 0, let fold = foldRanges.first(where: { new.location > $0.location && new.location <= $0.max }) else {
            return newSelectedCharRanges
        }
        let old = oldSelectedCharRanges.first?.rangeValue.location ?? 0
        let target = new.location >= old ? Swift.min(fold.max + 1, storage.length) : Swift.max(0, fold.location - 1)
        return [NSValue(range: NSRange(location: target, length: 0))]
    }

    func undoManager(for view: NSTextView) -> UndoManager? { document.undoManager }

    func textDidBeginEditing(_ notification: Notification) {
        navigator?.editorDidBecomeActive(self)
    }

    // MARK: Folding

    func recomputeFoldRanges() {
        var ranges: [NSRange] = []
        let len = storage.length
        let ns = document.nsText
        for f in folds {
            guard let r = foldRange(forLineAt: f, length: len) else { continue }
            var rr = r
            // keep the final line break so the following line starts a new paragraph
            if rr.length > 0, rr.max <= ns.length, rr.max > 0, ns.character(at: rr.max - 1) == 10 { rr.length -= 1 }
            if rr.length > 0 { ranges.append(rr) }
        }
        ranges.sort { $0.location < $1.location }
        // merge nested/overlapping folds so lookups can binary-search
        var merged: [NSRange] = []
        for r in ranges {
            if let last = merged.last, r.location <= last.max {
                merged[merged.count - 1] = NSRange(location: last.location, length: Swift.max(last.max, r.max) - last.location)
            } else {
                merged.append(r)
            }
        }
        foldRanges = merged
    }

    func foldRange(forLineAt lineStart: Int, length: Int) -> NSRange? {
        guard let bi = model.blockIndex(containing: lineStart) else { return nil }
        let b = model.blocks[bi]
        if b.heading != nil && AppSettings.shared.foldHeading {
            return model.headingFoldRange(forHeadingAt: lineStart, textLength: length)
        }
        if AppSettings.shared.foldIndent, let li = b.lineIndex(containing: lineStart), let item = b.lines[li].list {
            var end = b.lines[li].fullRange.max
            var j = li + 1
            while j < b.lines.count {
                let l = b.lines[j]
                if let other = l.list, other.level <= item.level { break }
                end = l.fullRange.max
                j += 1
            }
            if end > b.lines[li].fullRange.max {
                return NSRange(location: b.lines[li].fullRange.max, length: end - b.lines[li].fullRange.max)
            }
        }
        return nil
    }

    func isFoldable(lineAt lineStart: Int) -> Bool { foldRange(forLineAt: lineStart, length: storage.length) != nil }

    func toggleFold(lineAt lineStart: Int) {
        let affected = foldRange(forLineAt: lineStart, length: storage.length)
        if folds.contains(lineStart) { folds.remove(lineStart) } else if affected != nil { folds.insert(lineStart) }
        recomputeFoldRanges()
        if let a = affected { invalidate(a.union(NSRange(location: lineStart, length: 0))) }
        if let tv = textView, let fold = foldRanges.first(where: { $0.contains(index: tv.selectedRange().location) }) {
            tv.setSelectedRange(NSRange(location: Swift.max(0, fold.location - 1), length: 0))
        }
        textView?.needsDisplay = true
    }

    func setAllFolds(_ folded: Bool) {
        if folded {
            var set = Set<Int>()
            for b in model.blocks {
                if b.heading != nil, let first = b.lines.first, isFoldable(lineAt: first.range.location) { set.insert(first.range.location) }
                if b.kind == .list { for l in b.lines where l.list != nil && isFoldable(lineAt: l.range.location) { set.insert(l.range.location) } }
            }
            folds = set
        } else {
            folds.removeAll()
        }
        recomputeFoldRanges()
        invalidateAll()
        if let tv = textView, let fold = foldRanges.first(where: { $0.contains(index: tv.selectedRange().location) }) {
            tv.setSelectedRange(NSRange(location: Swift.max(0, fold.location - 1), length: 0))
        }
    }

    /// Fold/unfold the section that contains the caret.
    func toggleFoldAtCursor() {
        guard let tv = textView else { return }
        let loc = tv.selectedRange().location
        // nearest foldable line at or above the caret
        var best: Int?
        for b in model.blocks where b.range.location <= loc {
            if b.heading != nil, let first = b.lines.first, isFoldable(lineAt: first.range.location) { best = first.range.location }
        }
        if let b = model.block(containing: loc), let li = b.lineIndex(containing: loc), b.lines[li].list != nil, isFoldable(lineAt: b.lines[li].range.location) {
            best = b.lines[li].range.location
        }
        if let best { toggleFold(lineAt: best) }
    }

    @inline(__always) private func inFold(_ c: Int) -> Bool {
        guard !foldRanges.isEmpty else { return false }
        var lo = 0, hi = foldRanges.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let r = foldRanges[mid]
            if c < r.location { hi = mid - 1 } else if c >= r.max { lo = mid + 1 } else { return true }
        }
        return false
    }

    // MARK: NSLayoutManagerDelegate — concealment

    func layoutManager(_ layoutManager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
                       properties props: UnsafePointer<NSLayoutManager.GlyphProperty>, characterIndexes charIndexes: UnsafePointer<Int>,
                       font aFont: NSFont, forGlyphRange glyphRange: NSRange) -> Int {
        let count = glyphRange.length
        guard count > 0 else { return 0 }
        if mode == .source && foldRanges.isEmpty { return 0 }
        var newProps: UnsafeMutablePointer<NSLayoutManager.GlyphProperty>?
        let blocks = model.blocks
        var bi = model.blockIndex(containing: charIndexes[0]) ?? 0
        var ci = 0
        for i in 0..<count {
            let c = charIndexes[i]
            var prop = props[i]
            if inFold(c) {
                prop = .null
            } else if mode != .source, !blocks.isEmpty {
                while bi + 1 < blocks.count && c >= blocks[bi].range.max { bi += 1; ci = 0 }
                let b = blocks[bi]
                let cs = b.conceals
                while ci < cs.count && cs[ci].range.max <= c { ci += 1 }
                if ci < cs.count, cs[ci].range.contains(index: c) {
                    let cc = cs[ci]
                    if !isRevealed(cc) {
                        switch cc.action {
                        case .hide: prop = .null
                        case .space: prop = c == cc.range.location ? .controlCharacter : .null
                        }
                    }
                }
            }
            if prop != props[i] {
                if newProps == nil {
                    newProps = UnsafeMutablePointer<NSLayoutManager.GlyphProperty>.allocate(capacity: count)
                    newProps!.initialize(from: props, count: count)
                }
                newProps![i] = prop
            }
        }
        guard let np = newProps else { return 0 }
        layoutManager.setGlyphs(glyphs, properties: np, characterIndexes: charIndexes, font: aFont, forGlyphRange: glyphRange)
        np.deallocate()
        return count
    }

    private func spaceWidth(at c: Int) -> CGFloat? {
        guard mode != .source, !inFold(c), let b = model.block(containing: c), let cc = b.conceal(at: c),
              cc.range.location == c, case .space(let w) = cc.action, !isRevealed(cc) else { return nil }
        return w
    }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldUse action: NSLayoutManager.ControlCharacterAction,
                       forControlCharacterAt charIndex: Int) -> NSLayoutManager.ControlCharacterAction {
        if spaceWidth(at: charIndex) != nil { return .whitespace }
        return action
    }

    func layoutManager(_ layoutManager: NSLayoutManager, boundingBoxForControlGlyphAt glyphIndex: Int, for textContainer: NSTextContainer,
                       proposedLineFragment proposedRect: NSRect, glyphPosition: NSPoint, characterIndex charIndex: Int) -> NSRect {
        let w = spaceWidth(at: charIndex) ?? 0
        return NSRect(x: glyphPosition.x, y: glyphPosition.y, width: w, height: 0)
    }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
                       lineFragmentUsedRect: UnsafeMutablePointer<NSRect>, baselineOffset: UnsafeMutablePointer<CGFloat>,
                       in textContainer: NSTextContainer, forGlyphRange glyphRange: NSRange) -> Bool {
        let cr = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        guard cr.length > 0 else { return false }
        if inFold(cr.location) && (cr.length == 1 || inFold(cr.max - 1) || foldRanges.contains(where: { $0.max == cr.max - 1 })) {
            lineFragmentRect.pointee.size.height = 0
            lineFragmentUsedRect.pointee.size.height = 0
            baselineOffset.pointee = 0
            return true
        }
        guard mode != .source, let b = model.block(containing: cr.location), let line = b.line(containing: cr.location) else { return false }
        if mode == .reading && line.readingHidden {
            lineFragmentRect.pointee.size.height = 0
            lineFragmentUsedRect.pointee.size.height = 0
            baselineOffset.pointee = 0
            return true
        }
        var rect = lineFragmentRect.pointee
        var used = lineFragmentUsedRect.pointee
        var base = baselineOffset.pointee
        let first = cr.location <= line.range.location
        let last = cr.max >= line.range.max
        var changed = false

        if let h = line.concealedHeight, !isRevealed(line.concealReveal, strict: false) {
            rect.size.height = h
            used.size.height = h
            base = Swift.min(base, h)
            changed = true
        } else if let embed = line.embed {
            let size = embedSize(embed, line: line)
            if size.height > 0 {
                let revealed = isRevealed(line.range, strict: false)
                if !revealed {
                    rect.size.height = size.height + 10
                    used.size.height = size.height + 10
                    base = 0
                } else if last {
                    rect.size.height += size.height + 10
                    used.size.height += size.height + 10
                }
                changed = true
            }
        } else {
            if first && line.padTop > 0 {
                rect.size.height += line.padTop
                used.size.height += line.padTop
                base += line.padTop
                changed = true
            }
            if last && line.padBottom > 0 {
                rect.size.height += line.padBottom
                used.size.height += line.padBottom
                changed = true
            }
        }
        if changed {
            lineFragmentRect.pointee = rect
            lineFragmentUsedRect.pointee = used
            baselineOffset.pointee = base
        }
        return changed
    }

    // MARK: Embeds

    var embedMaxWidth: CGFloat { Swift.max(100, textContainer.size.width - 4) }

    func embedIndent(_ line: MDLine) -> CGFloat {
        guard line.range.location < storage.length,
              let ps = storage.attribute(.paragraphStyle, at: line.range.location, effectiveRange: nil) as? NSParagraphStyle else { return 0 }
        return ps.firstLineHeadIndent
    }

    func embedSize(_ e: EmbedInfo, line: MDLine) -> CGSize {
        let indent = embedIndent(line)
        return EmbedProvider.shared.size(for: e, source: document.url, vault: document.vault, maxWidth: Swift.max(100, embedMaxWidth - indent * 2))
    }

    // MARK: Geometry helpers

    struct GlyphBox {
        var x: CGFloat
        var baseline: CGFloat
        var fragment: NSRect
        var width: CGFloat
    }

    func glyphBox(charIndex c: Int, origin: NSPoint) -> GlyphBox? {
        let len = storage.length
        guard len > 0, c >= 0, c < len else { return nil }
        var g = layoutManager.glyphIndexForCharacter(at: c)
        guard g < layoutManager.numberOfGlyphs else { return nil }
        // hidden (null) glyphs have no position: use the next visible glyph
        while g + 1 < layoutManager.numberOfGlyphs && layoutManager.propertyForGlyph(at: g) == .null { g += 1 }
        var effective = NSRange()
        let frag = layoutManager.lineFragmentRect(forGlyphAt: g, effectiveRange: &effective)
        let loc = layoutManager.location(forGlyphAt: g)
        var width: CGFloat = 0
        let next = g + 1
        if next < effective.max {
            width = layoutManager.location(forGlyphAt: next).x - loc.x
        } else {
            width = layoutManager.lineFragmentUsedRect(forGlyphAt: g, effectiveRange: nil).maxX - loc.x
        }
        return GlyphBox(x: origin.x + frag.minX + loc.x, baseline: origin.y + frag.minY + loc.y,
                        fragment: frag.offsetBy(dx: origin.x, dy: origin.y), width: width)
    }

    /// First/last glyph in `gr` that takes part in layout (null glyphs have no line fragment).
    private func visibleGlyph(in gr: NSRange, fromEnd: Bool) -> Int? {
        guard gr.length > 0 else { return nil }
        if fromEnd {
            var g = gr.max - 1
            while g >= gr.location {
                if layoutManager.propertyForGlyph(at: g) != .null { return g }
                g -= 1
            }
        } else {
            var g = gr.location
            while g < gr.max {
                if layoutManager.propertyForGlyph(at: g) != .null { return g }
                g += 1
            }
        }
        return nil
    }

    func linesRect(_ r: NSRange, origin: NSPoint) -> NSRect? {
        let len = storage.length
        guard len > 0, r.location < len else { return nil }
        let rr = NSRange(location: r.location, length: Swift.max(1, Swift.min(r.length, len - r.location)))
        let gr = layoutManager.glyphRange(forCharacterRange: rr, actualCharacterRange: nil)
        guard let ga = visibleGlyph(in: gr, fromEnd: false), let gb = visibleGlyph(in: gr, fromEnd: true) else { return nil }
        let a = layoutManager.lineFragmentRect(forGlyphAt: ga, effectiveRange: nil)
        let b = layoutManager.lineFragmentRect(forGlyphAt: gb, effectiveRange: nil)
        return a.union(b).offsetBy(dx: origin.x, dy: origin.y)
    }

    /// Fragment rect of a whole line (uses its line break glyph when the text is hidden).
    func lineRect(_ l: MDLine, origin: NSPoint) -> NSRect? {
        linesRect(l.fullRange.length > 0 ? l.fullRange : l.range, origin: origin)
    }

    private func charRange(_ glyphRange: NSRange) -> NSRange {
        layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
    }

    private var containerWidth: CGFloat { textContainer.size.width }

    // MARK: Drawing — block backgrounds

    func drawBlockBackgrounds(glyphRange: NSRange, origin: NSPoint) {
        let cr = charRange(glyphRange)
        for b in model.blocks(intersecting: cr) {
            if inFold(b.range.location) { continue }
            switch b.kind {
            case .code:
                guard let r = linesRect(b.range, origin: origin) else { continue }
                Palette.codeBackground.setFill()
                NSBezierPath(roundedRect: NSRect(x: origin.x, y: r.minY, width: containerWidth, height: r.height), xRadius: 6, yRadius: 6).fill()
            case .math:
                guard mode != .source, let r = linesRect(b.range, origin: origin) else { continue }
                Palette.codeBackground.withAlphaComponent(0.5).setFill()
                NSBezierPath(roundedRect: NSRect(x: origin.x, y: r.minY, width: containerWidth, height: r.height), xRadius: 6, yRadius: 6).fill()
            case .callout:
                guard mode != .source, let c = b.callout, let r = linesRect(b.range, origin: origin) else { continue }
                let info = CalloutStyle.info(for: c.type)
                info.color.withAlphaComponent(0.1).setFill()
                let box = NSRect(x: origin.x, y: r.minY, width: containerWidth, height: r.height - 2)
                NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
                drawNestedCallouts(b, origin: origin, symmetric: true)
                drawNestedQuoteBars(b, calloutDepth: c.depth, origin: origin, cr: cr)
            case .quote:
                guard mode != .source else { continue }
                drawNestedCallouts(b, origin: origin, symmetric: false)
                drawNestedQuoteBars(b, calloutDepth: 0, origin: origin, cr: cr)
            case .table:
                guard mode != .source else { continue }
                drawTable(b, origin: origin)
            case .frontmatter:
                guard mode != .source, AppSettings.shared.propertiesDisplay == .visible, let r = linesRect(b.range, origin: origin) else { continue }
                let box = NSRect(x: origin.x, y: r.minY, width: containerWidth, height: r.height).insetBy(dx: 0.5, dy: 0.5)
                if isRevealed(b.range, strict: false) {
                    Palette.codeBackground.setFill()
                    NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
                } else {
                    Palette.border.setStroke()
                    let p = NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6)
                    p.lineWidth = 1
                    p.stroke()
                }
            case .list:
                guard mode != .source, AppSettings.shared.showIndentGuides else { continue }
                drawListGuides(b, origin: origin, cr: cr)
            default:
                break
            }
        }
    }

    private func drawNestedCallouts(_ b: MDBlock, origin: NSPoint, symmetric: Bool) {
        for n in b.nested {
            let first = b.lines[n.first], last = b.lines[n.last]
            guard let r = linesRect(NSRange(location: first.fullRange.location, length: last.fullRange.max - first.fullRange.location), origin: origin), r.height > 1 else { continue }
            let info = CalloutStyle.info(for: n.info.type)
            info.color.withAlphaComponent(0.12).setFill()
            let w = containerWidth - n.x - (symmetric ? n.x : 0)
            NSBezierPath(roundedRect: NSRect(x: origin.x + n.x, y: r.minY, width: w, height: r.height - 2), xRadius: 5, yRadius: 5).fill()
        }
    }

    private func drawNestedQuoteBars(_ b: MDBlock, calloutDepth: Int, origin: NSPoint, cr: NSRange) {
        Palette.quoteBar.setFill()
        let x0: CGFloat = calloutDepth > 0 ? theme.calloutPad : 0
        for (k, l) in b.lines.enumerated() where l.fullRange.max >= cr.location && l.fullRange.location <= cr.max {
            if b.nested.contains(where: { k >= $0.first && k <= $0.last }) || inFold(l.range.location) { continue }
            let bars = l.quoteDepth - calloutDepth
            guard bars > 0 else { continue }
            if let h = l.concealedHeight, h == 0, !isRevealed(l.concealReveal, strict: false) { continue }
            guard let r = lineRect(l, origin: origin) else { continue }
            for d in 0..<bars {
                let x = origin.x + x0 + CGFloat(d) * theme.quoteIndent
                NSRect(x: x, y: r.minY, width: 2.5, height: r.height).fill()
            }
        }
    }

    private func drawListGuides(_ b: MDBlock, origin: NSPoint, cr: NSRange) {
        Palette.border.setFill()
        var level = 0
        for l in b.lines {
            if let li = l.list { level = li.level }
            guard level > 0, l.fullRange.max >= cr.location, l.fullRange.location <= cr.max, !inFold(l.range.location) else { continue }
            guard let r = lineRect(l, origin: origin), r.height > 0 else { continue }
            let lvl = l.list?.level ?? level + 0
            for k in 0..<lvl {
                let x = origin.x + CGFloat(k) * theme.indentWidth + theme.bulletWidth * 0.4
                NSRect(x: x.rounded() + 0.5, y: r.minY, width: 1, height: r.height).fill()
            }
        }
    }

    private func drawTable(_ b: MDBlock, origin: NSPoint) {
        guard let t = b.table, !t.columnWidths.isEmpty else { return }
        let pad = theme.tablePad
        var rows: [(NSRect, TableRowKind)] = []
        for row in t.rows {
            let l = b.lines[row.lineIndex]
            if row.kind == .delimiter && !isRevealed(l.concealReveal, strict: false) { continue }
            guard let r = lineRect(l, origin: origin) else { continue }
            rows.append((r, row.kind))
        }
        guard let first = rows.first, let last = rows.last else { return }
        var bounds: [CGFloat] = [0]
        for w in t.columnWidths { bounds.append(bounds.last! + w + 2 * pad) }
        let width = Swift.min(bounds.last!, containerWidth)
        let x0 = origin.x
        let tableRect = NSRect(x: x0, y: first.0.minY, width: width, height: last.0.maxY - first.0.minY).insetBy(dx: 0.5, dy: 0.5)
        let outline = NSBezierPath(roundedRect: tableRect, xRadius: 5, yRadius: 5)
        NSGraphicsContext.saveGraphicsState()
        outline.addClip()
        if first.1 == .header {
            Palette.tableHeader.setFill()
            NSRect(x: x0, y: first.0.minY, width: width, height: first.0.height).fill()
        }
        Palette.border.setFill()
        for (r, _) in rows.dropFirst() {
            NSRect(x: x0, y: r.minY.rounded() - 0.5, width: width, height: 1).fill()
        }
        for bx in bounds.dropFirst().dropLast() where bx < width {
            NSRect(x: (x0 + bx).rounded() - 0.5, y: tableRect.minY, width: 1, height: tableRect.height).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        Palette.border.setStroke()
        outline.lineWidth = 1
        outline.stroke()
    }

    // MARK: Drawing — inline backgrounds

    func drawInlineBackgrounds(glyphRange: NSRange, origin: NSPoint) {
        guard mode != .source || true else { return }
        let cr = charRange(glyphRange)
        guard cr.length > 0 else { return }
        storage.enumerateAttributes(in: cr, options: []) { attrs, r, _ in
            let isCode = attrs[.mdInlineCode] != nil
            let isTag = attrs[.mdTag] != nil
            let highlight = attrs[.mdHighlight] as? NSColor
            guard isCode || isTag || highlight != nil, !inFold(r.location) else { return }
            let font = (attrs[.font] as? NSFont) ?? theme.textFont
            if let highlight {
                drawPill(r, font: font, origin: origin, color: highlight, tag: false, padX: 1, radius: 3)
            } else {
                drawPill(r, font: font, origin: origin, color: isCode ? Palette.inlineCodeBackground : Palette.tagBackground, tag: isTag)
            }
        }
    }

    private func drawPill(_ r: NSRange, font: NSFont, origin: NSPoint, color: NSColor, tag: Bool, padX customPad: CGFloat? = nil, radius customRadius: CGFloat? = nil) {
        let gr = layoutManager.glyphRange(forCharacterRange: r, actualCharacterRange: nil)
        guard gr.length > 0 else { return }
        var g = gr.location
        while g < gr.max {
            var lineRange = NSRange()
            let frag = layoutManager.lineFragmentRect(forGlyphAt: g, effectiveRange: &lineRange)
            let segEnd = Swift.min(gr.max, lineRange.max)
            let seg = NSRange(location: g, length: segEnd - g)
            let startX = layoutManager.location(forGlyphAt: seg.location).x
            var endX: CGFloat
            if seg.max < lineRange.max {
                endX = layoutManager.location(forGlyphAt: seg.max).x
            } else {
                endX = layoutManager.boundingRect(forGlyphRange: NSRange(location: seg.max - 1, length: 1), in: textContainer).maxX
            }
            let baseline = frag.minY + layoutManager.location(forGlyphAt: seg.location).y
            if tag && seg.max <= gr.max && segEnd == gr.max { endX -= 3 }
            if endX > startX {
                let padX: CGFloat = customPad ?? 3
                let top = baseline - font.ascender - 1.5
                let height = font.ascender - font.descender + 3
                let rect = NSRect(x: origin.x + frag.minX + startX - padX, y: origin.y + top, width: endX - startX + 2 * padX, height: height)
                color.setFill()
                let radius = customRadius ?? (tag ? height / 2 : 4)
                NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            }
            g = segEnd
        }
    }

    // MARK: Drawing — widgets

    func drawWidgets(glyphRange: NSRange, origin: NSPoint) {
        let cr = charRange(glyphRange)
        if mode != .source {
            for b in model.blocks(intersecting: cr) {
                for w in b.widgets {
                    guard w.range.max >= cr.location, w.range.location <= cr.max else { continue }
                    if inFold(w.range.location) { continue }
                    if case .codeHeader(let lang, let block) = w.kind {
                        drawCodeHeader(lang: lang, block: block, origin: origin)
                        continue
                    }
                    if case .embed(let e) = w.kind {
                        drawEmbed(e, origin: origin)
                        continue
                    }
                    if isRevealed(w) { continue }
                    switch w.kind {
                    case .bullet:
                        drawBullet(w, origin: origin)
                    case .checkbox(let state):
                        drawCheckbox(w, state: state, origin: origin)
                    case .calloutHeader(let type, let title):
                        drawCalloutHeader(w, block: b, type: type, title: title, origin: origin)
                    case .horizontalRule:
                        if let l = b.line(containing: w.range.location), let r = lineRect(l, origin: origin) {
                            Palette.border.setFill()
                            NSRect(x: origin.x, y: (r.minY + (r.height - theme.lineSpacing) / 2).rounded(), width: containerWidth, height: 1).fill()
                        }
                    case .math(let rendered):
                        if let box = glyphBox(charIndex: w.range.location, origin: origin) {
                            let f = (rendered.length > 0 ? rendered.attribute(.font, at: 0, effectiveRange: nil) as? NSFont : nil) ?? theme.textFont
                            rendered.draw(at: NSPoint(x: box.x + 1, y: box.baseline - f.ascender))
                        }
                    case .propertiesHeader:
                        if let l = b.line(containing: w.range.location), let r = lineRect(l, origin: origin) {
                            let font = NSFont.systemFont(ofSize: theme.fontSize * 0.8, weight: .semibold)
                            let s = NSAttributedString(string: "Properties", attributes: [.font: font, .foregroundColor: Palette.muted])
                            s.draw(at: NSPoint(x: origin.x + theme.calloutPad, y: r.minY + (r.height - font.lineHeight) / 2 + 2))
                        }
                    default: break
                    }
                }
            }
        }
        drawFoldMarkers(cr: cr, origin: origin)
    }

    private func drawBullet(_ w: Widget, origin: NSPoint) {
        guard let box = glyphBox(charIndex: w.range.location, origin: origin) else { return }
        let font = theme.textFont
        let d: CGFloat = (theme.fontSize * 0.34).rounded()
        let cx = box.x + theme.bulletWidth * 0.4
        let cy = box.baseline - font.xHeight / 2
        Palette.muted.setFill()
        NSBezierPath(ovalIn: NSRect(x: cx - d / 2, y: cy - d / 2, width: d, height: d)).fill()
    }

    func checkboxRect(_ w: Widget, origin: NSPoint) -> NSRect? {
        guard let box = glyphBox(charIndex: w.range.location, origin: origin) else { return nil }
        let size = (theme.fontSize * 0.95).rounded()
        let cy = box.baseline - theme.textFont.capHeight / 2
        return NSRect(x: box.x + 1, y: (cy - size / 2).rounded(), width: size, height: size)
    }

    private func drawCheckbox(_ w: Widget, state: unichar, origin: NSPoint) {
        guard let rect = checkboxRect(w, origin: origin) else { return }
        let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        if state == 32 {
            Palette.checkboxBorder.setStroke()
            path.lineWidth = 1.2
            path.stroke()
            return
        }
        Palette.accent.setFill()
        path.fill()
        NSColor.white.setStroke()
        let p = NSBezierPath()
        p.lineWidth = 1.8
        p.lineCapStyle = .round
        p.lineJoinStyle = .round
        let r = rect.insetBy(dx: rect.width * 0.24, dy: rect.height * 0.26)
        switch state {
        case 45: // "-" cancelled
            p.move(to: NSPoint(x: r.minX, y: r.midY))
            p.line(to: NSPoint(x: r.maxX, y: r.midY))
        case 47: // "/" in progress
            Palette.accent.withAlphaComponent(0.25).setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4).fill()
            p.move(to: NSPoint(x: r.minX, y: r.maxY))
            p.line(to: NSPoint(x: r.maxX, y: r.minY))
            Palette.accent.setStroke()
        case 62, 60: // > <
            p.move(to: NSPoint(x: r.minX + 1, y: r.minY))
            p.line(to: NSPoint(x: r.maxX, y: r.midY))
            p.line(to: NSPoint(x: r.minX + 1, y: r.maxY))
        case 33, 63: // ! ?
            let s = NSAttributedString(string: state == 33 ? "!" : "?", attributes: [.font: NSFont.boldSystemFont(ofSize: rect.height * 0.8), .foregroundColor: NSColor.white])
            let sz = s.size()
            s.draw(at: NSPoint(x: rect.midX - sz.width / 2, y: rect.midY - sz.height / 2))
            return
        default:
            p.move(to: NSPoint(x: r.minX, y: r.midY))
            p.line(to: NSPoint(x: r.minX + r.width * 0.38, y: r.maxY))
            p.line(to: NSPoint(x: r.maxX, y: r.minY))
        }
        p.stroke()
    }

    func calloutInfo(for w: Widget, in b: MDBlock) -> CalloutInfo? {
        if let c = b.callout, c.markerRange == w.range { return c }
        return b.nested.first { $0.info.markerRange == w.range }?.info
    }

    func calloutChevronRect(_ w: Widget, block b: MDBlock, title: String?, origin: NSPoint) -> NSRect? {
        guard let c = calloutInfo(for: w, in: b), c.fold != nil, let box = glyphBox(charIndex: w.range.location, origin: origin) else { return nil }
        var x: CGFloat
        if let title {
            let titleFont = theme.textFont.adding(.bold)
            x = box.x + theme.fontSize * 1.6 + NSAttributedString(string: title, attributes: [.font: titleFont]).size().width + 6
        } else {
            let used = layoutManager.lineFragmentUsedRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: w.range.location), effectiveRange: nil)
            x = origin.x + used.maxX + 6
        }
        let size = theme.fontSize * 0.8
        return NSRect(x: x, y: box.baseline - theme.textFont.capHeight / 2 - size / 2, width: size, height: size)
    }

    private func drawCalloutHeader(_ w: Widget, block b: MDBlock, type: String, title: String?, origin: NSPoint) {
        guard let box = glyphBox(charIndex: w.range.location, origin: origin) else { return }
        let info = CalloutStyle.info(for: type)
        let iconSize = theme.fontSize * 0.95
        let cy = box.baseline - theme.textFont.capHeight / 2
        let config = NSImage.SymbolConfiguration(pointSize: iconSize, weight: .semibold).applying(.init(paletteColors: [info.color]))
        if let img = NSImage(systemSymbolName: info.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config) {
            let s = img.size
            img.draw(in: NSRect(x: box.x, y: cy - s.height / 2, width: s.width, height: s.height), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let titleFont = theme.textFont.adding(.bold)
        if let title {
            let s = NSAttributedString(string: title, attributes: [.font: titleFont, .foregroundColor: info.color])
            s.draw(at: NSPoint(x: box.x + theme.fontSize * 1.6, y: box.baseline - titleFont.ascender))
        }
        if let rect = calloutChevronRect(w, block: b, title: title, origin: origin), let c = calloutInfo(for: w, in: b) {
            let collapsed = c.fold == 45 && !isRevealed(b.range, strict: false)
            let name = collapsed ? "chevron.right" : "chevron.down"
            let cfg = NSImage.SymbolConfiguration(pointSize: rect.height * 0.8, weight: .semibold).applying(.init(paletteColors: [info.color]))
            if let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
                let s = img.size
                img.draw(in: NSRect(x: rect.minX, y: rect.midY - s.height / 2, width: s.width, height: s.height), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
        }
    }

    func codeCopyRect(block: NSRange, origin: NSPoint) -> NSRect? {
        guard let l = model.line(containing: block.location), let first = lineRect(l, origin: origin) else { return nil }
        let size: CGFloat = 22
        return NSRect(x: origin.x + containerWidth - size - 6, y: first.minY + 4, width: size, height: size)
    }

    private func drawCodeHeader(lang: String, block: NSRange, origin: NSPoint) {
        guard let l = model.line(containing: block.location), let first = lineRect(l, origin: origin) else { return }
        let hovering = hoverCodeBlock == block
        var right = origin.x + containerWidth - 10
        if hovering, let rect = codeCopyRect(block: block, origin: origin) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular).applying(.init(paletteColors: [Palette.muted]))
            if let img = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy")?.withSymbolConfiguration(cfg) {
                let s = img.size
                img.draw(in: NSRect(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2, width: s.width, height: s.height), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            right = rect.minX - 4
        }
        guard !lang.isEmpty, mode != .source else { return }
        let font = NSFont.monospacedSystemFont(ofSize: theme.fontSize * 0.7, weight: .regular)
        let s = NSAttributedString(string: lang, attributes: [.font: font, .foregroundColor: Palette.faint])
        let sz = s.size()
        let revealed = isRevealed(block, strict: false)
        let y = revealed ? first.minY + (first.height - theme.lineSpacing - sz.height) / 2 : first.minY + 4
        s.draw(at: NSPoint(x: right - sz.width, y: y))
    }

    private func drawEmbed(_ e: EmbedInfo, origin: NSPoint) {
        guard let line = model.line(containing: e.range.location) else { return }
        let size = embedSize(e, line: line)
        guard size.height > 0 else { return }
        guard let r = lineRect(line, origin: origin) else { return }
        let indent = embedIndent(line)
        let rect = NSRect(x: origin.x + indent, y: r.maxY - size.height - 6, width: size.width, height: size.height)
        EmbedProvider.shared.draw(e, source: document.url, vault: document.vault, in: rect, maxWidth: embedMaxWidth)
    }

    // MARK: Folding markers

    private func foldLines(in cr: NSRange) -> [Int] {
        var out: [Int] = []
        for b in model.blocks(intersecting: cr) {
            if b.heading != nil, let l = b.lines.first { out.append(l.range.location) }
            if b.kind == .list { for l in b.lines where l.list != nil { out.append(l.range.location) } }
        }
        return out
    }

    func foldMarkerRect(lineStart: Int, origin: NSPoint) -> NSRect? {
        guard let box = glyphBox(charIndex: lineStart, origin: origin) else { return nil }
        let font = (storage.attribute(.font, at: lineStart, effectiveRange: nil) as? NSFont) ?? theme.textFont
        let size: CGFloat = 14
        let cy = box.baseline - font.capHeight / 2
        let x = box.fragment.minX - 20
        return NSRect(x: x, y: cy - size / 2, width: size, height: size)
    }

    private func drawFoldMarkers(cr: NSRange, origin: NSPoint) {
        guard interactive, mode != .source || true else { return }
        for start in foldLines(in: cr) where !inFold(start) {
            let folded = folds.contains(start)
            guard folded || hoverFoldLine == start else { continue }
            guard isFoldable(lineAt: start) || folded, let rect = foldMarkerRect(lineStart: start, origin: origin) else { continue }
            let cfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .bold).applying(.init(paletteColors: [Palette.muted]))
            if let img = NSImage(systemSymbolName: folded ? "chevron.right" : "chevron.down", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
                let s = img.size
                img.draw(in: NSRect(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2, width: s.width, height: s.height), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            if folded, let line = model.line(containing: start) {
                let g = layoutManager.glyphIndexForCharacter(at: Swift.max(line.range.location, line.range.max - 1))
                let used = layoutManager.lineFragmentUsedRect(forGlyphAt: g, effectiveRange: nil).offsetBy(dx: origin.x, dy: origin.y)
                let font = NSFont.systemFont(ofSize: theme.fontSize * 0.75, weight: .bold)
                let pill = NSRect(x: used.maxX + 8, y: rect.midY - 8, width: 26, height: 16)
                Palette.foldIndicator.setFill()
                NSBezierPath(roundedRect: pill, xRadius: 5, yRadius: 5).fill()
                let s = NSAttributedString(string: "…", attributes: [.font: font, .foregroundColor: Palette.accent])
                let sz = s.size()
                s.draw(at: NSPoint(x: pill.midX - sz.width / 2, y: pill.midY - sz.height / 2 - 1))
            }
        }
    }

    // MARK: Mouse interaction

    private func containerPoint(_ p: NSPoint) -> NSPoint {
        guard let tv = textView else { return p }
        return NSPoint(x: p.x - tv.textContainerOrigin.x, y: p.y - tv.textContainerOrigin.y)
    }

    /// Character under the point (only when the point is over actual glyphs).
    func characterIndex(at viewPoint: NSPoint) -> Int? {
        guard storage.length > 0 else { return nil }
        let cp = containerPoint(viewPoint)
        var fraction: CGFloat = 0
        let g = layoutManager.glyphIndex(for: cp, in: textContainer, fractionOfDistanceThroughGlyph: &fraction)
        guard g < layoutManager.numberOfGlyphs else { return nil }
        let used = layoutManager.lineFragmentUsedRect(forGlyphAt: g, effectiveRange: nil)
        let frag = layoutManager.lineFragmentRect(forGlyphAt: g, effectiveRange: nil)
        guard cp.y >= frag.minY, cp.y <= frag.maxY, cp.x <= used.maxX + 2 else { return nil }
        let rect = layoutManager.boundingRect(forGlyphRange: NSRange(location: g, length: 1), in: textContainer)
        guard cp.x >= rect.minX - 1, cp.x <= rect.maxX + 1 else { return nil }
        return layoutManager.characterIndexForGlyph(at: g)
    }

    private func link(at c: Int) -> ActiveLink? {
        guard let b = model.block(containing: c) else { return nil }
        return b.links.first { $0.range.contains(index: c) }
    }

    /// Returns true when the click was consumed.
    func handleMouseDown(_ event: NSEvent) -> Bool {
        guard let tv = textView else { return false }
        let p = tv.convert(event.locationInWindow, from: nil)
        let origin = tv.textContainerOrigin
        suggestions.close()

        // Fold markers in the gutter
        if mode != .source || true {
            let visible = layoutManager.glyphRange(forBoundingRect: tv.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y), in: textContainer)
            for start in foldLines(in: charRange(visible)) {
                if let r = foldMarkerRect(lineStart: start, origin: origin), r.insetBy(dx: -5, dy: -4).contains(p), isFoldable(lineAt: start) || folds.contains(start) {
                    toggleFold(lineAt: start)
                    return true
                }
            }
        }
        // Copy button on code blocks
        if let block = hoverCodeBlock, let r = codeCopyRect(block: block, origin: origin), r.contains(p),
           let b = model.block(containing: block.location) {
            let content = b.lines.filter { !$0.isFence }.map { document.nsText.substring(with: $0.range) }.joined(separator: "\n")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(content, forType: .string)
            return true
        }
        guard mode != .source else { return false }
        let visible = layoutManager.glyphRange(forBoundingRect: tv.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y), in: textContainer)
        for b in model.blocks(intersecting: charRange(visible)) {
            for w in b.widgets where !isRevealed(w) {
                switch w.kind {
                case .checkbox:
                    if let r = checkboxRect(w, origin: origin), r.insetBy(dx: -3, dy: -3).contains(p) {
                        toggleTask(at: w.range.location)
                        return true
                    }
                case .calloutHeader(_, let title):
                    if let r = calloutChevronRect(w, block: b, title: title, origin: origin), r.insetBy(dx: -4, dy: -4).contains(p),
                       let c = calloutInfo(for: w, in: b) {
                        toggleCalloutFold(c)
                        return true
                    }
                default: break
                }
            }
        }
        // Links
        if let c = characterIndex(at: p), let l = link(at: c) {
            let cmd = event.modifierFlags.contains(.command)
            let concealed = mode == .reading || !isRevealed(l.range, strict: false)
            if concealed || cmd {
                follow(l.target, newTab: cmd)
                return true
            }
        }
        // Clicking an embedded image selects its source line
        return false
    }

    func follow(_ target: LinkTarget, newTab: Bool) {
        switch target {
        case .wiki(let t):
            if t.hasPrefix("#") {
                scrollTo(subpath: String(t.dropFirst()))
            } else {
                navigator?.editor(self, openLink: t, newTab: newTab)
            }
        case .url(let s):
            var str = s
            if str.hasPrefix("www.") { str = "https://" + str }
            if let u = URL(string: str) { navigator?.editor(self, openURL: u) }
        case .tag(let t):
            navigator?.editor(self, searchTag: t)
        case .footnote(let id):
            scrollToFootnote(id)
        }
    }

    func handleMouseMoved(_ event: NSEvent) {
        guard let tv = textView else { return }
        let p = tv.convert(event.locationInWindow, from: nil)
        let origin = tv.textContainerOrigin
        // fold marker hover: the line under the pointer
        var newHover: Int?
        var newCode: NSRange?
        let cp = containerPoint(p)
        if storage.length > 0, cp.y >= 0 {
            let g = layoutManager.glyphIndex(for: NSPoint(x: 0, y: cp.y), in: textContainer)
            if g < layoutManager.numberOfGlyphs {
                let c = layoutManager.characterIndexForGlyph(at: g)
                if let b = model.block(containing: c) {
                    if b.heading != nil, let first = b.lines.first { newHover = first.range.location }
                    if b.kind == .list, let l = b.line(containing: c), l.list != nil { newHover = l.range.location }
                    if case .code = b.kind { newCode = b.range }
                }
            }
        }
        if newHover != hoverFoldLine || newCode != hoverCodeBlock {
            hoverFoldLine = newHover
            hoverCodeBlock = newCode
            tv.needsDisplay = true
        }
        // pointer cursor over links / checkboxes / fold markers
        var pointing = false
        if let c = characterIndex(at: p), let l = link(at: c), mode == .reading || !isRevealed(l.range, strict: false) || event.modifierFlags.contains(.command) {
            pointing = true
            if event.modifierFlags.contains(.command), case .wiki(let t) = l.target, AppSettings.shared.pagePreviewOnHover {
                schedulePreview(target: t, at: p)
            }
        }
        if !pointing, let start = newHover, let r = foldMarkerRect(lineStart: start, origin: origin), r.insetBy(dx: -5, dy: -4).contains(p) { pointing = true }
        if !pointing, p.x > origin.x {
            let visible = layoutManager.glyphRange(forBoundingRect: tv.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y), in: textContainer)
            outer: for b in model.blocks(intersecting: charRange(visible)) {
                for w in b.widgets where !isRevealed(w) {
                    if case .checkbox = w.kind, let r = checkboxRect(w, origin: origin), r.contains(p) { pointing = true; break outer }
                }
            }
        }
        if pointing { NSCursor.pointingHand.set() } else if p.x < origin.x { NSCursor.arrow.set() } else { NSCursor.iBeam.set() }
    }

    // MARK: Page preview

    private func schedulePreview(target: String, at point: NSPoint) {
        guard previewPopover == nil, previewWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.previewWork = nil
            self?.showPreview(target: target, at: point)
        }
        previewWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    func cancelPreview() {
        previewWork?.cancel()
        previewWork = nil
    }

    private func showPreview(target: String, at point: NSPoint) {
        guard let tv = textView, NSEvent.modifierFlags.contains(.command), let vault = document.vault,
              let url = vault.resolve(link: target, from: document.url) else { return }
        let vc = PagePreviewController(url: url, subpath: target.components(separatedBy: "#").dropFirst().joined(separator: "#"), vault: vault)
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentViewController = vc
        pop.contentSize = NSSize(width: 480, height: 360)
        pop.delegate = self
        previewPopover = pop
        pop.show(relativeTo: NSRect(x: point.x, y: point.y, width: 1, height: 1), of: tv, preferredEdge: .maxY)
    }

    // MARK: Navigation inside the note

    func scrollTo(subpath: String) {
        guard let tv = textView else { return }
        var sub = subpath
        if sub.hasPrefix("^") {
            sub.removeFirst()
            let needle = " ^" + sub
            let r = document.nsText.range(of: needle)
            if r.location != NSNotFound { reveal(range: NSRange(location: r.location, length: 0)) }
            return
        }
        let parts = sub.split(separator: "#").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard let last = parts.last else { return }
        if let h = model.headings.first(where: { $0.text.lowercased() == last }) {
            reveal(range: NSRange(location: h.lineRange.location, length: 0))
            tv.window?.makeFirstResponder(tv)
        }
    }

    func reveal(range: NSRange, select: Bool = true) {
        guard let tv = textView else { return }
        let r = NSRange(location: Swift.min(range.location, storage.length), length: Swift.min(range.length, Swift.max(0, storage.length - range.location)))
        if select { tv.setSelectedRange(r) }
        layoutManager.ensureLayout(forCharacterRange: NSRange(location: 0, length: Swift.min(storage.length, r.max + 1)))
        let gr = layoutManager.glyphRange(forCharacterRange: NSRange(location: r.location, length: Swift.max(1, Swift.min(r.length, storage.length - r.location))), actualCharacterRange: nil)
        var rect = layoutManager.boundingRect(forGlyphRange: gr, in: textContainer)
        rect.origin.y += tv.textContainerOrigin.y
        if let clip = scrollView?.contentView {
            let y = Swift.max(0, rect.minY - 80)
            clip.scroll(to: NSPoint(x: 0, y: y))
            scrollView?.reflectScrolledClipView(clip)
        }
        tv.showFindIndicator(for: r.length > 0 ? r : NSRange(location: r.location, length: 0))
    }

    private func scrollToFootnote(_ id: String) {
        let needle = "[^\(id)]:"
        let r = document.nsText.range(of: needle)
        if r.location != NSNotFound { reveal(range: NSRange(location: r.location, length: 0)) }
    }

    // MARK: Task & callout toggles

    func toggleTask(at markerLocation: Int) {
        guard let b = model.block(containing: markerLocation), let l = b.line(containing: markerLocation),
              let li = l.list, let tr = li.taskRange else { return }
        let stateRange = NSRange(location: tr.location + 1, length: 1)
        let current = document.nsText.substring(with: stateRange)
        replace(stateRange, with: current == " " ? "x" : " ", keepSelection: true)
    }

    private func toggleCalloutFold(_ c: CalloutInfo) {
        guard let fold = c.fold else { return }
        let r = NSRange(location: c.markerRange.max - 1, length: 1)
        replace(r, with: fold == 45 ? "+" : "-", keepSelection: true)
    }

    /// Replaces text through the text view so the change is undoable.
    func replace(_ range: NSRange, with string: String, keepSelection: Bool = false, select: NSRange? = nil) {
        guard let tv = textView else {
            storage.replaceCharacters(in: range, with: string)
            return
        }
        let oldSel = tv.selectedRange()
        guard tv.shouldChangeText(in: range, replacementString: string) else { return }
        storage.replaceCharacters(in: range, with: string)
        if let select {
            tv.setSelectedRange(NSRange(location: Swift.min(select.location, storage.length), length: Swift.min(select.length, Swift.max(0, storage.length - select.location))))
        } else if keepSelection {
            let delta = (string as NSString).length - range.length
            var s = oldSel
            if s.location >= range.max { s.location += delta }
            s.location = Swift.min(s.location, storage.length)
            s.length = Swift.min(s.length, storage.length - s.location)
            tv.setSelectedRange(s)
        }
        tv.didChangeText()
    }

    // MARK: Stats

    var wordCount: Int {
        var count = 0
        document.text.enumerateSubstrings(in: document.text.startIndex..., options: [.byWords, .substringNotRequired]) { _, _, _, _ in count += 1 }
        return count
    }

    var characterCount: Int { document.text.count }

    var currentHeadingIndex: Int? {
        guard let tv = textView else { return nil }
        let loc = tv.selectedRange().location
        var idx: Int?
        for (i, h) in model.headings.enumerated() where h.lineRange.location <= loc { idx = i }
        return idx
    }
}

extension EditorController: NSPopoverDelegate {
    func popoverDidClose(_ notification: Notification) {
        previewPopover = nil
    }
}
