#if os(macOS)
// The editor: an NSScrollView with the note's text view, the parsed
// document and Live Preview styling. The note's text lives here; the Rust
// core keeps the file in step (KonijnUI hands the text over on autosave and
// gives back loads and edits), so nothing here reads or writes files except
// pasted and dropped attachments.

public import AppKit
public import KonijnCore
public import KonijnMarkdown

@MainActor
public protocol EditorControllerDelegate: AnyObject {
    func editor(_ editor: EditorController, open link: LinkTarget.Kind)
    /// The text changed since it was last handed over or loaded: hand it
    /// over now (autosave, 600 ms after typing stops; before the note
    /// changes). The delegate calls `markSynced()` once it has.
    func editorWantsSave(_ editor: EditorController)
    func editorDidEdit(_ editor: EditorController)
    /// The first edit since the text was loaded or handed over (also a
    /// core edit being applied: the host checks `isDirty` a turn later).
    func editorBecameDirty(_ editor: EditorController)
    func editorSelectionChanged(_ editor: EditorController)
    /// Files or a picture pasted or dropped: the host puts them in the
    /// vault and answers with the links to insert (`attached(_:text:)`)
    /// under the number it returns; nil when it can't (no vault).
    func editor(_ editor: EditorController, attach items: [PastedItem]) -> UInt64?
    /// A click changed the text at once (a checkbox): `edits` are in the
    /// coordinates of the text before them; `clean`: nothing was unsent
    /// before (the text was the host's as last loaded or handed over).
    func editor(_ editor: EditorController, clicked edits: [TextEdit], clean: Bool)
    /// The user focused a block (`focusAnchor`), or the whole note again.
    func editorFocusChanged(_ editor: EditorController)
}

extension EditorControllerDelegate {
    /// A note's editor hands clicks over with its typing (autosave).
    public func editor(_ editor: EditorController, clicked edits: [TextEdit], clean: Bool) {}
    public func editorFocusChanged(_ editor: EditorController) {}
    public func editorBecameDirty(_ editor: EditorController) {}
}

/// A pasted or dropped file or picture, for the host to put in the vault.
public enum PastedItem: Sendable, Equatable {
    case file(URL)
    case image(Data, ext: String)
}

public enum EditorMode: Sendable { case editing, reading }

