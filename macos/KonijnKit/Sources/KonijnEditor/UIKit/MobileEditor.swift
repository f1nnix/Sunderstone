#if os(iOS)
// The Live Preview editor on iOS: a UITextView on TextKit 1 over the
// session's storage, layout manager and container, so the styling, layout
// and drawing are the Mac's own; Return, Delete and typing go through the
// same commands (lists continue, pairs close, tables edit by cell), taps on
// checkboxes, chevrons, links and file cards do what clicks do on the Mac.
// Keys, the keyboard bar, link completion and wide tables are in the files
// beside this one.
//
// The note's text lives here; the Rust core keeps the file in step, as on
// the Mac (EditorController): the host loads the core's text (`load`),
// applies its edits (`applyCoreEdits`) and hands the text back when the
// editor asks (`delegate.editorWantsSave`: 600 ms after typing stops, and
// at once when the app goes to the background), then calls `markSynced`.
// Nothing here reads or writes files.
//
// Embedded (`init(embedded: true)`: a pane's document in the Panes view):
// no scrolling of its own (the host sizes it, `fittingHeight`), no keyboard
// bar or find, a margin of its own; `mayEdit` keeps typing out of what the
// host says can't change, and a checkbox's click goes to the host as edits
// (`delegate.editor(_:clicked:clean:)`).

public import UIKit
public import KonijnCore
public import KonijnMarkdown

@MainActor
public protocol MobileEditorDelegate: AnyObject {
    /// A link or a file card was tapped.
    func editor(_ editor: MobileEditorController, open link: LinkTarget.Kind)
    /// The text changed since it was last loaded or handed over: hand it
    /// over now, then `markSynced()`.
    func editorWantsSave(_ editor: MobileEditorController)
    /// The selection moved.
    func editorSelectionChanged(_ editor: MobileEditorController)
    /// The keyboard came up (true) or went (false).
    func editor(_ editor: MobileEditorController, editing: Bool)
    /// A tap changed the text at once (a checkbox): `edits` are in the
    /// coordinates of the text before them; `clean`: nothing was unsent
    /// before.
    func editor(_ editor: MobileEditorController, clicked edits: [TextEdit], clean: Bool)
    /// The user focused a block (`focusAnchor`), or the whole note again.
    func editorFocusChanged(_ editor: MobileEditorController)
    /// The first edit since the text was loaded or handed over (also a
    /// core edit being applied: the host checks `isDirty` a turn later).
    func editorBecameDirty(_ editor: MobileEditorController)
}

extension MobileEditorDelegate {
    public func editorFocusChanged(_ editor: MobileEditorController) {}
    public func editorBecameDirty(_ editor: MobileEditorController) {}
    public func editorSelectionChanged(_ editor: MobileEditorController) {}
    public func editor(_ editor: MobileEditorController, editing: Bool) {}
    /// A note's editor hands taps over with its typing (autosave).
    public func editor(_ editor: MobileEditorController, clicked edits: [TextEdit], clean: Bool) {}
}

