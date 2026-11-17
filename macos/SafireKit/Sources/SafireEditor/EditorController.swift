// The editor: an NSScrollView with the note's text view and its inline
// title, the parsed document, Live Preview styling, disk sync and autosave.

public import AppKit
public import SafireCore
public import SafireMarkdown
import SafireDataview

@MainActor
public protocol EditorControllerDelegate: AnyObject {
    func editor(_ editor: EditorController, open link: LinkTarget.Kind)
    /// The title was committed; rename the note. Returns the new URL, or nil
    /// if the rename failed (the title then resets).
    func editor(_ editor: EditorController, rename url: URL, to name: String) -> URL?
    func editorDidEdit(_ editor: EditorController)
    func editorDidSave(_ editor: EditorController)
    /// A deleted note's banner ▸ Discard.
    func editorDidDiscard(_ editor: EditorController)
    func editor(_ editor: EditorController, openFile url: URL)
    /// A task in another note changed from here (a Dataview checkbox).
    func editorDidToggleTaskElsewhere(_ editor: EditorController)
    func editorSelectionChanged(_ editor: EditorController)
}

public enum EditorMode: Sendable { case editing, reading }

@MainActor
public final class EditorController: NSViewController, NSTextViewDelegate, @preconcurrency NSTextStorageDelegate, NSTextFieldDelegate,
    EditorTextViewDelegate, NoteTextHost {
    public weak var delegate: (any EditorControllerDelegate)?
    public private(set) var scrollView: NSScrollView!
    public private(set) var textView: EditorTextView!
    public private(set) var titleField: NSTextField!
    let storage = NSTextStorage()
    let layout = EditorLayoutManager()
    let container = NSTextContainer(size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
    var banner: BannerView?

    /// The note's parse, kept in step with the text.
    public private(set) var doc = Markdown.parse("")
    var keys: [Int] = []
    /// Header offsets of callouts whose fold was flipped.
    var folded = Set<Int>()
    public var resolver: (any LinkResolver)?
    public var index: VaultIndex? { resolver as? VaultIndex }
    public var settings = Settings() {
        didSet { applySettings(old: oldValue) }
    }
    public private(set) var mode: EditorMode = .editing
    public private(set) var sync: NoteSync?
    public var url: URL? { sync?.url }
    public private(set) var version = 0
    var savedVersion = 0
    var saveTimer: Timer?
    var restyling = false
    var images = ImageCache()

    public override func loadView() {
        storage.addLayoutManager(layout)
        container.widthTracksTextView = false
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        let tv = EditorTextView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), textContainer: container)
        tv.editor = self
        tv.delegate = self
        storage.delegate = self
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.smartInsertDeleteEnabled = false
        tv.isContinuousSpellCheckingEnabled = UserDefaults.standard.object(forKey: "SafireSpellChecking") as? Bool ?? true
        tv.isGrammarCheckingEnabled = false
        tv.textContainerInset = .zero
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        tv.drawsBackground = true
        tv.backgroundColor = .textBackgroundColor
        tv.insertionPointColor = .controlAccentColor
        tv.linkTextAttributes = [:]
        // Marked text is drawn by the text view (temporary attributes), not
        // stored: restyling would wipe stored ones.
        tv.markedTextAttributes = [:]
        tv.displaysLinkToolTips = false
        tv.typingAttributes = baseTypingAttributes
        layout.image = { [weak self] url in self?.images.image(url) }
        tv.linkCompletion.provider = { [weak self] q in self?.index?.complete(q, limit: 8) ?? [] }
        images.onLoad = { [weak self] _ in self?.restyleAll() }

        let sv = EditorScrollView()
        sv.documentView = tv
        sv.hasVerticalScroller = true
        sv.hasHorizontalScroller = false
        sv.autohidesScrollers = true
        sv.drawsBackground = true
        sv.backgroundColor = .textBackgroundColor
        sv.verticalScrollElasticity = .allowed
        sv.findBarPosition = .aboveContent
        sv.automaticallyAdjustsContentInsets = true

        let title = NSTextField()
        title.isBordered = false
        title.drawsBackground = false
        title.focusRingType = .none
        title.placeholderString = "Untitled"
        title.delegate = self
        // A long title wraps (and keeps wrapping while it is edited).
        title.lineBreakMode = .byWordWrapping
        title.maximumNumberOfLines = 0
        title.cell?.wraps = true
        title.cell?.isScrollable = false
        title.cell?.usesSingleLineMode = false
        title.setAccessibilityLabel("Title")
        tv.addSubview(title)

        scrollView = sv
        textView = tv
        titleField = title
        // A plain container, so overlays (the banner) can use Auto Layout
        // above the scroll view, which lays out its own subviews by frame.
        let root = NSView()
        sv.frame = root.bounds
        sv.autoresizingMask = [.width, .height]
        root.addSubview(sv)
        view = root
        applySettings(old: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(frameChanged), name: NSView.frameDidChangeNotification, object: tv)
        NotificationCenter.default.addObserver(self, selector: #selector(dataviewChanged), name: DataviewService.outputDidChange, object: nil)
        tv.postsFrameChangedNotifications = true
    }

    var baseTypingAttributes: [NSAttributedString.Key: Any] {
        let st = textView?.style ?? EditorStyle()
        let ps = NSMutableParagraphStyle()
        ps.minimumLineHeight = st.lineHeight
        ps.maximumLineHeight = st.lineHeight
        return [.font: st.bodyFont, .foregroundColor: NSColor.textColor, .paragraphStyle: ps]
    }

    /// Below a toolbar the title sits close under it; in a bare window,
    /// where the Rust app put it.
    var titleTop: CGFloat { ((scrollView?.contentInsets.top ?? 0) > 0 ? 10 : 46) + bannerSpace }

    /// Room a banner takes above the title: the note moves down while it shows.
    var bannerSpace: CGFloat = 0 {
        didSet { if bannerSpace != oldValue { view.needsLayout = true } }
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        if textView.style.titleTop != titleTop {
            textView.style.titleTop = titleTop
            textView.updateContainerWidth()
            layoutTitle()
        }
        // The overscroll follows the viewport's height.
        textView.updateInsets()
    }

    @objc func frameChanged() {
        layoutTitle()
        textView.layoutManagerTK.containerOrigin = textView.textContainerOrigin
        let w = textView.column.width
        if abs(lastStyledWidth - w) > 0.5, doc.blocks.contains(where: { if case .table = $0.kind { true } else { false } }) || hasImages {
            // Not now: a frame change can come in the middle of TextKit's
            // own processing of an edit.
            DispatchQueue.main.async { [weak self] in
                guard let self, abs(self.lastStyledWidth - self.textView.column.width) > 0.5 else { return }
                self.restyleAll()
            }
        }
    }

    var lastStyledWidth: CGFloat = 0
    var hasImages: Bool { doc.lines.contains { if case .embed = $0.kind { true } else { false } } }

    func setTitleText(_ text: String) {
        titleField.stringValue = text
        layoutTitle()
    }

    /// The title over the text column, as tall as its wrapped lines; the
    /// note starts below it.
    func layoutTitle() {
        let col = textView.column
        let st = textView.style
        if titleField.font != st.titleFont { titleField.font = st.titleFont }
        let width = col.width + 4
        let oneLine = ceil(st.titleFont.ascender - st.titleFont.descender + 6)
        var height = oneLine
        if !titleField.isHidden, let cell = titleField.cell {
            // While it is edited, measure what is typed (the cell still has the old value).
            let text = titleField.currentEditor()?.string ?? titleField.stringValue
            let measure = cell.copy() as? NSCell ?? cell
            measure.stringValue = text.isEmpty ? (titleField.placeholderString ?? " ") : text
            let fit = measure.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height
            height = max(oneLine, ceil(fit))
        }
        titleField.frame = NSRect(x: col.x - 2, y: st.titleTop, width: width, height: height)
        let extra = height - oneLine
        if textView.style.titleExtra != extra {
            textView.style.titleExtra = extra
            textView.updateInsets()
            textView.layoutManagerTK.containerOrigin = textView.textContainerOrigin
            textView.needsDisplay = true
        }
    }

    func applySettings(old: Settings?) {
        guard let textView else { return }
        let scale = CGFloat(min(max(settings.textScale, 0.5), 2))
        let changed = old == nil || old!.textScale != settings.textScale || old!.readableLineLength != settings.readableLineLength
        textView.style = EditorStyle(scale: scale, titleTop: titleTop)
        textView.readable = settings.readableLineLength
        if changed {
            textView.updateContainerWidth()
            textView.layoutManagerTK.containerOrigin = textView.textContainerOrigin
            layoutTitle()
            textView.typingAttributes = baseTypingAttributes
            restyleAll()
        }
    }

    // MARK: - Opening

    /// Open `url` (nil: no note). `caret` defaults to after the frontmatter.
    public func open(_ url: URL?, caret: Int? = nil) {
        saveNow()
        saveTimer?.invalidate()
        folded.removeAll()
        guard let url, let file = try? Disk.readNote(url) else {
            sync = nil
            replaceAll("")
            setTitleText("")
            titleField.isHidden = true
            showBanner(nil)
            return
        }
        let s = NoteSync(url: url, file: file)
        s.host = self
        s.onIssue = { [weak self] issue in self?.showBanner(issue) }
        s.onSaved = { [weak self] in
            guard let self else { return }
            self.delegate?.editorDidSave(self)
        }
        sync = s
        doc = Markdown.parse(file.text as NSString)
        replaceAll(file.text, caret: caret ?? firstBodyOffset)
        textView.undoManager?.removeAllActions()
        titleField.isHidden = false
        setTitleText(url.deletingPathExtension().lastPathComponent)
        titleField.isEditable = mode == .editing
        restyleForSelection(force: true)
        textView.scrollToBeginningOfDocument(nil)
        showBanner(s.issue)
    }

    /// Tests: replace the note's text (no undo, unsaved) and set the selection.
    public func loadForTest(_ text: String, selection: NSRange) {
        replaceAll(text, caret: selection.location)
        textView.undoManager?.removeAllActions()
        textView.setSelectedRange(selection)
        restyleForSelection(force: true)
    }

    /// Put the caret at the start of line `line` (0-based) and show it.
    public func revealLine(_ line: Int) {
        guard line >= 0, line < doc.lines.count else { return }
        let at = doc.lines[line].range.lowerBound
        view.window?.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: at, length: 0))
        textView.scrollRangeToVisible(NSRange(location: at, length: 0))
    }

    /// Tests: how tall line `li` is on screen (all its fragments).
    public func lineHeightOnScreen(_ li: Int) -> Double {
        guard li < doc.lines.count, let lm = textView.layoutManager else { return -1 }
        let l = doc.lines[li]
        let chars = NSRange(location: l.range.lowerBound, length: min(l.range.count + 1, storage.length - l.range.lowerBound))
        guard chars.length > 0 else { return Double(lm.extraLineFragmentRect.height) }
        var total: CGFloat = 0
        var seen = Set<CGFloat>()
        let glyphs = lm.glyphRange(forCharacterRange: chars, actualCharacterRange: nil)
        lm.enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, g, _ in
            guard let f = self.layout.fragment(g), f.line.location == l.range.lowerBound, seen.insert(rect.minY).inserted else { return }
            total += rect.height
        }
        return Double(total)
    }

    public enum ClickTarget { case character(Int), checkbox(line: Int), chevron(line: Int), property(line: Int) }

    /// Tests: where to click (text view coordinates).
    public func clickPoint(_ target: ClickTarget) -> NSPoint? {
        guard let lm = textView.layoutManager, let tc = textView.textContainer else { return nil }
        let o = textView.textContainerOrigin
        switch target {
        case let .character(n):
            guard n < storage.length else { return nil }
            let g = lm.glyphIndexForCharacter(at: n)
            let r = lm.boundingRect(forGlyphRange: NSRange(location: g, length: 1), in: tc)
            return NSPoint(x: r.midX + o.x, y: r.midY + o.y)
        case let .checkbox(li):
            guard li < doc.lines.count, let d = layout.lineDecor(at: doc.lines[li].range.lowerBound) else { return nil }
            let g = lm.glyphIndexForCharacter(at: doc.lines[li].range.lowerBound)
            let used = lm.lineFragmentUsedRect(forGlyphAt: g, effectiveRange: nil)
            let box = EditorLayoutManager.checkboxRect(gutterX: d.gutterX, top: used.minY, lineHeight: used.height)
            return NSPoint(x: box.midX + o.x, y: box.midY + o.y)
        case let .chevron(li):
            guard li < doc.lines.count, let d = layout.lineDecor(at: doc.lines[li].range.lowerBound) else { return nil }
            let g = lm.glyphIndexForCharacter(at: doc.lines[li].range.lowerBound)
            let used = lm.lineFragmentUsedRect(forGlyphAt: g, effectiveRange: nil)
            let size = (d.lineHeight * 0.75).rounded()
            return NSPoint(x: tc.size.width - 12 - size / 2 + o.x, y: used.midY + o.y)
        case let .property(li):
            // The value's checkbox: after the key, at the property column.
            guard li < doc.lines.count, case let .frontmatter(key?, _, _) = doc.lines[li].kind,
                  let (rep, r) = layout.replacement(at: key.upperBound) else { return nil }
            let g = lm.glyphIndexForCharacter(at: r.location)
            var frag = NSRange()
            let rect = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: &frag)
            let used = lm.lineFragmentUsedRect(forGlyphAt: g, effectiveRange: nil)
            let loc = lm.location(forGlyphAt: g)
            return NSPoint(x: rect.minX + loc.x + rep.leading + 7 + o.x, y: used.midY + o.y)
        }
    }

    /// The first offset after the frontmatter, so properties open rendered.
    public var firstBodyOffset: Int {
        guard let b = doc.blocks.first, case .frontmatter = b.kind, b.range.lowerBound == 0 else { return 0 }
        let next = b.lines.upperBound
        return next < doc.lines.count ? doc.lines[next].range.lowerBound : storage.length
    }

    /// Replace everything without undo (opening a note).
    /// The new text is styled before it goes in, and goes in while the
    /// layout manager is detached: TextKit then lays out once, from scratch,
    /// with the right attributes (a full replacement of styled text can make
    /// it lay out within its own layout pass and throw).
    func replaceAll(_ text: String, caret: Int = 0) {
        let ns = text as NSString
        doc = Markdown.parse(ns)
        let at = min(max(caret, 0), ns.length)
        lastSelection = at..<at
        let styled = NSMutableAttributedString(string: text, attributes: baseTypingAttributes)
        let styler = Styler(styleInput(text: ns, selection: lastSelection))
        styler.applyAll(to: styled)
        keys = (0..<doc.lines.count).map(styler.key)
        lastStyledWidth = textView.column.width
        layout.dark = textView.effectiveAppearance.isDark
        restyling = true
        storage.removeLayoutManager(layout)
        storage.setAttributedString(styled)
        storage.addLayoutManager(layout)
        restyling = false
        textView.setSelectedRange(NSRange(location: at, length: 0))
        version += 1
        savedVersion = version
    }

    // MARK: - Styling

    func styleInput(selection: Range<Int>?) -> StyleInput {
        styleInput(text: storage.string as NSString, selection: selection)
    }

    func styleInput(text: NSString, selection: Range<Int>?) -> StyleInput {
        StyleInput(text: text, doc: doc, selection: mode == .reading ? nil : selection,
                   style: textView.style, dark: textView.effectiveAppearance.isDark, resolver: resolver, folded: folded,
                   today: LocalDate(Date()), width: textView.column.width,
                   imageSize: { [weak self] url in self?.images.size(url) })
            .withDataview(note: url, version: DataviewService.shared.version)
    }

    var selectionRange: Range<Int> {
        let r = textView.selectedRange()
        return r.location..<NSMaxRange(r)
    }

    public func restyleAll() {
        guard textView != nil else { return }
        textView.layoutManagerTK.hoveredRow = nil
        // The keys below are for this selection; the next selection change
        // compares against it.
        lastSelection = selectionRange
        let styler = Styler(styleInput(selection: lastSelection))
        let t0 = CFAbsoluteTimeGetCurrent()
        restyling = true
        storage.beginEditing()
        styler.applyAll(to: storage)
        storage.endEditing()
        restyling = false
        keys = (0..<doc.lines.count).map(styler.key)
        if EditorController.timing { print(String(format: "TIMING restyleAll %d lines %.1f ms", doc.lines.count, (CFAbsoluteTimeGetCurrent() - t0) * 1000)) }
        lastStyledWidth = textView.column.width
        layout.dark = textView.effectiveAppearance.isDark
        textView.needsDisplay = true
    }

    /// During a text edit: reparse and restyle the lines whose keys changed.
    public func textStorage(_ ts: NSTextStorage, willProcessEditing mask: NSTextStorageEditActions, range: NSRange, changeInLength delta: Int) {
        guard mask.contains(.editedCharacters), !restyling else { return }
        let t0 = CFAbsoluteTimeGetCurrent()
        defer {
            if EditorController.timing { print(String(format: "TIMING edit %.1f ms (%d lines)", (CFAbsoluteTimeGetCurrent() - t0) * 1000, doc.lines.count)) }
        }
        shiftFolds(range, delta)
        doc = Markdown.parse(ts.string as NSString)
        let t1 = CFAbsoluteTimeGetCurrent()
        let sel = textView.pendingSelection?.range ?? (NSMaxRange(range)..<NSMaxRange(range))
        let styler = Styler(styleInput(selection: sel))
        let newKeys = (0..<doc.lines.count).map(styler.key)
        if EditorController.timing { print(String(format: "TIMING parse %.1f ms keys %.1f ms", (t1 - t0) * 1000, (CFAbsoluteTimeGetCurrent() - t1) * 1000)) }
        var p = 0
        while p < min(keys.count, newKeys.count), keys[p] == newKeys[p] { p += 1 }
        var s = 0
        while s < min(keys.count, newKeys.count) - p, keys[keys.count - 1 - s] == newKeys[newKeys.count - 1 - s] { s += 1 }
        let lines = p..<max(p, newKeys.count - s)
        keys = newKeys
        guard !lines.isEmpty else { return }
        let t2 = CFAbsoluteTimeGetCurrent()
        restyling = true
        styler.apply(lines: expandToBlocks(lines), to: ts)
        restyling = false
        if EditorController.timing { print(String(format: "TIMING restyle %d lines (%d…) %.1f ms", lines.count, p, (CFAbsoluteTimeGetCurrent() - t2) * 1000)) }
    }

    /// Lines plus the whole blocks they touch (tables lay out as one).
    func expandToBlocks(_ lines: Range<Int>) -> Range<Int> {
        var lo = lines.lowerBound, hi = lines.upperBound
        for li in [lo, max(hi - 1, lo)] where li < doc.lines.count {
            if let b = doc.lines[li].block {
                lo = min(lo, doc.blocks[b].lines.lowerBound)
                hi = max(hi, doc.blocks[b].lines.upperBound)
            }
        }
        return lo..<min(hi, doc.lines.count)
    }

    var lastSelection: Range<Int> = 0..<0
    static let timing = ProcessInfo.processInfo.environment["SAFIRE_TIMING"] != nil

    /// After a selection change: restyle the lines whose reveal changed.
    func restyleForSelection(force: Bool = false) {
        // Mid-replacement the parse may not match the text yet.
        guard !restyling, (doc.lines.last?.range.upperBound ?? 0) <= storage.length else { return }
        let sel = selectionRange
        defer { lastSelection = sel }
        guard force || sel != lastSelection, !doc.lines.isEmpty else { return }
        let styler = Styler(styleInput(selection: sel))
        let m = TextModel(text: storage.string as NSString, doc: doc, selection: .caret(0))
        var candidates = Set<Int>()
        for r in [lastSelection, sel] {
            let a = m.lineOf(min(r.lowerBound, storage.length)), b = m.lineOf(min(r.upperBound, storage.length))
            for li in max(a - 1, 0)...min(b + 1, doc.lines.count - 1) {
                candidates.insert(li)
                if let bi = doc.lines[li].block {
                    for x in doc.blocks[bi].lines { candidates.insert(x) }
                }
            }
        }
        if keys.count != doc.lines.count { keys = (0..<doc.lines.count).map(styler.key) }
        var changed: [Int] = []
        for li in candidates.sorted() {
            let k = styler.key(li)
            if keys[li] != k {
                keys[li] = k
                changed.append(li)
            }
        }
        guard !changed.isEmpty else { return }
        restyling = true
        storage.beginEditing()
        var i = 0
        while i < changed.count {
            var j = i
            while j + 1 < changed.count, changed[j + 1] == changed[j] + 1 { j += 1 }
            let range = expandToBlocks(changed[i]..<(changed[j] + 1))
            styler.apply(lines: range, to: storage)
            i = j + 1
        }
        storage.endEditing()
        restyling = false
    }

    func shiftFolds(_ range: NSRange, _ delta: Int) {
        guard !folded.isEmpty else { return }
        let oldEnd = NSMaxRange(range) - delta
        folded = Set(folded.compactMap { at in
            if at < range.location { return at }
            if at >= oldEnd { return at + delta }
            // An anchor strictly inside the edited range is dropped.
            return at == range.location ? at : nil
        })
    }

    public func toggleFold(header: Int) {
        if folded.contains(header) { folded.remove(header) } else { folded.insert(header) }
        restyleAll()
    }

    // MARK: - NSTextViewDelegate

    public func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        guard mode == .editing || restyling || externalEdit else { return false }
        return true
    }

    var externalEdit = false

    public func textDidChange(_ notification: Notification) {
        version += 1
        scheduleSave()
        delegate?.editorDidEdit(self)

    }

    public func textViewDidChangeSelection(_ notification: Notification) {
        restyleForSelection()
        textView.linkCompletion.update(open: false)
        delegate?.editorSelectionChanged(self)
    }

    public func textView(_ view: NSTextView, shouldChangeTypingAttributes old: [String: Any], toAttributes new: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        var a = new
        for k in [NSAttributedString.Key.safireHidden, .safireReplace, .safireLink, .safireRevealed, .safirePill, .safireBlock] { a[k] = nil }
        return a
    }

    public func undoManager(for view: NSTextView) -> UndoManager? { nil }

    // MARK: - NoteTextHost

    public var noteText: String { storage.string }

    public var isDirty: Bool { version != savedVersion }

    public func markSaved() { savedVersion = version }

    public func applyExternal(_ text: String) {
        applyAnywhere(text)
    }

    /// Replace the text with `text` as one undoable step of minimal line
    /// edits that works in Reading view too and doesn't move the view
    /// (disk merges, property checkboxes, Mark as Checklist, plugins).
    public func applyAnywhere(_ text: String, selection: Selection? = nil, scroll: Bool = false) {
        let edits = Merge.edits(from: storage.string, to: text).map { TextEdit($0.range, $0.text) }
        guard !edits.isEmpty else { return }
        apply(edits, selection: selection, scroll: scroll)
    }

    /// Apply edits (current coordinates) as one undo step, in any view.
    @discardableResult
    public func apply(_ edits: [TextEdit], selection: Selection? = nil, scroll: Bool = false) -> Bool {
        let r = textView.selectedRange()
        let sel = selection ?? mapSelection(Selection(r.location, NSMaxRange(r)), through: edits)
        let wasEditable = textView.isEditable
        externalEdit = true
        textView.isEditable = true
        textView.breakUndoCoalescing()
        let ok = textView.perform(.edit(edits, selection: sel, kind: .other), scroll: scroll)
        textView.breakUndoCoalescing()
        textView.isEditable = wasEditable
        externalEdit = false
        return ok
    }

    // MARK: - Saving

    func scheduleSave() {
        saveTimer?.invalidate()
        saveTimer = Timer.scheduledTimer(timeInterval: 0.6, target: self, selector: #selector(autosave), userInfo: nil, repeats: false)
    }

    @objc func autosave() { saveNow() }

    public func saveNow() {
        saveTimer?.invalidate()
        saveTimer = nil
        guard let sync else { return }
        sync.save()
    }

    /// Check the file for outside changes (cheap when unchanged).
    @discardableResult
    public func syncWithDisk() -> DiskStatus {
        sync?.syncWithDisk() ?? .unchanged
    }

    // MARK: - Modes

    public func setMode(_ m: EditorMode) {
        guard m != mode else { return }
        mode = m
        textView.isEditable = m == .editing
        textView.isSelectable = true
        titleField.isEditable = m == .editing
        restyleAll()
        view.window?.makeFirstResponder(textView)
    }

    // MARK: - Title

    public func controlTextDidChange(_ obj: Notification) {
        layoutTitle()
    }

    public func controlTextDidEndEditing(_ obj: Notification) {
        commitTitle()
        layoutTitle()
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            commitTitle()
            focusBody()
            return true
        case #selector(NSResponder.moveDown(_:)):
            focusBody()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            setTitleText(url?.deletingPathExtension().lastPathComponent ?? "")
            focusBody()
            return true
        default:
            return false
        }
    }

    func commitTitle() {
        guard let url else { return }
        // A pasted line break is not part of a file name.
        let name = titleField.stringValue.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = url.deletingPathExtension().lastPathComponent
        guard !name.isEmpty else {
            setTitleText(stem)
            return
        }
        guard name != stem else { return }
        saveNow()
        if let moved = delegate?.editor(self, rename: url, to: name) {
            sync?.url = moved
            setTitleText(moved.deletingPathExtension().lastPathComponent)
        } else {
            setTitleText(stem)
        }
    }

    public func focusBody() {
        view.window?.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: firstBodyOffset, length: 0))
    }

    public func focusTitle() {
        view.window?.makeFirstResponder(titleField)
        titleField.currentEditor()?.selectedRange = NSRange(location: titleField.stringValue.utf16.count, length: 0)
    }

    /// The note follows a move or rename done elsewhere.
    public func followMove(to url: URL) {
        sync?.url = url
        setTitleText(url.deletingPathExtension().lastPathComponent)
    }

    // MARK: - EditorTextViewDelegate

    public func model(for view: EditorTextView) -> TextModel {
        let r = view.selectedRange()
        return TextModel(text: storage.string as NSString, doc: doc, selection: Selection(r.location, NSMaxRange(r)))
    }

    public var editOptions: EditOptions {
        EditOptions(autoPair: settings.autoPair, indentUnit: settings.indentUnit, editing: mode == .editing)
    }

    public var isReading: Bool { mode == .reading }

    public func openLink(_ target: LinkTarget.Kind) {
        delegate?.editor(self, open: target)
    }

    public func moveIntoTitle() {
        guard !titleField.isHidden else { return }
        focusTitle()
    }

    public func pasteImage(_ data: Data, ext: String) -> String? {
        index?.saveAttachment(data, ext: ext)
    }

    public func importDroppedFile(_ url: URL) -> String? {
        index?.importFile(url)
    }

    public func completionHandles(_ selector: Selector) -> Bool {
        textView.linkCompletion.handles(selector)
    }

    public func applyEdits(_ edits: [TextEdit], selection: Selection?) {
        apply(edits, selection: selection, scroll: false)
    }

    /// A checkbox in a Dataview result: the task in its note, through the
    /// file (this note's unsaved edits saved first, the change merged back).
    public func toggleDataviewTask(path: String, line: Int, raw: String) {
        saveNow()
        do {
            _ = try DataviewService.shared.toggleTask(path: path, line: line, raw: raw)
        } catch {
            NSSound.beep()
        }
        syncWithDisk()
        delegate?.editorDidToggleTaskElsewhere(self)
    }

    var lastDark: Bool?

    public func appearanceChanged() {
        let dark = textView.effectiveAppearance.isDark
        guard dark != lastDark else { return }
        lastDark = dark
        restyleAll()
    }

    /// Restyle the Dataview blocks (their output changed).
    @objc func dataviewChanged() {
        textView.layoutManagerTK.hoveredRow = nil
        guard doc.blocks.contains(where: { if case let .code(lang, _) = $0.kind { Dataview.Language(fence: lang) != nil } else { false } }) else { return }
        let styler = Styler(styleInput(selection: selectionRange))
        var lines: [Int] = []
        for b in doc.blocks {
            guard case let .code(lang, _) = b.kind, Dataview.Language(fence: lang) != nil else { continue }
            lines += Array(b.lines)
        }
        guard keys.count == doc.lines.count else { return restyleAll() }
        let changed = lines.filter { styler.key($0) != keys[$0] }
        guard !changed.isEmpty else { return }
        for li in changed { keys[li] = styler.key(li) }
        restyling = true
        storage.beginEditing()
        for li in changed { styler.apply(lines: expandToBlocks(li..<(li + 1)), to: storage) }
        storage.endEditing()
        restyling = false
    }

    /// Without a toolbar, the strip at the top drags the window.
    public var dragStripHeight: CGFloat { (scrollView?.contentInsets.top ?? 0) > 0 ? 0 : 36 }

    // MARK: - Banners

    func showBanner(_ issue: SyncIssue?) {
        banner?.removeFromSuperview()
        banner = nil
        bannerSpace = 0
        guard let issue, let sync else { return }
        var actions: [(String, () -> Void)] = []
        switch issue {
        case let .conflict(copy):
            actions = [
                ("Open Other", { [weak self] in guard let self else { return }; self.delegate?.editor(self, openFile: copy) }),
                ("Use Other", { sync.useOtherVersion(copy) }),
                ("Dismiss", { sync.issue = nil }),
            ]
        case .deleted:
            actions = [
                ("Save Again", { sync.restoreDeleted() }),
                ("Discard", { [weak self] in
                    guard let self else { return }
                    self.markSaved()
                    sync.issue = nil
                    self.delegate?.editorDidDiscard(self)
                }),
            ]
        case .saveFailed:
            actions = [("Retry", { [weak self] in self?.sync?.issue = nil; self?.sync?.write() })]
        case .readOnly:
            break
        }
        let symbol: (String, NSColor) = switch issue {
        case .conflict, .saveFailed: ("exclamationmark.triangle.fill", .systemYellow)
        case .deleted: ("trash.fill", .secondaryLabelColor)
        case .readOnly: ("lock.fill", .secondaryLabelColor)
        }
        let b = BannerView(message: issue.message, symbol: symbol.0, tint: symbol.1, actions: actions)
        b.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(b)
        NSLayoutConstraint.activate([
            b.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            b.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            b.widthAnchor.constraint(lessThanOrEqualToConstant: 680),
            b.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 20),
        ])
        banner = b
        view.layoutSubtreeIfNeeded()
        bannerSpace = ceil(b.frame.height) + 8
    }
}

extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
}

/// A banner over the top of the note: an icon, a message and its buttons,
/// on glass like the toolbar it sits under.
@MainActor
final class BannerView: NSGlassEffectView {
    private var handlers: [() -> Void] = []

    init(message: String, symbol: String, tint: NSColor, actions: [(String, () -> Void)]) {
        super.init(frame: .zero)
        cornerRadius = 16
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(textStyle: .body, scale: .large)
        icon.contentTintColor = tint
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let label = NSTextField(wrappingLabelWithString: message)
        label.font = .preferredFont(forTextStyle: .body)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var views: [NSView] = [icon, label]
        for (i, (title, action)) in actions.enumerated() {
            let b = NSButton(title: title, target: self, action: #selector(pressed(_:)))
            b.tag = i
            b.bezelStyle = .push
            b.controlSize = .regular
            b.setContentHuggingPriority(.required, for: .horizontal)
            handlers.append(action)
            views.append(b)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.setCustomSpacing(10, after: icon)
        stack.setCustomSpacing(16, after: label)
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 8)
        let content = NSView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.heightAnchor.constraint(greaterThanOrEqualToConstant: 2 * cornerRadius),
        ])
        setFittingContent(content)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(message)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    @objc func pressed(_ sender: NSButton) {
        handlers[sender.tag]()
    }
}

