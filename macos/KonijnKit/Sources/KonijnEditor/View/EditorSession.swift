// The note being edited, apart from the view that shows it: the text
// storage with its layout manager and container, the note's parse, and the
// styling kept in step with edits and with the selection (Live Preview
// reveals the markup around the caret). The AppKit editor (macOS) and the
// UIKit one (iOS) each host one.

public import KonijnPlatform
public import KonijnMarkdown
public import KonijnCore

/// What the session needs from the view that shows it.
@MainActor
public protocol EditorSessionHost: AnyObject {
    /// The selection now (UTF-16 offsets).
    var stylingSelection: Range<Int> { get }
    /// While an edit is applied, the selection it will leave (nil: none
    /// known, the caret goes after the edit).
    var stylingPendingSelection: Range<Int>? { get }
    var stylingStyle: EditorStyle { get }
    var stylingDark: Bool { get }
    /// The text column's width.
    var stylingWidth: CGFloat { get }
    /// Reading view: everything rendered, nothing revealed.
    var stylingReading: Bool { get }
    /// The note shown (its file).
    var stylingNote: URL? { get }
    /// The styling changed outside an edit: redraw.
    func stylingDidChange()
    /// Lines were restyled: what hangs in the margin (outside the lines'
    /// own rects, which TextKit redraws) is drawn again too.
    func stylingMarginsChanged()
}

