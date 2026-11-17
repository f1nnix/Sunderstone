#if os(iOS)
// The Live Preview editor on iOS: a UITextView on TextKit 1 over the
// session's storage, layout manager and container, so the styling, layout
// and drawing are the Mac's own; Return, Delete and typing go through the
// same commands (lists continue, pairs close, tables edit by cell), taps on
// checkboxes, chevrons, links and file cards do what clicks do on the Mac.

public import UIKit
public import LarchCore
public import LarchMarkdown

@MainActor
public final class MobileEditorController: UIViewController, UITextViewDelegate, UIGestureRecognizerDelegate,
    EditorSessionHost, NoteTextHost {
    public let session = EditorSession()
    public private(set) var textView: UITextView!
    public var resolver: (any LinkResolver)? {
        get { session.resolver }
        set {
            session.resolver = newValue
            if isViewLoaded { session.restyleAll() }
        }
    }
    public var settings = Settings() {
        didSet { if isViewLoaded { applySettings() } }
    }
    /// A link or a file card was tapped.
    public var onOpenLink: ((LinkTarget.Kind) -> Void)?
    public private(set) var sync: NoteSync?
    public var url: URL? { sync?.url }
    var style = EditorStyle()
    var version = 0
    var savedVersion = 0
    var saveTimer: Timer?
    var pendingSelection: Selection?
    /// Set while the controller applies an edit plan itself.
    var applying = false
    var lastLayoutWidth: CGFloat = 0
    static let topInset: CGFloat = 12

    public override func loadView() {
        session.host = self
        let tv = UITextView(frame: .zero, textContainer: session.container)
        tv.delegate = self
        tv.alwaysBounceVertical = true
        tv.keyboardDismissMode = .interactive
        tv.smartQuotesType = .no
        tv.smartDashesType = .no
        tv.smartInsertDeleteType = .no
        tv.backgroundColor = .systemBackground
        tv.linkTextAttributes = [:]
        tv.isFindInteractionEnabled = true
        tv.contentInsetAdjustmentBehavior = .automatic
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.delegate = self
        tv.addGestureRecognizer(tap)
        // The text view's own taps (caret, selection) wait for ours, which
        // fails at once unless a checkbox, link or card is under the finger.
        for g in tv.gestureRecognizers ?? [] where g !== tap { g.require(toFail: tap) }
        textView = tv
        view = tv
        applySettings()
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutColumn()
    }

    public override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if previous?.userInterfaceStyle != traitCollection.userInterfaceStyle { session.restyleAll() }
    }

    func applySettings() {
        // The Mac's sizes scaled to iOS's body text (17 pt at the default size).
        let body = UIFont.preferredFont(forTextStyle: .body).pointSize
        let scale = body / 13 * CGFloat(min(max(settings.textScale, 0.5), 2))
        style = EditorStyle(scale: scale, titleTop: Self.topInset, serifHeadings: settings.serifHeadings)
        textView.typingAttributes = EditorSession.baseAttributes(style)
        lastLayoutWidth = 0
        layoutColumn()
        session.restyleAll()
    }

    /// The text column: the readable width, centred, or the screen less its
    /// margins on a phone.
    func layoutColumn() {
        let width = textView.bounds.width
        guard width > 0, abs(width - lastLayoutWidth) > 0.5 else { return }
        lastLayoutWidth = width
        let margin: CGFloat = 20
        var column = width - 2 * margin
        if settings.readableLineLength { column = min(column, style.readableWidth) }
        column = max(column, 100)
        let left = ((width - column) / 2).rounded()
        session.container.size = CGSize(width: column, height: .greatestFiniteMagnitude)
        textView.textContainerInset = UIEdgeInsets(top: Self.topInset, left: left, bottom: 80, right: max(width - column - left, 0))
        session.layout.containerOrigin = CGPoint(x: left, y: Self.topInset)
        if abs(session.lastStyledWidth - column) > 0.5 { session.restyleAll() }
    }

    // MARK: - Opening and saving

    /// Open `url` (nil: no note), the caret after its properties.
    public func open(_ url: URL?) {
        loadViewIfNeeded()
        saveNow()
        session.folded.removeAll()
        guard let url, let file = try? Disk.readNote(url) else {
            sync = nil
            session.replaceAll("")
            return
        }
        let s = NoteSync(url: url, file: file)
        s.host = self
        sync = s
        let at = session.replaceAll(file.text, caret: nil)
        textView.selectedRange = NSRange(location: at, length: 0)
        session.restyleForSelection(force: true)
        textView.undoManager?.removeAllActions()
        version += 1
        savedVersion = version
    }

    func scheduleSave() {
        saveTimer?.invalidate()
        saveTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveNow() }
        }
    }

    public func saveNow() {
        saveTimer?.invalidate()
        saveTimer = nil
        sync?.save()
    }

    /// Check the file for changes made elsewhere (cheap when unchanged).
    @discardableResult
    public func syncWithDisk() -> DiskStatus { sync?.syncWithDisk() ?? .unchanged }

    // MARK: - NoteTextHost

    public var noteText: String { session.storage.string }
    public var isDirty: Bool { version != savedVersion }
    public func markSaved() { savedVersion = version }

    public func applyExternal(_ text: String) {
        let edits = Merge.edits(from: session.storage.string, to: text).map { TextEdit($0.range, $0.text) }
        guard !edits.isEmpty else { return }
        let r = textView.selectedRange
        perform(.edit(edits, selection: mapSelection(Selection(r.location, NSMaxRange(r)), through: edits), kind: .other))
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
    public func stylingDidChange() { textView?.setNeedsDisplay() }

    // MARK: - Editing

    public var options: EditOptions { EditOptions(autoPair: settings.autoPair, indentUnit: settings.indentUnit, editing: true) }

    /// Tests: replace the note's text (no undo, unsaved) and set the selection.
    public func loadForTest(_ text: String, selection: NSRange) {
        loadViewIfNeeded()
        session.replaceAll(text, caret: selection.location)
        textView.selectedRange = selection
        textView.undoManager?.removeAllActions()
        session.restyleForSelection(force: true)
    }

    public var model: TextModel {
        let r = textView.selectedRange
        return TextModel(text: session.storage.string as NSString, doc: session.doc, selection: Selection(r.location, NSMaxRange(r)))
    }

    /// Return, Delete and typed characters go through the editor's commands.
    public func textView(_ tv: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        guard !applying, tv.markedTextRange == nil else { return true }
        var m = model
        let plan: EditPlan
        let selected = tv.selectedRange
        if text == "\n" {
            plan = m.newline(options: options)
        } else if text == "\t" {
            plan = m.tab(options: options)
        } else if text.isEmpty, range.length > 0, selected.length == 0, NSMaxRange(range) == selected.location {
            m.selection = .caret(selected.location)
            plan = m.backspace(options: options)
        } else if text.utf16.count == 1 || text.count == 1, range == selected {
            plan = m.type(text, options: options)
        } else {
            return true
        }
        perform(plan)
        return false
    }

    public func textViewDidChange(_ tv: UITextView) {
        version += 1
        scheduleSave()
    }

    public func textViewDidChangeSelection(_ tv: UITextView) {
        session.restyleForSelection()
    }

    public func textViewDidBeginEditing(_ tv: UITextView) { session.restyleAll() }

    public func textViewDidEndEditing(_ tv: UITextView) {
        session.restyleAll()
        saveNow()
    }

    /// Apply a command's plan as one undoable step.
    @discardableResult
    public func perform(_ plan: EditPlan) -> Bool {
        switch plan {
        case .none:
            return true
        case let .select(sel):
            select(sel)
            return true
        case let .edit(edits, sel, _):
            guard !edits.isEmpty else {
                select(sel)
                return true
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
            select(sel)
            version += 1
            scheduleSave()
            return true
        }
    }

    func select(_ sel: Selection) {
        let r = sel.range
        textView.selectedRange = NSRange(location: min(r.lowerBound, session.storage.length), length: min(r.count, max(session.storage.length - r.lowerBound, 0)))
        textView.scrollRangeToVisible(textView.selectedRange)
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
              let link = s.attribute(.larchLink, at: ci, effectiveRange: nil) as? LinkTarget,
              s.attribute(.larchRevealed, at: ci, effectiveRange: nil) == nil else { return nil }
        return .link(link.kind)
    }

    public func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g.view === textView, g is UITapGestureRecognizer else { return true }
        return target(at: g.location(in: textView)) != nil
    }

    @objc func tapped(_ g: UITapGestureRecognizer) {
        guard let t = target(at: g.location(in: textView)) else { return }
        switch t {
        case let .link(kind):
            onOpenLink?(kind)
        case let .hit(.open(kind)):
            onOpenLink?(kind)
        case let .hit(.checkbox(box)):
            var m = model
            m.selection = .caret(textView.selectedRange.location)
            perform(m.clickCheckbox(at: box, options: options))
        case let .hit(.chevron(header)):
            session.toggleFold(header: header)
        case let .hit(.toggleProperty(r)):
            let v = model.slice(r).lowercased() == "true" ? "false" : "true"
            let sel = textView.selectedRange
            perform(.edit([TextEdit(r, v)], selection: Selection(sel.location, NSMaxRange(sel)), kind: .other))
        case let .hit(.dataview(.link(kind))):
            onOpenLink?(kind)
        case .hit(.dataview(.toggleTask)), .hit(.caret):
            break
        }
    }
}
#endif