@MainActor
public final class MobileEditorController: UIViewController, UITextViewDelegate, UIGestureRecognizerDelegate,
    EditorSessionHost {
    public let session = EditorSession()
    public private(set) var textView: UITextView!
    public weak var delegate: (any MobileEditorDelegate)?
    /// A pane's document: sized by its host, no keyboard bar (see above).
    public let embedded: Bool
    /// Note names for `[[` completion.
    public var completions: ((String) -> [String])?
    public var resolver: (any LinkResolver)? {
        get { session.resolver }
        set {
            session.resolver = newValue
            if isViewLoaded { session.restyleAll() }
        }
    }
    public var settings = Settings() {
        didSet { if isViewLoaded, settings != oldValue { applySettings() } }
    }
    /// Whether the user may change `range` (typing, a tap on a checkbox);
    /// the host's own changes always go in.
    public var mayEdit: ((NSRange) -> Bool)?
    /// The text's height changed (embedded: the host sizes the view).
    public var onHeightChange: ((CGFloat) -> Void)?
    /// Done: hide the keyboard, the note back to reading.
    public func endEditing() {
        focusWhenShown = false
        if isViewLoaded { textView.resignFirstResponder() }
    }
    /// Find in Note: the system's find bar (⌘F on a keyboard). From a menu,
    /// once the menu has gone (a bar asked for while it closes doesn't show).
    public func showFind(replace: Bool = false) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            self?.textView.findInteraction?.presentFindNavigator(showingReplace: replace)
        }
    }
    /// The note's file (nil: no note).
    public var url: URL?
    /// Not UTF-8 (or a read-only pane): shown, never edited.
    public var readOnly = false {
        didSet { if readOnly != oldValue, isViewLoaded { updateEditable() } }
    }
    /// A hardware-keyboard shortcut is about to run an editor command (by id).
    public var onKeyCommand: ((String) -> Void)?
    /// The keyboard was asked for before the note was on screen.
    var focusWhenShown = false
    var style = EditorStyle()
    /// Changes whenever the text does.
    public internal(set) var version = 0
    /// `version` when the text was last loaded or handed over.
    var syncedVersion = 0
    var saveTimer: Timer?
    var pendingSelection: Selection?
    /// Set while the controller applies an edit plan itself.
    var applying = false
    var lastLayoutWidth: CGFloat = 0
    var lastHeight: CGFloat = 0
    static let topInset: CGFloat = 12
    lazy var completion = MobileLinkCompletion(editor: self)
    lazy var bindings: [KeyBinding] = Self.resolveKeys().filter { !takenKeys.contains($0.keys) }
    lazy var editorKeyCommands: [UIKeyCommand] = makeKeyCommands()
    /// Keys that commands outside the editor (the app's menu bar) have
    /// taken from its commands.
    public var takenKeys: Set<String> = [] {
        didSet {
            guard takenKeys != oldValue else { return }
            bindings = Self.resolveKeys().filter { !takenKeys.contains($0.keys) }
            editorKeyCommands = makeKeyCommands()
        }
    }
    var undoItem: UIBarButtonItem?
    /// The iPhone bar's undo button.
    var undoButton: UIButton?
    /// The caret as last seen (which way it moved, to step over what is hidden).
    var lastCaret = 0
    var tablePan: UIPanGestureRecognizer?
    var panTable: EditorLayoutManager.TableExtent?
    var panStart: CGFloat = 0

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
    /// edit, saved as typing is.
    public func applyPropertyEdit(_ text: String) {
        loadViewIfNeeded()
        let edits = Merge.edits(from: session.storage.string, to: text).map { TextEdit($0.range, $0.text) }
        guard !edits.isEmpty else { return }
        let r = textView.selectedRange
        let wasEditable = textView.isEditable
        textView.isEditable = true
        _ = perform(.edit(edits, selection: mapSelection(Selection(r.location, NSMaxRange(r)), through: edits), kind: .other), scroll: false, save: true)
        textView.isEditable = wasEditable
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    public override func loadView() {
        session.host = self
        let tv = MobileTextView(frame: .zero, textContainer: session.container)
        tv.editor = self
        tv.delegate = self
        tv.keyboardDismissMode = .interactive
        tv.smartQuotesType = .no
        tv.smartDashesType = .no
        tv.smartInsertDeleteType = .no
        tv.backgroundColor = embedded ? .clear : .systemBackground
        tv.linkTextAttributes = [:]
        if embedded {
            tv.isScrollEnabled = false
            tv.alwaysBounceVertical = false
        } else {
            tv.alwaysBounceVertical = true
            tv.isFindInteractionEnabled = true
            tv.contentInsetAdjustmentBehavior = .automatic
        }
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.delegate = self
        tv.addGestureRecognizer(tap)
        // The text view's own taps (caret, selection) wait for ours, which
        // fails at once unless a checkbox, link or card is under the finger.
        for g in tv.gestureRecognizers ?? [] where g !== tap { g.require(toFail: tap) }
        textView = tv
        let root = UIView()
        root.backgroundColor = embedded ? .clear : .systemBackground
        tv.frame = root.bounds
        tv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        root.addSubview(tv)
        root.addSubview(completion.container)
        view = root
        installTableScroll()
        if !embedded { installKeyboardBar() }
        applySettings()
        updateEditable()
        let center = NotificationCenter.default
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willResignActiveNotification] {
            center.addObserver(self, selector: #selector(leavingForeground), name: name, object: nil)
        }
    }

    /// The app is going to the background (or another app is coming over it).
    @objc func leavingForeground() { saveNow() }

    public override var keyCommands: [UIKeyCommand]? { textView.isFirstResponder ? editorKeyCommands : [] }

    public override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(completionKey(_:)): completion.isOpen
        case #selector(keyCommandFired(_:)): textView.isFirstResponder && textView.isEditable
        default: super.canPerformAction(action, withSender: sender)
        }
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if focusWhenShown {
            focusWhenShown = false
            textView.becomeFirstResponder()
        }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutColumn()
        if completion.isOpen { completion.place() }
        reportHeight()
    }

    public override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if previous?.userInterfaceStyle != traitCollection.userInterfaceStyle {
            session.restyleAll()
        }
    }

    func applySettings() {
        // The Mac's sizes scaled to iOS's body text (17 pt at the default size).
        let body = UIFont.preferredFont(forTextStyle: .body).pointSize
        let scale = body / EditorStyle.baseBodySize * CGFloat(min(max(settings.textScale, 0.5), 2))
        style = EditorStyle(scale: scale, topInset: embedded ? 4 : Self.topInset, serifHeadings: settings.serifHeadings)
        textView.typingAttributes = EditorSession.baseAttributes(style)
        lastLayoutWidth = 0
        layoutColumn()
        session.restyleAll()
    }

    /// The text column: the readable width, centred, or the screen less its
    /// margins on a phone (a pane: its own margins).
    func layoutColumn() {
        let width = textView.bounds.width
        guard width > 0, abs(width - lastLayoutWidth) > 0.5 else { return }
        lastLayoutWidth = width
        // A note's column leaves the marks hanging room on the left.
        let leading: CGFloat = embedded ? 16 : EditorStyle.hangMargin - 8, trailing: CGFloat = embedded ? 16 : 20
        var column = width - leading - trailing
        if settings.readableLineLength, !embedded { column = min(column, style.readableWidth) }
        column = max(column, 100)
        let left = max(((width - column) / 2).rounded(), min(leading, width - column))
        let top = embedded ? 4 : Self.topInset
        session.container.size = CGSize(width: column, height: .greatestFiniteMagnitude)
        textView.textContainerInset = UIEdgeInsets(top: top, left: left, bottom: embedded ? 8 : 80, right: max(width - column - left, 0))
        session.layout.containerOrigin = CGPoint(x: left, y: top)
        if abs(session.lastStyledWidth - column) > 0.5 { session.restyleAll() }
    }

    /// How tall the text is with its insets, at the current width (an
    /// embedded editor's host gives it this height).
    public var fittingHeight: CGFloat {
        guard isViewLoaded else { return 0 }
        // (A text view that doesn't scroll gives its container its own
        // height: the text is laid out to the end here.)
        if session.container.size.height < 1e6 {
            session.container.size = CGSize(width: session.container.size.width, height: .greatestFiniteMagnitude)
        }
        session.layout.ensureLayout(for: session.container)
        let used = session.layout.usedRect(for: session.container)
        // The empty line after a final newline (and an empty text) has a line too.
        let extra = session.layout.extraLineFragmentRect.height
        let inset = textView.textContainerInset
        return ceil(max(used.maxY, extra > 0 ? session.layout.extraLineFragmentRect.maxY : 0) + inset.top + inset.bottom)
    }

    func reportHeight() {
        guard embedded, let onHeightChange, textView.bounds.width > 0 else { return }
        let h = fittingHeight
        guard abs(h - lastHeight) > 0.5 else { return }
        lastHeight = h
        onHeightChange(h)
    }

    func updateEditable() {
        textView.isEditable = !readOnly
        textView.isSelectable = true
    }

    // MARK: - Content from the core

    /// Show `text` (a note opened, or reloaded): no undo, nothing to hand
    /// over. `caret` nil: after the front matter, the view at the top.
    public func load(_ text: String, url: URL?, caret: Int? = nil) {
        loadViewIfNeeded()
        saveTimer?.invalidate()
        saveTimer = nil
        if url != self.url { showsFrontmatter = false }
        completion.close()
        session.folded.removeAll()
        session.focusAnchor = nil
        session.layout.tableOffsets.removeAll()
        self.url = url
        swapText(text, caret: caret)
        restoreFolds()
        session.restyleForSelection(force: true)
        textView.undoManager?.removeAllActions()
        version += 1
        syncedVersion = version
        if !embedded {
            if caret == nil {
                textView.setContentOffset(CGPoint(x: 0, y: -textView.adjustedContentInset.top), animated: false)
            } else {
                textView.scrollRangeToVisible(textView.selectedRange)
            }
        }
        updateBar()
        reportHeight()
    }

    /// The core changed the text: `edits` (UTF-16 ranges of the text now,
    /// in order) as one undoable step that keeps the view where it is; the
    /// caret goes to `caret` if given. The text then agrees with the
    /// core's: nothing to hand over.
    public func applyCoreEdits(_ edits: [TextEdit], caret: Int?) {
        loadViewIfNeeded()
        if !edits.isEmpty {
            let r = textView.selectedRange
            let sel = caret.map { Selection($0, $0) } ?? mapSelection(Selection(r.location, NSMaxRange(r)), through: edits)
            let wasEditable = textView.isEditable
            textView.isEditable = true
            perform(.edit(edits, selection: sel, kind: .other), scroll: caret != nil, save: false)
            textView.isEditable = wasEditable
        } else if let caret {
            let at = min(max(caret, 0), session.storage.length)
            textView.selectedRange = NSRange(location: at, length: 0)
            textView.scrollRangeToVisible(textView.selectedRange)
        }
        markSynced()
    }

    /// Replace the text with `text` as one undoable step of minimal line
    /// edits that keeps the view where it is (a pane's new document).
    public func applyAnywhere(_ text: String) {
        let edits = Merge.edits(from: session.storage.string, to: text).map { TextEdit($0.range, $0.text) }
        guard !edits.isEmpty else { return }
        applyCoreEdits(edits, caret: nil)
    }

    /// Swap the whole text, the caret at `caret` (nil: after the
    /// properties). The keyboard is told, and the selection never points
    /// past the end meanwhile: UIKit asks for the selected text from its own
    /// queue (candidates, dictation) and throws on a range that is gone.
    @discardableResult
    func swapText(_ text: String, caret: Int?) -> Int {
        let input = textView.inputDelegate
        input?.selectionWillChange(textView)
        input?.textWillChange(textView)
        textView.unmarkText()
        textView.selectedRange = NSRange(location: 0, length: 0)
        let at = session.replaceAll(text, caret: caret)
        textView.selectedRange = NSRange(location: at, length: 0)
        input?.textDidChange(textView)
        input?.selectionDidChange(textView)
        return at
    }

    func scheduleSave() {
        saveTimer?.invalidate()
        saveTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveNow() }
        }
    }

    /// Hand the text over now if it changed (the delegate sends it).
    public func saveNow() {
        saveTimer?.invalidate()
        saveTimer = nil
        guard isDirty, url != nil else { return }
        delegate?.editorWantsSave(self)
    }

    // MARK: - The text

    public var noteText: String { session.storage.string }

    /// The text changed since it was last loaded or handed over.
    public var isDirty: Bool { version != syncedVersion }

    /// The text changed: the first change since it was synced tells the
    /// delegate.
    private func bumpVersion() {
        let wasClean = !isDirty
        version += 1
        if wasClean { delegate?.editorBecameDirty(self) }
    }

    /// The text was handed over (or agrees with the core's again).
    public func markSynced() {
        syncedVersion = version
        saveTimer?.invalidate()
        saveTimer = nil
    }

    // MARK: - EditorSessionHost

    public var stylingSelection: Range<Int> {
        let r = textView?.selectedRange ?? NSRange(location: 0, length: 0)
        return r.location..<NSMaxRange(r)
    }
    public var stylingPendingSelection: Range<Int>? { pendingSelection?.range }
    public var stylingStyle: EditorStyle { style }
    public var stylingDark: Bool { traitCollection.userInterfaceStyle == .dark }
    public var stylingWidth: CGFloat { session.container.size.width }
    /// Until the keyboard is up, the note shows rendered, with no markup
    /// revealed around the caret.
    public var stylingReading: Bool { !(textView?.isFirstResponder ?? false) }
    public var stylingNote: URL? { url }
    public func stylingDidChange() {
        textView?.setNeedsDisplay()
        reportHeight()
    }

    public func stylingMarginsChanged() {
        // UITextView draws its text in a view of its own (TextKit 1's
        // container view), which redraws only the restyled lines' rects.
        guard let tv = textView else { return }
        for v in tv.subviews where String(describing: type(of: v)).contains("TextContainerView") { v.setNeedsDisplay() }
    }

    // MARK: - Editing

    public var options: EditOptions {
        EditOptions(autoPair: settings.autoPair, indentUnit: settings.indentUnit, editing: true, folded: session.folded,
                    focusRoot: session.focusAnchor)
    }

    /// Tests: replace the note's text (no undo) and set the selection; the
    /// text is handed over on the next autosave, like typed text.
    public func loadForTest(_ text: String, selection: NSRange) {
        loadViewIfNeeded()
        session.folded.removeAll()
        if session.focusAnchor != nil { setFocus(nil, notify: true) }
        swapText(text, caret: selection.location)
        textView.selectedRange = selection
        textView.undoManager?.removeAllActions()
        session.restyleForSelection(force: true)
        bumpVersion()
        scheduleSave()
    }

    public var model: TextModel {
        let r = textView.selectedRange
        return TextModel(text: session.storage.string as NSString, doc: session.doc, selection: Selection(r.location, NSMaxRange(r)))
    }

    /// Return, Delete and typed characters go through the editor's commands.
    public func textView(_ tv: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        guard !applying else { return true }
        if let mayEdit, !mayEdit(range) { return false }
        // Before the hidden front matter's end: it would break the YAML unseen.
        if let end = session.hiddenFrontmatterEnd, range.location < end, !(tv.undoManager?.isUndoing ?? false) { return false }
        guard tv.markedTextRange == nil else { return true }
        // Return (or Tab) with the note list showing takes the chosen note.
        if completion.isOpen, text == "\n" || text == "\t" {
            completion.accept(completion.selected)
            return false
        }
        var m = model
        let plan: EditPlan
        let selected = tv.selectedRange
        var typed = false
        if text == "\n" {
            // At a folded heading's end: its section opens, so the new line shows.
            if selected.length == 0, session.openHeadingFold(endingAt: selected.location) {
                rememberFolds()
                m = model
            }
            plan = m.newline(options: options)
        } else if text == "\t" {
            plan = m.tab(options: options)
        } else if text.isEmpty, range.length > 0, selected.length == 0, NSMaxRange(range) == selected.location {
            m.selection = .caret(selected.location)
            plan = m.backspace(options: options)
            typed = true
        } else if text.utf16.count == 1 || text.count == 1, range == selected {
            plan = m.type(text, options: options)
            typed = true
        } else {
            return true
        }
        perform(plan)
        if typed { completion.update(open: true) }
        return false
    }

    public func textViewDidChange(_ tv: UITextView) {
        if session.focusAnchor != nil, session.focusedItem == nil { setFocus(nil, notify: true) }
        bumpVersion()
        scheduleSave()
        updateBar()
        reportHeight()
    }

    public func textViewDidChangeSelection(_ tv: UITextView) {
        if !applying {
            let old = lastCaret
            lastCaret = tv.selectedRange.location
            keepSelectionVisible(from: old)
        }
        session.restyleForSelection()
        delegate?.editorSelectionChanged(self)
        guard !applying else { return }
        revealCaretInTable()
        completion.update(open: false)
    }

    public func textViewDidBeginEditing(_ tv: UITextView) {
        session.restyleAll()
        delegate?.editor(self, editing: true)
    }

    public func textViewDidEndEditing(_ tv: UITextView) {
        delegate?.editor(self, editing: false)
        completion.close()
        session.restyleAll()
        saveNow()
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if completion.isOpen { completion.place() }
    }

    /// The edit menu (a long press, a selection) gets the table commands in
    /// a table.
    public func textView(_ tv: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard tv.isEditable, model.inTable else { return UIMenu(children: suggestedActions) }
        let table = EditorCommands.table.map { c in UIAction(title: c.name) { [weak self] _ in self?.run(c.id) } }
        return UIMenu(children: suggestedActions + [UIMenu(title: "Table", image: UIImage(systemName: "tablecells"), children: table)])
    }

    /// Apply a command's plan as one undoable step (`save`: it is the
    /// user's, to be handed over).
    @discardableResult
    public func perform(_ plan: EditPlan) -> Bool {
        perform(plan, scroll: true, save: true)
    }

    @discardableResult
    func perform(_ plan: EditPlan, scroll: Bool, save: Bool) -> Bool {
        switch plan {
        case .none:
            return true
        case let .select(sel):
            select(sel, scroll: scroll)
            return true
        case let .edit(edits, sel, _):
            guard !edits.isEmpty else {
                select(sel, scroll: scroll)
                return true
            }
            if save, let mayEdit, !edits.allSatisfy({ mayEdit(NSRange(location: $0.range.lowerBound, length: $0.range.count)) }) {
                return false
            }
            let sorted = edits.sorted { $0.range.lowerBound < $1.range.lowerBound }
            applying = true
            pendingSelection = sel
            textView.undoManager?.beginUndoGrouping()
            for e in sorted.reversed() {
                guard let start = textView.position(from: textView.beginningOfDocument, offset: e.range.lowerBound),
                      let end = textView.position(from: start, offset: e.range.count),
                      let r = textView.textRange(from: start, to: end) else { continue }
                textView.replace(r, withText: e.text)
            }
            textView.undoManager?.endUndoGrouping()
            pendingSelection = nil
            applying = false
            select(sel, scroll: scroll)
            bumpVersion()
            if save { scheduleSave() }
            revealCaretInTable()
            updateBar()
            reportHeight()
            return true
        }
    }

    func select(_ sel: Selection, scroll: Bool = true) {
        let r = sel.range
        textView.selectedRange = NSRange(location: min(r.lowerBound, session.storage.length), length: min(r.count, max(session.storage.length - r.lowerBound, 0)))
        if scroll { textView.scrollRangeToVisible(textView.selectedRange) }
    }

    // MARK: - Taps

    enum TapTarget {
        case hit(EditorLayoutManager.Hit)
        case link(LinkTarget.Kind)
    }

    func target(at pointInView: CGPoint) -> TapTarget? {
        let inset = textView.textContainerInset
        let p = CGPoint(x: pointInView.x - inset.left, y: pointInView.y - inset.top)
        if let hit = session.layout.hit(at: p) {
            if case .caret = hit { return nil }
            return .hit(hit)
        }
        // A rendered (not revealed) link under the finger.
        let s = session.storage
        guard s.length > 0 else { return nil }
        var fraction: CGFloat = 0
        let ci = session.layout.characterIndex(for: p, in: session.container, fractionOfDistanceBetweenInsertionPoints: &fraction)
        guard ci < s.length else { return nil }
        let glyphs = session.layout.glyphRange(forCharacterRange: NSRange(location: ci, length: 1), actualCharacterRange: nil)
        let rect = session.layout.boundingRect(forGlyphRange: glyphs, in: session.container)
        guard rect.insetBy(dx: -4, dy: -4).contains(p),
              let link = s.attribute(.konijnLink, at: ci, effectiveRange: nil) as? LinkTarget,
              s.attribute(.konijnRevealed, at: ci, effectiveRange: nil) == nil else { return nil }
        return .link(link.kind)
    }

    public func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === tablePan, let pan = g as? UIPanGestureRecognizer { return tablePanShouldBegin(pan) }
        guard g.view === textView, g is UITapGestureRecognizer else { return true }
        return target(at: g.location(in: textView)) != nil
    }

    @objc func tapped(_ g: UITapGestureRecognizer) {
        guard let t = target(at: g.location(in: textView)) else { return }
        switch t {
        case let .link(kind):
            delegate?.editor(self, open: kind)
        case let .hit(.open(kind)):
            delegate?.editor(self, open: kind)
        case let .hit(.checkbox(box)):
            guard !readOnly else { return }
            var m = model
            m.selection = .caret(textView.selectedRange.location)
            click(m.clickCheckbox(at: box, options: options))
        case let .hit(.chevron(header)):
            session.toggleFold(header: header)
            reportHeight()
        case let .hit(.itemChevron(start)):
            toggleItemFold(start: start)
        case let .hit(.bullet(start)):
            setFocus(start, notify: true)
        case let .hit(.toggleProperty(r)):
            guard !readOnly else { return }
            let v = model.slice(r).lowercased() == "true" ? "false" : "true"
            let sel = textView.selectedRange
            click(.edit([TextEdit(r, v)], selection: Selection(sel.location, NSMaxRange(sel)), kind: .other))
        case .hit(.caret):
            break
        }
    }

    /// A tap on the checkbox whose `[` is at `box`, as a finger's
    /// (scenarios).
    public func tapCheckbox(at box: Int) {
        loadViewIfNeeded()
        var m = model
        m.selection = .caret(textView.selectedRange.location)
        click(m.clickCheckbox(at: box, options: options))
    }

    /// A tap's change (a checkbox, a property toggle): applied, and told
    /// to the delegate as exact edits.
    func click(_ plan: EditPlan) {
        guard case let .edit(edits, _, _) = plan, !edits.isEmpty else {
            perform(plan)
            return
        }
        if let mayEdit, !edits.allSatisfy({ mayEdit(NSRange(location: $0.range.lowerBound, length: $0.range.count)) }) { return }
        let clean = !isDirty
        let wasEditable = textView.isEditable
        // The note stays where it is: a tick never scrolls.
        let offset = textView.contentOffset
        textView.isEditable = true
        let done = perform(plan, scroll: false, save: true)
        textView.isEditable = wasEditable
        if !embedded, textView.contentOffset != offset {
            textView.setContentOffset(offset, animated: false)
        }
        guard done else { return }
        delegate?.editor(self, clicked: edits, clean: clean)
    }
}
#endif