@MainActor
public final class EditorController: NSViewController, NSTextViewDelegate,
    EditorTextViewDelegate, EditorSessionHost {
    public weak var delegate: (any EditorControllerDelegate)?
    /// An inspector pane's editor: no scroll view of its own, the text view
    /// is as tall as its text (`fittingHeight`), with `sideMargins` around
    /// the column and no find bar; the typography is the note's.
    public let embedded: Bool
    /// The text's height changed (embedded: the host sizes the view).
    public var onHeightChange: (() -> Void)?
    /// Whether the user may change `range` (typing, pasting, a click on a
    /// checkbox); the host's own changes always go in.
    public var mayEdit: ((NSRange) -> Bool)?
    /// Nil when embedded.
    public private(set) var scrollView: NSScrollView!
    public private(set) var textView: EditorTextView!
    /// The note's text, parse and styling (shared with the iOS editor).
    let session = EditorSession()
    var storage: NSTextStorage { session.storage }
    var layout: EditorLayoutManager { session.layout }
    var container: EditorTextContainer { session.container }

    /// The note's parse, kept in step with the text.
    public var doc: Document { session.doc }
    /// The note's text storage (the text view's, also while a load swaps
    /// the text with the layout detached).
    public var noteStorage: NSTextStorage { session.storage }
    /// Header offsets of callouts whose fold was flipped.
    var folded: Set<Int> {
        get { session.folded }
        set { session.folded = newValue }
    }
    public var resolver: (any LinkResolver)? {
        get { session.resolver }
        set { session.resolver = newValue }
    }
    /// Notes for `[[query`, best first (the host's index: the core's).
    public var completeLinks: ((String) -> [String])?
    public var settings = Settings() {
        didSet { applySettings(old: oldValue) }
    }
    public private(set) var mode: EditorMode = .editing
    /// The note's file (attachments go next to it); nil: no note.
    public var url: URL?

    /// The note was renamed or moved: how it was shown goes with it.
    public func noteMoved(to new: URL) {
        if !embedded, let old = url, let state = Self.shown.removeValue(forKey: Self.shownKey(old)) {
            Self.shown[Self.shownKey(new)] = state
        }
        url = new
    }

    /// How a note was last shown in this run of the app, by file: its
    /// selection, and in block mode the line starts of the anchor and head
    /// blocks. A note opened again comes back so; one not shown yet opens
    /// in block mode (spec-editor.md §9.6).
    struct ShownState {
        var selection: NSRange
        var blocks: (anchor: Int, head: Int)?
    }
    static var shown: [String: ShownState] = [:]
    static func shownKey(_ url: URL) -> String { url.standardizedFileURL.path }
    /// Not UTF-8: shown, never edited (the core keeps it from the file).
    public var readOnly = false {
        didSet { if readOnly != oldValue { updateEditable() } }
    }
    /// Bumped on every change of the text.
    public private(set) var version = 0
    /// `version` when the text was last loaded or handed over.
    var syncedVersion = 0
    var saveTimer: Timer?
    var restyling: Bool { session.restyling }

    public init(embedded: Bool = false) {
        self.embedded = embedded
        super.init(nibName: nil, bundle: nil)
        session.hidesFrontmatter = !embedded
        session.hangsMarks = !embedded
    }

    /// The front matter shows in the note as text (Properties ▸ Show Front
    /// Matter in Note); another note hides it again.
    public var showsFrontmatter: Bool {
        get { !session.hidesFrontmatter }
        set { session.hidesFrontmatter = !embedded && !newValue }
    }

    /// The note's text made `text` by the Properties tab: one undoable
    /// edit, handed over at once.
    public func applyPropertyEdit(_ text: String) {
        let edits = Merge.edits(from: storage.string, to: text).map { TextEdit($0.range, $0.text) }
        guard !edits.isEmpty else { return }
        applyEdits(edits, selection: nil)
    }

    /// A user's edit before the hidden front matter's end (it would break
    /// the YAML unseen): turned down.
    func touchesHiddenFrontmatter(_ ranges: [NSRange]) -> Bool {
        guard !restyling, !externalEdit, let end = session.hiddenFrontmatterEnd else { return false }
        if let u = textView.undoManager, u.isUndoing || u.isRedoing { return false }
        return ranges.contains { $0.location < end }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// The margins of an embedded editor's text column.
    public var sideMargins: (leading: CGFloat, trailing: CGFloat) = (16, 16) {
        didSet {
            guard embedded, let textView else { return }
            textView.sideMargins = sideMargins
            textView.updateContainerWidth()
        }
    }

    public override func loadView() {
        session.host = self
        let tv = EditorTextView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), textContainer: container)
        tv.editor = self
        tv.delegate = self
        tv.isRichText = false
        tv.importsGraphics = false
        tv.updateDragTypeRegistration()  // with the file types (EditorTextView.acceptableDragTypes)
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
        tv.isContinuousSpellCheckingEnabled = UserDefaults.standard.object(forKey: "KonijnSpellChecking") as? Bool ?? true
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
        tv.linkCompletion.provider = { [weak self] q in
            guard let self else { return [] }
            return self.completeLinks?(q) ?? []
        }

        if embedded {
            tv.sideMargins = sideMargins
            tv.usesFindBar = false
            tv.isIncrementalSearchingEnabled = false
            tv.drawsBackground = false
            tv.autoresizingMask = [.width]
            tv.style.topInset = textTop
            let root = EmbeddedEditorView()
            tv.frame = NSRect(x: 0, y: 0, width: 300, height: 20)
            root.addSubview(tv)
            textView = tv
            view = root
            applySettings(old: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(frameChanged), name: NSView.frameDidChangeNotification, object: tv)
            tv.postsFrameChangedNotifications = true
            return
        }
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

        scrollView = sv
        textView = tv
        // A plain container for the scroll view (which lays out its own
        // subviews by frame).
        let root = NSView()
        sv.frame = root.bounds
        sv.autoresizingMask = [.width, .height]
        root.addSubview(sv)
        view = root
        applySettings(old: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(frameChanged), name: NSView.frameDidChangeNotification, object: tv)
        tv.postsFrameChangedNotifications = true
    }

    var baseTypingAttributes: [NSAttributedString.Key: Any] {
        EditorSession.baseAttributes(textView?.style ?? EditorStyle())
    }

    /// Where the text starts: a little below the top of the scroll view's
    /// content (under the toolbar).
    var textTop: CGFloat { embedded ? 2 : 30 }

    /// Embedded: the height the text takes (laid out to its end), its top
    /// inset included. The empty line after a final newline counts only
    /// while the caret is on it.
    public var fittingHeight: CGFloat {
        guard let lm = textView?.layoutManager, let tc = textView?.textContainer else { return 0 }
        lm.ensureLayout(for: tc)
        var h = lm.usedRect(for: tc).maxY
        let length = storage.length
        if length == 0 {
            h = textView.style.lineHeight
        } else if lm.extraLineFragmentTextContainer != nil, textView.selectedRange().location < length || !hasKeyboard {
            h = min(h, lm.extraLineFragmentRect.minY)
        }
        return ceil(h + textTop)
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        if embedded {
            if let root = view as? EmbeddedEditorView, textView.frame.width != root.bounds.width {
                textView.frame.size.width = root.bounds.width
            }
            return
        }
        if textView.style.topInset != textTop {
            textView.style.topInset = textTop
            textView.updateContainerWidth()
            textView.layoutManagerTK.containerOrigin = textView.textContainerOrigin
        }
        // The overscroll follows the viewport's height.
        textView.updateInsets()
    }

    @objc func frameChanged() {
        textView.layoutManagerTK.containerOrigin = textView.textContainerOrigin
        if embedded { onHeightChange?() }
        let w = textView.column.width
        if abs(session.lastStyledWidth - w) > 0.5, doc.blocks.contains(where: { if case .table = $0.kind { true } else { false } }) || session.hasImages {
            // Not now: a frame change can come in the middle of TextKit's
            // own processing of an edit.
            DispatchQueue.main.async { [weak self] in
                guard let self, abs(self.session.lastStyledWidth - self.textView.column.width) > 0.5 else { return }
                self.restyleAll()
            }
        }
    }


    func applySettings(old: Settings?) {
        guard let textView else { return }
        let scale = CGFloat(min(max(settings.textScale, 0.5), 2))
        let changed = old == nil || old!.textScale != settings.textScale || old!.readableLineLength != settings.readableLineLength
            || old!.serifHeadings != settings.serifHeadings
        textView.style = EditorStyle(scale: scale, topInset: textTop, serifHeadings: settings.serifHeadings)
        textView.readable = settings.readableLineLength
        if changed {
            textView.updateContainerWidth()
            textView.layoutManagerTK.containerOrigin = textView.textContainerOrigin
            textView.typingAttributes = baseTypingAttributes
            restyleAll()
        }
    }

    // MARK: - Content from the core

    /// Show `text` (a note opened, or reloaded): no undo, nothing to hand
    /// over. `caret` given: editing there. Else a note shown before in this
    /// run of the app comes back as it was (its selection, or its selected
    /// blocks); one not shown yet opens in block mode, its first block
    /// selected and the view at the top (an empty one: the caret after the
    /// front matter).
    public func load(_ text: String, url: URL?, caret: Int? = nil) {
        saveTimer?.invalidate()
        saveTimer = nil
        if url != self.url { showsFrontmatter = false }
        leaveBlockMode(remember: false)
        folded.removeAll()
        session.focusAnchor = nil
        let before = embedded ? nil : url.flatMap { Self.shown[Self.shownKey($0)] }
        self.url = url
        replaceAll(text, caret: caret)
        if let url, !embedded {
            let folds = FoldStore.folds(of: url, model: TextModel(text: storage.string as NSString, doc: doc, selection: .caret(0)))
            if !folds.isEmpty {
                folded = folds
                session.restyleAll()
                keepCaretVisible()
            }
        }
        textView.undoManager?.removeAllActions()
        restyleForSelection(force: true)
        if embedded {
            // The host's scroll view stays where it is.
        } else if caret != nil {
            textView.scrollRangeToVisible(textView.selectedRange())
        } else if let before {
            restoreShown(before)
        } else {
            textView.scrollToBeginningOfDocument(nil)
            if url != nil { selectFirstBlock() }
        }
        rememberShown()
    }

    /// A note as it was last shown: its blocks selected again, or its
    /// selection (what changed since moves them; past the end, the end).
    func restoreShown(_ state: ShownState) {
        let length = storage.length
        let lo = min(state.selection.location, length)
        let sel = NSRange(location: lo, length: min(state.selection.length, length - lo))
        if let (anchor, head) = state.blocks {
            blockAnchor = min(anchor, length)
            blockHead = min(head, length)
            if let (blocks, a, h, m) = currentBlocks() { return selectBlocks(anchor: a, head: h, blocks, m) }
        }
        textView.setSelectedRange(sel)
        keepCaretVisible()
        textView.scrollRangeToVisible(textView.selectedRange())
    }

    /// Block mode on the first block at or after the caret (after the front
    /// matter), unless the note has nothing in it but blanks and bullets:
    /// that one is for typing.
    func selectFirstBlock() {
        let m = model(for: textView)
        let at = selectionRange.lowerBound
        let body = (storage.string as NSString).substring(from: min(at, storage.length))
        let marks = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-*+"))
        guard body.unicodeScalars.contains(where: { !marks.contains($0) }) else { return }
        let blocks = visibleBlocks(m)
        let line = m.lineOf(at)
        guard let i = blocks.firstIndex(where: { $0.line >= line }) ?? blocks.indices.last else { return }
        selectBlocks(anchor: i, head: i, blocks, m)
        textView.scrollToBeginningOfDocument(nil)
    }

    /// Note how the note is shown now (`shown`), for when it opens again.
    func rememberShown() {
        guard !embedded, let url, textView != nil else { return }
        Self.shown[Self.shownKey(url)] = ShownState(selection: textView.selectedRange(), blocks: blockMode ? (blockAnchor, blockHead) : nil)
    }

    /// Embeds (`![[link]]` lines) the host knows are missing: shown as not
    /// found instead of as links. By the text between `![[` and `]]`.
    public var missingEmbeds: Set<String> {
        get { session.missingEmbeds }
        set {
            guard newValue != session.missingEmbeds else { return }
            session.missingEmbeds = newValue
            if textView != nil { restyleAll() }
        }
    }

    /// The core changed the text: `edits` (UTF-16 ranges of the text now,
    /// in order) as one undoable step that works in Reading view too and
    /// keeps the view where it is; the caret goes to `caret` if given.
    /// The text then agrees with the core's: nothing to hand over.
    public func applyCoreEdits(_ edits: [TextEdit], caret: Int?) {
        // A caret from the core (New Block, a link to a line): editing there.
        if caret != nil { leaveBlockMode() }
        if !edits.isEmpty {
            apply(edits, selection: caret.map { Selection($0, $0) }, scroll: caret != nil)
        } else if let caret {
            let at = min(max(caret, 0), storage.length)
            textView.setSelectedRange(NSRange(location: at, length: 0))
            textView.scrollRangeToVisible(textView.selectedRange())
        }
        markSynced()
    }

    /// Tests: replace the note's text (no undo) and set the selection; the
    /// text is handed over on the next autosave, like typed text.
    public func loadForTest(_ text: String, selection: NSRange) {
        leaveBlockMode(remember: false)
        folded.removeAll()
        if session.focusAnchor != nil { setFocus(nil, notify: true) }
        replaceAll(text, caret: selection.location)
        syncedVersion = version - 1
        scheduleSave()
        delegate?.editorBecameDirty(self)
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

    /// Take the note to the heading on line `line` (the inspector's
    /// Contents): out of a focused block that doesn't hold it, the folds
    /// around it open; in block mode its block is selected, else the caret
    /// goes to its end; it comes to the top of the view, and the keyboard to
    /// the note.
    public func showHeading(line: Int) {
        guard line >= 0, line < doc.lines.count, case .heading = doc.lines[line].kind else { return }
        let end = doc.lines[line].range.upperBound
        let wasBlocks = blockMode
        if wasBlocks { leaveBlockMode(remember: false) }
        textView.setSelectedRange(NSRange(location: end, length: 0))
        revealSelection()
        if wasBlocks { enterBlockMode() }
        view.window?.makeFirstResponder(textView)
        scrollToTop(doc.lines[line].range.lowerBound)
    }

    /// Scroll so the line holding `offset` is at the top (or as near as
    /// the end of the text lets it).
    func scrollToTop(_ offset: Int) {
        guard let lm = textView.layoutManager, let tc = textView.textContainer, offset <= storage.length else { return }
        lm.ensureLayout(for: tc)
        let glyph = lm.glyphIndexForCharacter(at: min(offset, max(storage.length - 1, 0)))
        let rect = lm.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
        let y = max(rect.minY + textView.textContainerOrigin.y - 12, 0)
        textView.scroll(NSPoint(x: 0, y: y))
    }

    /// Tests: the marks hanging in the margin on line `li`, if any.
    public func hangOnLine(_ li: Int) -> String? {
        guard li < doc.lines.count else { return nil }
        return layout.lineDecor(at: doc.lines[li].range.lowerBound)?.hang
    }

    /// Tests: where character `offset` is drawn, from the column's left edge.
    public func xOnScreen(_ offset: Int) -> Double {
        guard offset < storage.length, let lm = textView.layoutManager else { return -1 }
        let g = lm.glyphIndexForCharacter(at: offset)
        let frag = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil)
        return Double(frag.minX + lm.location(forGlyphAt: g).x)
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

    public enum ClickTarget { case character(Int), checkbox(line: Int), chevron(line: Int), property(line: Int), bullet(line: Int), itemChevron(line: Int) }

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
        case let .bullet(li), let .itemChevron(li):
            guard li < doc.lines.count, let d = layout.lineDecor(at: doc.lines[li].range.lowerBound) else { return nil }
            let g = lm.glyphIndexForCharacter(at: doc.lines[li].range.lowerBound)
            let used = lm.lineFragmentUsedRect(forGlyphAt: g, effectiveRange: nil)
            if case .itemChevron = target {
                let r = EditorLayoutManager.itemChevronRect(gutterX: d.gutterX, top: used.minY, lineHeight: used.height)
                return NSPoint(x: r.midX + o.x, y: r.midY + o.y)
            }
            return NSPoint(x: d.gutterX + 9 + o.x, y: used.midY + o.y)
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
    public var firstBodyOffset: Int { session.firstBodyOffset }

    /// Replace everything without undo (opening a note).
    /// The new text is styled before it goes in, and goes in while the
    /// layout manager is detached: TextKit then lays out once, from scratch,
    /// with the right attributes (a full replacement of styled text can make
    /// it lay out within its own layout pass and throw).
    /// `caret` nil: after the frontmatter.
    func replaceAll(_ text: String, caret: Int? = 0) {
        let at = session.replaceAll(text, caret: caret)
        textView.setSelectedRange(NSRange(location: at, length: 0))
        version += 1
        syncedVersion = version
    }

    // MARK: - Styling (EditorSession)

    func styleInput(selection: Range<Int>?) -> StyleInput { session.styleInput(selection: selection) }

    var selectionRange: Range<Int> {
        let r = textView.selectedRange()
        return r.location..<NSMaxRange(r)
    }

    public func restyleAll() {
        guard textView != nil else { return }
        session.restyleAll()
    }

    func restyleForSelection(force: Bool = false) { session.restyleForSelection(force: force) }

    public func toggleFold(header: Int) { session.toggleFold(header: header) }

    // MARK: - Outline: folding and focus

    /// The focused block: its item's line (0-based) and that line's text
    /// (trimmed); nil: the whole note shows.
    public var focusAnchor: (line: Int, text: String)? {
        guard let f = session.focusAnchor, f <= storage.length else { return nil }
        let m = model(for: textView)
        let li = m.lineOf(f)
        return (li, m.lineText(li).trimmingCharacters(in: .whitespaces))
    }

    /// The focused block's path: the items above it (outermost first), then
    /// it, each as its line and its text without the marker.
    public var focusPath: [(line: Int, title: String)] {
        guard let (o, i) = session.focusedItem else { return [] }
        let m = model(for: textView)
        return (o.ancestors(i) + [i]).map { j in
            let li = o.items[j].line
            let l = m.line(li)
            let text = m.slice(l.content).trimmingCharacters(in: .whitespaces)
            return (li, text)
        }
    }

    public func toggleItemFold(start: Int) {
        guard start <= storage.length else { return }
        let fold = !folded.contains(start)
        session.setFolded(start, fold)
        if fold { keepCaretVisible(item: start) }
        rememberFolds()
    }

    public var hangsMarks: Bool { session.hangsMarks }

    public func openHeadingFold(endingAt offset: Int) {
        if session.openHeadingFold(endingAt: offset) { rememberFolds() }
    }

    public func focusItem(start: Int) {
        setFocus(start, notify: true)
    }

    /// Focus on the item whose line is `line` (nil: the whole note), as the
    /// user asked (the path bar).
    public func focus(line: Int?) {
        guard let line else { return setFocus(nil, notify: true) }
        guard line >= 0, line < doc.lines.count else { return }
        setFocus(doc.lines[line].range.lowerBound, notify: true)
    }

    /// The core's focus (a Back step, a link): the item that was `line` with
    /// `text`, found again (nil: none).
    public func applyFocus(line: Int?, text: String) {
        guard let line else {
            if session.focusAnchor != nil { setFocus(nil, notify: false) }
            return
        }
        let m = model(for: textView)
        guard let found = TextModel.findItemLine(m, m.outline, line: line, text: text) else {
            if session.focusAnchor != nil { setFocus(nil, notify: false) }
            return
        }
        let start = m.lineRange(found).lowerBound
        guard start != session.focusAnchor else { return }
        setFocus(start, notify: false)
    }

    func setFocus(_ start: Int?, notify: Bool) {
        let old = session.focusAnchor
        session.focusAnchor = start
        session.restyleAll()
        if blockMode, let (blocks, a, h, m) = currentBlocks() {
            // In block mode the focused block is selected (focusing out: the
            // blocks stay selected).
            if let start {
                let i = blocks.firstIndex { m.lineRange($0.line).lowerBound >= start } ?? 0
                selectBlocks(anchor: i, head: i, blocks, m)
                textView.scroll(.zero)
            } else {
                selectBlocks(anchor: a, head: h, blocks, m)
            }
        } else if let start {
            let sel = selectionRange
            if session.isHidden(sel.lowerBound) || sel.lowerBound < start {
                let m = model(for: textView)
                let end = m.lineRange(m.lineOf(start)).upperBound
                textView.setSelectedRange(NSRange(location: end, length: 0))
            }
            textView.scroll(.zero)
        } else if old != nil {
            textView.scrollRangeToVisible(textView.selectedRange())
        }
        if notify, old != start { delegate?.editorFocusChanged(self) }
    }

    public func runViewCommand(_ kind: ViewCommand.Kind) {
        let m = model(for: textView)
        let o = m.outline
        let li = m.lineOf(selectionRange.lowerBound)
        let start = { (i: Int) in m.lineRange(o.items[i].line).lowerBound }
        let here = o.atOrAbove(li)
        switch kind {
        case .fold:
            // An item, its parent, or a heading (Folding.swift).
            guard let (at, caret) = m.foldTarget(folded: folded, focus: session.focusAnchor, focusLines: session.outlineView.focusLines) else {
                return NSSound.beep()
            }
            if let caret { textView.setSelectedRange(NSRange(location: caret, length: 0)) }
            toggleItemFold(start: at)
        case .unfold:
            guard let at = m.unfoldTarget(folded: folded) else { return NSSound.beep() }
            toggleItemFold(start: at)
        case .foldAll:
            folded.formUnion(m.foldableStarts)
            session.restyleAll()
            keepCaretVisible()
            rememberFolds()
        case .unfoldAll:
            folded.subtract(m.foldStarts)
            session.restyleAll()
            rememberFolds()
        case .focusIn:
            guard let i = here, start(i) != session.focusAnchor else { return NSSound.beep() }
            setFocus(start(i), notify: true)
        case .focusOut:
            guard let (fo, fi) = session.focusedItem else { return NSSound.beep() }
            let parent = fo.items[fi].parent.map { doc.lines[fo.items[$0].line].range.lowerBound }
            setFocus(parent, notify: true)
        }
    }

    public func blocksMoving(_ moves: [(from: Range<Int>, by: Int)]) {
        session.pendingMoves = moves
    }

    // MARK: - Block mode

    /// Keys act on whole blocks (spec-editor.md §9.6): Escape selects the
    /// caret's block; ↑ ↓ step, ⇧↑ ⇧↓ extend; Tab ⇧Tab, ⌥⌘↑ ⌥⌘↓, ← → (fold),
    /// Delete, ⌘X ⌘C ⌘V act on the selected blocks; Return or Escape edits.
    public private(set) var blockMode = false
    /// Line starts of the anchor and head blocks.
    var blockAnchor = 0, blockHead = 0
    /// Set while the controller selects the blocks itself.
    var blockSelecting = false
    var savedSelectedAttributes: [NSAttributedString.Key: Any]?

    /// The selected blocks' first lines (0-based), as `a-b` or `a`; nil
    /// outside block mode (scenarios).
    public var blockSelectionLines: String? {
        guard blockMode, let (blocks, a, h, _) = currentBlocks() else { return nil }
        let lo = blocks[min(a, h)].line, hi = blocks[max(a, h)].line
        return lo == hi ? "\(lo)" : "\(lo)-\(hi)"
    }

    func visibleBlocks(_ m: TextModel) -> [BlockRef] { m.blockRefs(hidden: session.outlineView.hidden) }

    /// The blocks now, and the anchor's and head's indices.
    func currentBlocks() -> ([BlockRef], Int, Int, TextModel)? {
        let m = model(for: textView)
        let blocks = visibleBlocks(m)
        guard !blocks.isEmpty else { return nil }
        func index(_ start: Int) -> Int {
            if let i = blocks.firstIndex(where: { m.lineRange($0.line).lowerBound == start }) { return i }
            return TextModel.blockIndex(blocks, at: m.lineOf(min(start, m.length))) ?? 0
        }
        return (blocks, index(blockAnchor), index(blockHead), m)
    }

    public func enterBlockMode() {
        let m = model(for: textView)
        let blocks = visibleBlocks(m)
        guard !blocks.isEmpty else { return NSSound.beep() }
        let sel = selectionRange
        let a = TextModel.blockIndex(blocks, at: m.lineOf(sel.lowerBound)) ?? 0
        let h = sel.isEmpty ? a : (TextModel.blockIndex(blocks, at: m.lineOf(max(sel.upperBound - 1, sel.lowerBound))) ?? a)
        selectBlocks(anchor: a, head: h, blocks, m)
    }

    func selectBlocks(anchor a: Int, head h: Int, _ blocks: [BlockRef], _ m: TextModel) {
        blockAnchor = m.lineRange(blocks[a].line).lowerBound
        blockHead = m.lineRange(blocks[h].line).lowerBound
        if !blockMode {
            blockMode = true
            savedSelectedAttributes = textView.selectedTextAttributes
            textView.selectedTextAttributes = [.backgroundColor: NSColor.clear]
        }
        let r = m.blocksRange(blocks, min(a, h)...max(a, h))
        blockSelecting = true
        textView.setSelectedRange(NSRange(location: r.lowerBound, length: r.count), affinity: h < a ? .upstream : .downstream, stillSelecting: false)
        blockSelecting = false
        let first = blocks[min(a, h)]
        let x = first.item != nil ? (layout.lineDecor(at: m.lineRange(first.line).lowerBound)?.gutterX ?? 0) : 0
        layout.blockHighlight = (NSRange(location: r.lowerBound, length: r.count), x)
        session.restyleForSelection(force: true)
        textView.needsDisplay = true
        let head = m.lineRange(blocks[h].line)
        textView.scrollRangeToVisible(NSRange(location: head.lowerBound, length: head.count))
        delegate?.editorSelectionChanged(self)
        rememberShown()
    }

    /// Block mode ends: the caret goes to `caret`, else stays where the
    /// selection is.
    /// `remember` false: the note is going away (`load`), and how it was
    /// shown is noted already.
    func leaveBlockMode(caret: Int? = nil, remember: Bool = true) {
        guard blockMode else { return }
        blockMode = false
        layout.blockHighlight = nil
        textView.selectedTextAttributes = savedSelectedAttributes ?? textView.selectedTextAttributes
        if let caret {
            blockSelecting = true
            textView.setSelectedRange(NSRange(location: min(caret, storage.length), length: 0))
            blockSelecting = false
        }
        session.restyleForSelection(force: true)
        textView.needsDisplay = true
        if remember { rememberShown() }
    }

    /// After an edit in block mode: the blocks the selection covers now.
    func reselectBlocks() {
        guard blockMode else { return }
        let m = model(for: textView)
        let blocks = visibleBlocks(m)
        guard !blocks.isEmpty else { return leaveBlockMode() }
        let sel = selectionRange
        // The blocks whose first lines the selection spans, those under a
        // selected one counting as part of it.
        let startLine = m.lineOf(sel.lowerBound)
        let endLine = m.lineOf(max(sel.upperBound - 1, sel.lowerBound))
        let first = blocks.firstIndex { $0.line >= startLine } ?? (TextModel.blockIndex(blocks, at: startLine) ?? 0)
        var last = first
        while let next = blocks.indices.first(where: { $0 > last && blocks[$0].line >= blocks[last].lines.upperBound }), blocks[next].line <= endLine {
            last = next
        }
        let forward = blockHead >= blockAnchor
        let (a, h) = forward ? (min(first, last), max(first, last)) : (max(first, last), min(first, last))
        selectBlocks(anchor: a, head: h, blocks, m)
    }

    public func blockKey(_ key: BlockKey) {
        guard let (blocks, a, h, m) = currentBlocks() else { return leaveBlockMode() }
        let last = blocks.count - 1
        let lo = min(a, h), hi = max(a, h)
        switch key {
        case .up: selectBlocks(anchor: max(h - 1, 0), head: max(h - 1, 0), blocks, m)
        case .down: selectBlocks(anchor: min(h + 1, last), head: min(h + 1, last), blocks, m)
        case .extendUp: selectBlocks(anchor: a, head: max(h - 1, 0), blocks, m)
        case .extendDown: selectBlocks(anchor: a, head: min(h + 1, last), blocks, m)
        case .first: selectBlocks(anchor: 0, head: 0, blocks, m)
        case .last: selectBlocks(anchor: last, head: last, blocks, m)
        case .all: selectBlocks(anchor: 0, head: last, blocks, m)
        case .edit:
            leaveBlockMode(caret: m.lineRange(blocks[h].line).upperBound)
        case .leave:
            leaveBlockMode()
        case .indent, .outdent:
            guard textView.editingAllowed, blocks[lo].item != nil else { return NSSound.beep() }
            textView.run { mm, o in key == .indent ? mm.tab(options: o) : mm.shiftTab(options: o) }
        case .delete:
            guard textView.editingAllowed else { return NSSound.beep() }
            let r = m.blocksRange(blocks, lo...hi)
            var mm = m
            mm.selection = Selection(r.lowerBound, r.upperBound)
            textView.perform(mm.deleteLine())
            // The block that took their place (or the one above) is selected.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let m2 = self.model(for: self.textView)
                    let b2 = self.visibleBlocks(m2)
                    guard !b2.isEmpty, let i = TextModel.blockIndex(b2, at: m2.lineOf(self.selectionRange.lowerBound)) else { return self.leaveBlockMode() }
                    self.selectBlocks(anchor: i, head: i, b2, m2)
                }
            }
        case .paste:
            guard textView.editingAllowed, let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return NSSound.beep() }
            // Under the selected blocks, as blocks of their own.
            let end = m.blocksRange(blocks, lo...hi).upperBound
            let insert = "\n" + text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines)
            textView.perform(.edit([TextEdit(end..<end, insert)], selection: Selection(end + 1, end + insert.utf16.count), kind: .other))
        case .left:
            // Items with children and headings with sections fold; else a
            // single block's parent is selected: the item it is under, or
            // the heading whose section it is in.
            let o = m.outline
            let foldable = (lo...hi).map { m.lineRange(blocks[$0].line).lowerBound }.filter { s in
                m.canFold(line: m.lineOf(s)) && !folded.contains(s) && s != session.focusAnchor
            }
            if !foldable.isEmpty {
                folded.formUnion(foldable)
                session.restyleAll()
                rememberFolds()
                if let (b2, a2, h2, m2) = currentBlocks() { selectBlocks(anchor: a2, head: h2, b2, m2) }
            } else if lo == hi, let i = blocks[h].item, let p = o.items[i].parent,
                      let pi = blocks.firstIndex(where: { $0.item == p }) {
                selectBlocks(anchor: pi, head: pi, blocks, m)
            } else if lo == hi, session.focusAnchor == nil, blocks[h].item.map({ o.items[$0].parent == nil }) ?? true,
                      let hl = HeadingFolds.heading(above: blocks[h].line, m.doc),
                      let pi = blocks.firstIndex(where: { $0.line == hl }) {
                selectBlocks(anchor: pi, head: pi, blocks, m)
            } else {
                NSSound.beep()
            }
        case .right:
            let starts = (lo...hi).map { m.lineRange(blocks[$0].line).lowerBound }.filter { folded.contains($0) }
            guard !starts.isEmpty else { return NSSound.beep() }
            folded.subtract(starts)
            session.restyleAll()
            rememberFolds()
            if let (b2, a2, h2, m2) = currentBlocks() { selectBlocks(anchor: a2, head: h2, b2, m2) }
        }
    }

    /// The caret out of what is folded away: at the end of the folded
    /// item's own text (`item`), else of the nearest item above it that shows.
    func keepCaretVisible(item: Int? = nil) {
        let at = selectionRange.lowerBound
        guard session.isHidden(at) else { return }
        let m = model(for: textView)
        if let item, item <= m.length {
            let o = m.outline
            if let i = o.item(at: m.lineOf(item)) {
                textView.setSelectedRange(NSRange(location: m.lineRange(o.items[i].contentEnd - 1).upperBound, length: 0))
                return
            }
        }
        if let v = session.visibleOffset(at, forward: false) { textView.setSelectedRange(NSRange(location: v, length: 0)) }
    }

    /// A selection put inside hidden text (Find, a link to a line): the
    /// folds around it open; outside the focused block, the focus goes.
    func revealSelection() {
        guard !session.hiddenOffsets.isEmpty else { return }
        let at = selectionRange.lowerBound
        guard session.isHidden(at) else { return }
        let m = model(for: textView)
        let o = m.outline
        let li = m.lineOf(at)
        if let lines = session.outlineView.focusLines, !lines.contains(li) {
            setFocus(nil, notify: true)
        }
        var opened = false
        // The folded headings whose sections hold it.
        for s in session.headingFolds(around: li) {
            folded.remove(s)
            opened = true
        }
        if let i = o.atOrAbove(li) {
            for j in o.ancestors(i) + [i] {
                let s = m.lineRange(o.items[j].line).lowerBound
                if folded.contains(s) && o.items[j].line != li {
                    folded.remove(s)
                    opened = true
                }
            }
        }
        if opened {
            session.restyleAll()
            rememberFolds()
        }
    }

    func rememberFolds() {
        guard let url, !embedded else { return }
        FoldStore.remember(folded, of: url, model: model(for: textView))
    }

    /// In block mode nothing is revealed: the blocks show as they read.
    public var stylingSelection: Range<Int> { blockMode ? Self.nowhere(storage.length) : selectionRange }
    public var stylingPendingSelection: Range<Int>? { blockMode ? Self.nowhere(storage.length) : textView.pendingSelection?.range }

    /// A selection past the text: touches nothing.
    static func nowhere(_ length: Int) -> Range<Int> { (length + 1)..<(length + 1) }
    public var stylingStyle: EditorStyle { textView?.style ?? EditorStyle() }
    public var stylingDark: Bool { textView?.effectiveAppearance.isDark ?? false }
    public var stylingWidth: CGFloat { textView?.column.width ?? 600 }
    /// An embedded editor without the keyboard reveals nothing, as in
    /// Reading view (its links open with a click).
    public var stylingReading: Bool { mode == .reading || (embedded && !hasKeyboard) }

    var hasKeyboard: Bool {
        guard let textView, let window = textView.window else { return false }
        return window.firstResponder === textView
    }

    public func focusChanged() {
        guard embedded else { return }
        // After the event that moved the keyboard: a click on a link in a
        // pane without it opens the link, as drawn.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.textView != nil else { return }
                let reading = self.stylingReading
                if reading != self.styledReading {
                    self.styledReading = reading
                    self.restyleAll()
                }
                self.onHeightChange?()
            }
        }
    }

    /// Whether the text was last styled as in Reading view (embedded).
    var styledReading = true
    public var stylingNote: URL? { url }
    public func stylingDidChange() { textView?.needsDisplay = true }
    public func stylingMarginsChanged() { textView?.setNeedsDisplay(textView.visibleRect) }

    // MARK: - NSTextViewDelegate

    public func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        guard mode == .editing || restyling || externalEdit else { return false }
        if touchesHiddenFrontmatter([range]) {
            NSSound.beep()
            return false
        }
        if !restyling, !externalEdit, let mayEdit, !mayEdit(range) {
            NSSound.beep()
            return false
        }
        return true
    }

    public func textView(_ textView: NSTextView, shouldChangeTextInRanges ranges: [NSValue], replacementStrings: [String]?) -> Bool {
        guard mode == .editing || restyling || externalEdit else { return false }
        if touchesHiddenFrontmatter(ranges.map(\.rangeValue)) {
            NSSound.beep()
            return false
        }
        if !restyling, !externalEdit, let mayEdit, !ranges.allSatisfy({ mayEdit($0.rangeValue) }) {
            NSSound.beep()
            return false
        }
        return true
    }

    var externalEdit = false

    public func textDidChange(_ notification: Notification) {
        if blockMode {
            // An edit of the blocks (Tab, Move Item…): the blocks it left selected.
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.reselectBlocks() } }
        }
        if session.focusAnchor != nil, session.focusedItem == nil {
            // The focused item is gone (deleted, or no longer an item).
            setFocus(nil, notify: true)
        }
        let wasClean = !isDirty
        version += 1
        scheduleSave()
        if wasClean { delegate?.editorBecameDirty(self) }
        delegate?.editorDidEdit(self)
        if embedded { onHeightChange?() }
    }

    public func textView(_ textView: NSTextView, willChangeSelectionFromCharacterRanges old: [NSValue], toCharacterRanges new: [NSValue]) -> [NSValue] {
        guard !session.hiddenOffsets.isEmpty, new.count == 1 else { return new }
        let r = new[0].rangeValue
        let before = old.first?.rangeValue ?? r
        if r.length == 0 {
            let forward = r.location > before.location
            if let v = session.visibleOffset(r.location, forward: forward) { return [NSValue(range: NSRange(location: v, length: 0))] }
            return new
        }
        var a = r.location, b = NSMaxRange(r)
        if session.isHidden(a) { a = session.visibleOffset(a, forward: true) ?? a }
        if session.isHidden(b) { b = session.visibleOffset(b, forward: false) ?? b }
        return [NSValue(range: NSRange(location: min(a, b), length: abs(b - a)))]
    }

    public func textViewDidChangeSelection(_ notification: Notification) {
        if blockMode, !blockSelecting, !textView.isApplyingPlan {
            // Something else moved the selection (a click, Find): editing again.
            leaveBlockMode()
        }
        revealSelection()
        restyleForSelection()
        textView.linkCompletion.update(open: false)
        delegate?.editorSelectionChanged(self)
        if !blockSelecting { rememberShown() }
    }

    public func textView(_ view: NSTextView, shouldChangeTypingAttributes old: [String: Any], toAttributes new: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        var a = new
        for k in [NSAttributedString.Key.konijnHidden, .konijnReplace, .konijnLink, .konijnRevealed, .konijnPill, .konijnBlock] { a[k] = nil }
        return a
    }

    /// This editor's own undo history, not the window's: ⌘Z in the note
    /// doesn't undo a pane's edits, and a pane loading its text (a run's
    /// pane as it reports) doesn't clear the note's history.
    private let undoHistory = UndoManager()

    public func undoManager(for view: NSTextView) -> UndoManager? { undoHistory }

    // MARK: - The text

    public var noteText: String { storage.string }

    /// The text changed since it was last loaded or handed over.
    public var isDirty: Bool { version != syncedVersion }

    /// The text was handed over (or agrees with the core's again).
    public func markSynced() {
        syncedVersion = version
        saveTimer?.invalidate()
        saveTimer = nil
    }

    /// Replace the text with `text` as one undoable step of minimal line
    /// edits that works in Reading view too and doesn't move the view
    /// (property checkboxes, Mark as Checklist).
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

    /// Hand the text over now if it changed (the delegate sends it).
    public func saveNow() {
        saveTimer?.invalidate()
        saveTimer = nil
        guard isDirty, url != nil else { return }
        delegate?.editorWantsSave(self)
    }

    // MARK: - Modes

    public func setMode(_ m: EditorMode) {
        guard m != mode else { return }
        mode = m
        updateEditable()
        restyleAll()
        if view.window?.firstResponder === textView || view.window?.isKeyWindow == true {
            view.window?.makeFirstResponder(textView)
        }
    }

    func updateEditable() {
        textView.isEditable = mode == .editing && !readOnly
        textView.isSelectable = true
    }

    // MARK: - Moving

    public func focusBody() {
        view.window?.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: firstBodyOffset, length: 0))
    }

    // MARK: - EditorTextViewDelegate

    public func model(for view: EditorTextView) -> TextModel {
        let r = view.selectedRange()
        return TextModel(text: storage.string as NSString, doc: doc, selection: Selection(r.location, NSMaxRange(r)))
    }

    public var editOptions: EditOptions {
        EditOptions(autoPair: settings.autoPair, indentUnit: settings.indentUnit, editing: mode == .editing,
                    folded: session.folded, focusRoot: session.focusAnchor)
    }

    public var isReading: Bool { mode == .reading }

    public func openLink(_ target: LinkTarget.Kind) {
        delegate?.editor(self, open: target)
    }

    // MARK: - Attachments

    /// Pastes and drops waiting for the host's links: where each lands,
    /// what to paste instead if nothing could be attached, and a temporary
    /// folder (promised files) to remove once the answer is in.
    private struct PendingAttachment {
        var range: NSRange
        var fallback: String?
        var cleanup: URL?
    }

    private var pendingAttachments: [UInt64: PendingAttachment] = [:]

    public func attach(_ items: [PastedItem], at range: NSRange, fallback: String?, cleanup: URL?) -> Bool {
        guard !items.isEmpty, let request = delegate?.editor(self, attach: items) else { return false }
        pendingAttachments[request] = PendingAttachment(range: range, fallback: fallback, cleanup: cleanup)
        return true
    }

    /// Whether a paste or drop still waits for its links.
    public var awaitsAttachments: Bool { !pendingAttachments.isEmpty }

    /// Whether the editor still waits for request `request`'s links.
    public func awaitsAttachment(_ request: UInt64) -> Bool {
        pendingAttachments[request] != nil
    }

    /// The host's answer to `request`: the links to insert where the paste
    /// or drop happened (empty: nothing was attached, the fallback goes in).
    public func attached(_ request: UInt64, text: String) {
        guard let p = pendingAttachments.removeValue(forKey: request) else { return }
        if let dir = p.cleanup { try? FileManager.default.removeItem(at: dir) }
        let insert = text.isEmpty ? (p.fallback ?? "") : text
        guard !insert.isEmpty else { return }
        textView.insertPasted(insert, at: p.range, plain: !text.isEmpty)
    }

    /// Another note came: answers for the last one are not inserted.
    public func cancelAttachments() {
        for p in pendingAttachments.values {
            if let dir = p.cleanup { try? FileManager.default.removeItem(at: dir) }
        }
        pendingAttachments = [:]
    }

    public func completionHandles(_ selector: Selector) -> Bool {
        textView.linkCompletion.handles(selector)
    }

    public func applyEdits(_ edits: [TextEdit], selection: Selection?) {
        if let mayEdit, !edits.allSatisfy({ mayEdit(NSRange(location: $0.range.lowerBound, length: $0.range.count)) }) {
            NSSound.beep()
            return
        }
        let clean = !isDirty
        guard apply(edits, selection: selection, scroll: false) else { return }
        delegate?.editor(self, clicked: edits, clean: clean)
    }

    var lastDark: Bool?

    public func appearanceChanged() {
        let dark = textView.effectiveAppearance.isDark
        guard dark != lastDark else { return }
        lastDark = dark
        restyleAll()
    }
}

extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
}

/// An embedded editor's view: the text view, as wide as it is; the host
/// gives it the text's height (`EditorController.fittingHeight`).
final class EmbeddedEditorView: NSView {
    override var isFlipped: Bool { true }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        for v in subviews where v.frame.width != bounds.width { v.frame.size.width = bounds.width }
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
#endif