@MainActor
public final class EditorSession: NSObject, @preconcurrency NSTextStorageDelegate {
    public let storage = NSTextStorage()
    public let layout = EditorLayoutManager()
    public let container = EditorTextContainer(size: CGSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
    /// The note's parse, kept in step with the text.
    public internal(set) var doc = Markdown.parse("")
    /// Each line's styling key, to restyle only what changed.
    var keys: [Int] = []
    /// Header offsets of callouts whose fold was flipped, and line starts
    /// of folded list items.
    public var folded = Set<Int>()
    /// The line start of the item shown alone (Focus In), if any.
    public var focusAnchor: Int?
    /// What the outline hid when the text was last styled, and the caret
    /// positions inside it (the views keep the caret out of them).
    public private(set) var outlineView = OutlineView()
    public private(set) var hiddenOffsets: [Range<Int>] = []
    public var resolver: (any LinkResolver)?
    /// `![[…]]` lines the host knows point nowhere (an inspector pane's
    /// missing embeds), by the text between the brackets.
    public var missingEmbeds: Set<String> = []
    /// Set while the session itself changes the storage's attributes.
    public internal(set) var restyling = false
    var lastSelection: Range<Int> = 0..<0
    /// The column width the text was last styled for (tables, images).
    public internal(set) var lastStyledWidth: CGFloat = 0
    let images = ImageCache()
    public weak var host: (any EditorSessionHost)?
    static let timing = ProcessInfo.processInfo.environment["KONIJN_TIMING"] != nil

    public override init() {
        super.init()
        storage.addLayoutManager(layout)
        container.widthTracksTextView = false
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.delegate = self
        layout.image = { [weak self] url in MainActor.assumeIsolated { self?.images.image(url) } }
        images.onLoad = { [weak self] _ in self?.restyleAll() }
    }

    /// The attributes of plain body text in `style`.
    public static func baseAttributes(_ style: EditorStyle) -> [NSAttributedString.Key: Any] {
        let ps = NSMutableParagraphStyle()
        ps.minimumLineHeight = style.lineHeight
        ps.maximumLineHeight = style.lineHeight
        return [.font: style.bodyFont, .foregroundColor: NSColor.textColor, .paragraphStyle: ps]
    }

    public var hasImages: Bool { doc.lines.contains { if case .embed = $0.kind { true } else { false } } }

    /// The first offset after the frontmatter, so properties open rendered.
    public var firstBodyOffset: Int { firstBodyOffset(storage.length) }

    /// Marks hang in the margin (a note's editor; a pane's column is too
    /// narrow for it).
    public var hangsMarks = false {
        didSet { if oldValue != hangsMarks { restyleAll() } }
    }

    /// The front matter isn't shown (a note's editor: the inspector's
    /// Properties tab edits it); an embedded editor shows it.
    public var hidesFrontmatter = false {
        didSet { if oldValue != hidesFrontmatter { restyleAll() } }
    }

    /// The front matter's lines while it is hidden (nil: shown, there is
    /// none, or nothing comes after it, where the caret could go).
    var hiddenFrontmatter: Range<Int>? {
        guard hidesFrontmatter, let b = doc.blocks.first, case .frontmatter = b.kind, b.range.lowerBound == 0,
              b.lines.upperBound < doc.lines.count else { return nil }
        return b.lines
    }

    /// Where the hidden front matter ends: an edit before it is turned down
    /// (the Properties tab's go through).
    public var hiddenFrontmatterEnd: Int? {
        hiddenFrontmatter.map { doc.lines[$0.upperBound].range.lowerBound }
    }

    func firstBodyOffset(_ length: Int) -> Int {
        guard let b = doc.blocks.first, case .frontmatter = b.kind, b.range.lowerBound == 0 else { return 0 }
        let next = b.lines.upperBound
        return next < doc.lines.count ? doc.lines[next].range.lowerBound : length
    }

    // MARK: - Styling

    public func styleInput(selection: Range<Int>?) -> StyleInput {
        styleInput(text: storage.string as NSString, selection: selection)
    }

    func styleInput(text: NSString, selection: Range<Int>?) -> StyleInput {
        let style = host?.stylingStyle ?? EditorStyle()
        var input = StyleInput(text: text, doc: doc, selection: host?.stylingReading == true ? nil : selection,
                          style: style, dark: host?.stylingDark ?? false, resolver: resolver, folded: folded,
                          today: LocalDate(Date()), width: host?.stylingWidth ?? 600,
                          imageSize: { [weak self] url in MainActor.assumeIsolated { self?.images.size(url) } })
        input.missingEmbeds = missingEmbeds
        input.hangs = hangsMarks
        var view = folded.isEmpty && focusAnchor == nil ? OutlineView() : OutlineView(outline: Outline(doc: doc, text: text), doc: doc, folded: folded, focus: focusAnchor)
        if let fm = hiddenFrontmatter { view.hidden.insert(integersIn: fm) }
        input.outline = view
        if view != outlineView || !view.hidden.isEmpty {
            outlineView = view
            hiddenOffsets = view.hiddenOffsets(doc)
        }
        return input
    }

    /// The focused item, if the anchor still is one.
    public var focusedItem: (outline: Outline, index: Int)? {
        guard let f = focusAnchor else { return nil }
        let o = Outline(doc: doc, text: storage.string as NSString)
        guard let i = o.items.firstIndex(where: { doc.lines[$0.line].range.lowerBound == f }) else { return nil }
        return (o, i)
    }

    /// Whether `offset` is inside what the outline hides.
    public func isHidden(_ offset: Int) -> Bool {
        hiddenOffsets.contains { $0.contains(offset) }
    }

    /// Where the caret goes instead of `offset` when it is hidden: past
    /// the hidden run (`forward`), else before it; nil when it isn't.
    public func visibleOffset(_ offset: Int, forward: Bool) -> Int? {
        guard let run = hiddenOffsets.first(where: { $0.contains(offset) }) else { return nil }
        let len = storage.length
        if forward, run.upperBound <= len, !isHidden(run.upperBound) { return run.upperBound }
        if run.lowerBound > 0, !isHidden(run.lowerBound - 1) { return run.lowerBound - 1 }
        if run.upperBound <= len, !isHidden(min(run.upperBound, len)) { return min(run.upperBound, len) }
        return nil
    }

    /// Replace everything without undo (opening a note), with the caret
    /// meant to be at `caret` (nil: after the frontmatter, so properties
    /// open rendered); returns where it is. The new text is styled before it goes in,
    /// and goes in while the layout manager is detached: TextKit then lays
    /// out once, from scratch, with the right attributes (a full replacement
    /// of styled text can make it lay out within its own layout pass and
    /// throw).
    @discardableResult
    public func replaceAll(_ text: String, caret: Int? = 0) -> Int {
        let ns = text as NSString
        doc = Markdown.parse(ns)
        let at = min(max(caret ?? firstBodyOffset(ns.length), 0), ns.length)
        lastSelection = at..<at
        let style = host?.stylingStyle ?? EditorStyle()
        let styled = NSMutableAttributedString(string: text, attributes: Self.baseAttributes(style))
        let styler = Styler(styleInput(text: ns, selection: lastSelection))
        styler.applyAll(to: styled)
        keys = (0..<doc.lines.count).map(styler.key)
        lastStyledWidth = host?.stylingWidth ?? 0
        layout.dark = host?.stylingDark ?? false
        restyling = true
        storage.removeLayoutManager(layout)
        storage.setAttributedString(styled)
        storage.addLayoutManager(layout)
        restyling = false
        return at
    }

    /// Restyle every line (a setting, the width or the appearance changed).
    public func restyleAll() {
        lastSelection = host?.stylingSelection ?? lastSelection
        let styler = Styler(styleInput(selection: lastSelection))
        let t0 = CFAbsoluteTimeGetCurrent()
        restyling = true
        storage.beginEditing()
        styler.applyAll(to: storage)
        storage.endEditing()
        restyling = false
        keys = (0..<doc.lines.count).map(styler.key)
        if Self.timing { print(String(format: "TIMING restyleAll %d lines %.1f ms", doc.lines.count, (CFAbsoluteTimeGetCurrent() - t0) * 1000)) }
        lastStyledWidth = host?.stylingWidth ?? lastStyledWidth
        layout.dark = host?.stylingDark ?? false
        host?.stylingDidChange()
    }

    /// During a text edit: reparse and restyle the lines whose keys changed.
    public func textStorage(_ ts: NSTextStorage, willProcessEditing mask: TextStorageEditActions, range: NSRange, changeInLength delta: Int) {
        guard mask.contains(.editedCharacters), !restyling else { return }
        let t0 = CFAbsoluteTimeGetCurrent()
        defer {
            if Self.timing { print(String(format: "TIMING edit %.1f ms (%d lines)", (CFAbsoluteTimeGetCurrent() - t0) * 1000, doc.lines.count)) }
        }
        shiftFolds(range, delta)
        doc = Markdown.parse(ts.string as NSString)
        let t1 = CFAbsoluteTimeGetCurrent()
        let sel = host?.stylingPendingSelection ?? (NSMaxRange(range)..<NSMaxRange(range))
        let styler = Styler(styleInput(selection: sel))
        let newKeys = (0..<doc.lines.count).map(styler.key)
        if Self.timing { print(String(format: "TIMING parse %.1f ms keys %.1f ms", (t1 - t0) * 1000, (CFAbsoluteTimeGetCurrent() - t1) * 1000)) }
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
        if hangsMarks { host?.stylingMarginsChanged() }
        if Self.timing { print(String(format: "TIMING restyle %d lines (%d…) %.1f ms", lines.count, p, (CFAbsoluteTimeGetCurrent() - t2) * 1000)) }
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

    /// After a selection change: restyle the lines whose reveal changed.
    public func restyleForSelection(force: Bool = false) {
        // Mid-replacement the parse may not match the text yet.
        guard !restyling, (doc.lines.last?.range.upperBound ?? 0) <= storage.length, let sel = host?.stylingSelection else { return }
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
        restyleLines(changed, with: styler)
    }

    /// Restyle `lines` (sorted), each run with the blocks it touches.
    func restyleLines(_ lines: [Int], with styler: Styler) {
        restyling = true
        storage.beginEditing()
        var i = 0
        while i < lines.count {
            var j = i
            while j + 1 < lines.count, lines[j + 1] == lines[j] + 1 { j += 1 }
            styler.apply(lines: expandToBlocks(lines[i]..<(lines[j] + 1)), to: storage)
            i = j + 1
        }
        storage.endEditing()
        restyling = false
        if hangsMarks { host?.stylingMarginsChanged() }
    }

    func shiftFolds(_ range: NSRange, _ delta: Int) {
        if !pendingMoves.isEmpty {
            // A block moved: its folds (and the focus) go with it.
            let moves = pendingMoves
            pendingMoves = []
            let moved = { (at: Int) -> Int in moves.first { $0.from.contains(at) }.map { at + $0.by } ?? at }
            folded = Set(folded.map(moved))
            focusAnchor = focusAnchor.map(moved)
            return
        }
        let oldEnd = NSMaxRange(range) - delta
        let shift = { (at: Int) -> Int? in
            if at < range.location { return at }
            if at >= oldEnd { return at + delta }
            // An anchor strictly inside the edited range is dropped.
            return at == range.location ? at : nil
        }
        if let f = focusAnchor { focusAnchor = shift(f) ?? range.location }
        guard !folded.isEmpty else { return }
        folded = Set(folded.compactMap(shift))
    }

    /// Set by a block's move just before it is applied: which old ranges
    /// move by how much (folds follow them).
    public var pendingMoves: [(from: Range<Int>, by: Int)] = []

    /// Fold (or unfold) the item whose line starts at `start`.
    public func setFolded(_ start: Int, _ fold: Bool) {
        if fold { folded.insert(start) } else { folded.remove(start) }
        restyleAll()
    }

    public func toggleFold(header: Int) {
        if folded.contains(header) { folded.remove(header) } else { folded.insert(header) }
        restyleAll()
    }
}

/// Images embedded in notes, loaded off the main thread, by URL.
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
                if let data, let img = Self.decode(data) {
                    self.images[url] = img
                    self.onLoad?(url)
                } else {
                    self.failed.insert(url)
                }
            }
        }
    }

    /// The image, sized in points for the screen.
    static func decode(_ data: Data) -> NSImage? {
        #if os(macOS)
        guard let img = NSImage(data: data) else { return nil }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        if let rep = img.representations.first, rep.pixelsWide > 0 {
            img.size = NSSize(width: CGFloat(rep.pixelsWide) / scale, height: CGFloat(rep.pixelsHigh) / scale)
        }
        return img
        #else
        return UIImage(data: data, scale: UITraitCollection.current.displayScale)
        #endif
    }
}