extension NSGlassEffectView {
    /// Glass as large as its content says (the view does not take its
    /// content's size by itself).
    public func setFittingContent(_ content: NSView) {
        content.translatesAutoresizingMaskIntoConstraints = false
        contentView = content
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}

/// The note's scroll view. AppKit puts the find bar at the top content
/// inset (under the toolbar) but does not move the text below it; here the
/// clip view gets the bar's height on top, so the bar pushes the note down
/// as in TextEdit.
final class EditorScrollView: NSScrollView {
    override func tile() {
        super.tile()
        let bar = isFindBarVisible ? (findBarView?.frame.height ?? 0) : 0
        var insets = contentInsets
        insets.top += bar
        let clip = contentView
        guard clip.contentInsets.top != insets.top || clip.contentInsets.bottom != insets.bottom else { return }
        let atTop = clip.bounds.origin.y <= -clip.contentInsets.top + 0.5
        clip.automaticallyAdjustsContentInsets = false
        clip.contentInsets = insets
        if atTop {
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: -insets.top))
            reflectScrolledClipView(clip)
        }
    }
}

/// Embedded images, loaded off the main thread.
@MainActor
final class ImageCache {
    private var images: [URL: NSImage] = [:]
    private var loading: Set<URL> = []
    private var failed: Set<URL> = []
    var onLoad: ((URL) -> Void)?

    func image(_ url: URL) -> NSImage? { images[url] }

    /// The natural size in points (pixels ÷ the screen scale), or nil while
    /// loading / when it failed.
    func size(_ url: URL) -> CGSize? {
        if let img = images[url] { return img.size }
        if failed.contains(url) { return nil }
        load(url)
        return nil
    }

    private func load(_ url: URL) {
        guard !loading.contains(url) else { return }
        loading.insert(url)
        Task.detached(priority: .userInitiated) {
            let data: Data? = url.isFileURL ? try? Data(contentsOf: url) : try? await URLSession.shared.data(from: url).0
            await MainActor.run {
                self.loading.remove(url)
                if let data, let img = NSImage(data: data) {
                    let rep = img.representations.first
                    let scale = NSScreen.main?.backingScaleFactor ?? 2
                    if let rep, rep.pixelsWide > 0 {
                        img.size = NSSize(width: CGFloat(rep.pixelsWide) / scale, height: CGFloat(rep.pixelsHigh) / scale)
                    }
                    self.images[url] = img
                    self.onLoad?(url)
                } else {
                    self.failed.insert(url)
                }
            }
        }
    }
}

extension StyleInput {
    /// With the Dataview outputs of the note at `note`.
    func withDataview(note: URL?, version: UInt64) -> StyleInput {
        var s = self
        s.dataviewVersion = version
        if let note {
            s.dataview = { lang, source in MainActor.assumeIsolated { DataviewService.shared.output(note: note, language: lang, source: source) } }
        }
        return s
    }
}
