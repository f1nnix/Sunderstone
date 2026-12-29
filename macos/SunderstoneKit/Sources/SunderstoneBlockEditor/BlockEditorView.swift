// The block editor (docs/tz-v1.md, section 5): a note as blocks, in one of
// two modes. Navigating selects whole blocks; editing puts a caret in one.
// A note is come to navigating: writing in it takes one step more.
//
// The scroll view lays the blocks out itself. Every block has a height
// before it is seen, and heights found later never move what is on screen.
// The place in the note changes in `scroll(to:)` and nowhere else.

#if canImport(UIKit)
public import SunderstoneBlocks
public import UIKit

public final class BlockEditorView: UIScrollView {
    public private(set) var document = BlockDocument(text: "")
    /// Setting it shows the note in the new look, in the same place.
    public var style: EditorStyle { didSet { styleChanged() } }
    public private(set) var images = ImageStore { _ in nil }
    /// Names of notes for `[[`.
    public var noteNames: (String) -> [String] = { _ in [] }
    /// The note's text changed.
    public var onChange: () -> Void = {}
    /// The user wrote another name for the note and is somewhere else now.
    public var onTitle: (String) -> Void = { _ in }
    /// The name came on the screen or left it.
    public var onTitleShown: () -> Void = {}
    private var titleShown = false
    /// A click on a link; `true`: in a new tab.
    public var onOpen: (EditorLink, Bool) -> Void = { _, _ in }
    /// Files to put beside the note; the answer comes through `insert`.
    public var onAttach: ([EditorAttachment]) -> Void = { _ in }
    /// The checks use one of their own, so the user's stays as it is.
    public lazy var clipboard = UIPasteboard.general
    /// The properties at the top of the note were clicked.
    public var onProperties: () -> Void = {}
    /// The user is somewhere else in the note, or in another mode.
    public var onMove: () -> Void = {}
    /// Only for reading: a file that isn't text in UTF-8.
    public var readOnly = false {
        didSet { if readOnly, !oldValue { stopEditing() } }
    }
    /// The note's text isn't here, only its name and properties are: with
    /// `readOnly`, these can still be changed.
    public var isLocked = false
    /// Return in a locked note.
    public var onUnlock: () -> Void = {}
    /// Stands in place of a text that isn't here.
    public var foot: UIView? {
        didSet {
            guard foot !== oldValue else { return }
            if let old = oldValue { Motion.fade { old.alpha = 0 } done: { [weak self] _ in if self?.foot !== old { old.removeFromSuperview() } } }
            if let foot {
                foot.alpha = 0
                addSubview(foot)
                UIView.performWithoutAnimation { placeFoot() }
                Motion.fade(Motion.appear) { foot.alpha = 1 }
            }
            fitContent(keeping: false)
        }
    }

    var finding = Finding()
    var foundViews: [UIView] = []

    /// Where the user is; nil before the first click.
    public internal(set) var place: Place? {
        didSet {
            guard place != oldValue else { return }
            onMove()
            nameMayBeLeft()
        }
    }
    /// The versions of the text and the name the others know of.
    var knownText = 0
    var knownTitle = ""

    struct Row {
        /// With nothing folded.
        var full: CGFloat
        var exact: Bool
        /// As it is on the screen; `retop` sets it.
        var height: CGFloat
        /// Under something folded.
        var hidden = false

        init(height: CGFloat, exact: Bool) {
            full = height
            self.exact = exact
            self.height = height
        }
    }
    private(set) var rows: [Row] = []
    private(set) var tops: [CGFloat] = []
    var measurer: Measurer
    private(set) var column: CGFloat = 0
    private var generation = 0

    var views: [NoteBlock.ID: BlockView] = [:]
    /// The files shown, and those that just left the screen; the latest last.
    var fileViews: [NoteBlock.ID: FileBlockView] = [:]
    var fileOrder: [NoteBlock.ID] = []
    /// Waiting for the note to stand still, or for a file from iCloud.
    var wakes = false, waitsForFiles = false
    private(set) var lastTiled: CFTimeInterval = 0
    private var pool: [BlockView] = []
    let textView = EditTextView()
    let caretView = CaretView()
    /// Fills behind the selected blocks on screen, under every block.
    private var fills: [NoteBlock.ID: UIView] = [:]
    private var spareFills: [UIView] = []
    private(set) var editedID: NoteBlock.ID?
    /// The cell, when a table is edited.
    private(set) var editedCell: CellIndex?
    /// Where the caret wants to be while it goes up and down over blocks.
    var goalX: CGFloat?
    /// Where a drag over the name began.
    var nameAnchor: Int?
    /// The last click on a drawn block: the next one in the same place is
    /// already in the text view, which counts it as its first.
    var lastClick = (time: CFTimeInterval(0), at: CGPoint.zero, count: 0)
    /// Set while the editor itself changes the text view.
    var isSettingText = false

    let panel = MenuPanel()
    let bar = FormatBar()
    let handle = BlockHandle()
    private(set) lazy var keyBar: KeyBar? = UIDevice.current.userInterfaceIdiom == .mac ? nil : KeyBar(self)
    var drag: DragState?
    let dropLine = UIView()
    /// Keys held at the last event.
    var pressed: UIKeyModifierFlags = []
    /// Tables wider than the column: how far each is moved, and the one
    /// that is being moved.
    var shifts: [NoteBlock.ID: CGFloat] = [:]
    var sideways: (id: NoteBlock.ID, from: CGFloat)?
    /// The caret goes back to its place, but whoever has the keyboard keeps it.
    private var isQuiet = false
    /// The note was just opened, or its screen left: where the user was is
    /// known, but no block looks picked until they come to the text.
    private(set) var isAsleep = false
    /// Off the screen, or just coming back to it: the system would give the
    /// keyboard back to it by itself, over another note.
    public var isResting = false {
        didSet {
            guard isResting else { return }
            fallAsleep()
            giveKeyboardUp()
        }
    }
    var hovered: NoteBlock.ID?
    /// The block that shows its arrow because the pointer is there.
    var pointed: NoteBlock.ID? {
        didSet {
            guard pointed != oldValue else { return }
            for id in [oldValue, pointed].compactMap({ $0 }) { views[id]?.isPointed = id == pointed }
        }
    }
    /// Notes the user never folded are shown folded.
    public var foldsNotes = false

    public init(style: EditorStyle = EditorStyle()) {
        self.style = style
        measurer = Measurer(style: style, images: images)
        super.init(frame: CGRect(x: 0, y: 0, width: 700, height: 600))
        alwaysBounceVertical = true
        #if targetEnvironment(macCatalyst)
            // The window's title bar is over the panes, not over the text.
            contentInsetAdjustmentBehavior = .never
        #else
            contentInsetAdjustmentBehavior = .always
        #endif
        keyboardDismissMode = .interactive
        delaysContentTouches = false
        focusEffect = nil
        textView.editor = self
        textView.delegate = self
        for v in [textView, caretView, handle, bar, panel, dropLine] as [UIView] { addSubview(v) }
        dropLine.layer.cornerRadius = 1
        dropLine.isHidden = true
        bar.editor = self
        handle.editor = self
        paint()
        setUpPointer()
        setUpDrops()
        for name in [UIWindow.didBecomeKeyNotification, UIWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(keyWindowChanged), name: name, object: nil)
        }
        open(document, images: images)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func keyWindowChanged() {
        placeCaret(.glide)
        if window?.isKeyWindow != true { nameMayBeLeft() }
    }

    /// The colours of everything that isn't a block.
    private func paint() {
        backgroundColor = style.host
        tintColor = style.accent
        textView.tintColor = style.accent
        caretView.backgroundColor = style.accent
        dropLine.backgroundColor = style.accent
        for f in fills.values { f.backgroundColor = style.selection }
        panel.colors(style)
        bar.colors(style)
        handle.colors(style)
        keyBar?.colors(style)
    }

    private func styleChanged() {
        paint()
        measurer = Measurer(style: style, images: images)
        layOutAll()
        layoutIfNeeded()
        if editedID != nil, let p = place { go(to: p, reveal: false) }
    }

    // MARK: Opening

    public func open(_ document: BlockDocument, images: ImageStore, at position: EditorPosition? = nil) {
        stopEditing()
        place = nil
        shifts = [:]
        panel.vanish()
        bar.vanish()
        finding = Finding()
        document.startFolding(own: position?.folds, all: foldsNotes)
        pointed = nil
        self.document = document
        knownText = document.textVersion
        knownTitle = document.title
        self.images = images
        measurer = Measurer(style: style, images: images)
        for (_, v) in views { recycle(v) }
        views.removeAll()
        dropFiles()
        clearFills()
        rows = []
        column = 0
        knownTop = adjustedContentInset.top
        super.contentOffset = CGPoint(x: 0, y: -knownTop)
        knownY = contentOffset.y
        layOutAll()
        scrollLog.removeAll()
        isQuiet = true
        isAsleep = true
        if let position { restore(position) } else { scroll(to: -adjustedContentInset.top, .opening) }
        isQuiet = false
        layoutIfNeeded()
    }

    /// Where the note is left, to come back to.
    public var position: EditorPosition {
        settle()
        let top = topBlock
        func index(_ id: NoteBlock.ID) -> Int { document.index(of: id) ?? 0 }
        var p = EditorPosition(top: top, offset: tops.isEmpty ? 0 : Double(contentOffset.y - tops[top]))
        switch place {
        case .text(let id, _), .cell(let id, _, _): (p.block, p.head) = (index(id), index(id))
        case .blocks(let a, let h): (p.block, p.head) = (index(a), index(h))
        case nil: break
        }
        // The next time there's no need to be in the name again.
        if let b = p.block, b < document.bodyStart { (p.block, p.head) = (nil, nil) }
        // Counted as the file has them, whatever is shown over the text.
        let over = document.fileOffset
        p.top -= over
        p.block = p.block.map { $0 - over }
        p.head = p.head.map { $0 - over }
        p.named = document.hasTitle ? true : nil
        p.under = Double(knownTop)
        p.folds = document.ownFolds(all: foldsNotes)
        return p
    }

    private func restore(_ p: EditorPosition) {
        guard !rows.isEmpty else { return }
        var p = p
        // It was left at its very start before the name stood there.
        let start = document.hasTitle && p.named == nil && p.top == 0 && p.offset < 0
        p.top += document.fileOffset
        p.block = p.block.map { $0 + document.fileOffset }
        p.head = p.head.map { $0 + document.fileOffset }
        // What was at the top can be folded away by now.
        let left = min(max(p.top, 0), rows.count - 1), top = start ? 0 : document.shown(left)
        if top != left { p.offset = min(p.offset, 0) }
        // Exact heights on screen first, so that the place is exact too.
        measureScreen(from: top)
        var y = tops[top] + CGFloat(p.offset)
        if let under = p.under {
            y += CGFloat(under) - knownTop
        } else if tops[top] + rows[top].height <= y + knownTop {
            // Left before the bar's height was kept, and without a bar.
            y -= knownTop
        }
        scroll(to: start ? -knownTop : max(y, -knownTop), .opening)
        guard let b = p.block, document.blocks.indices.contains(b) else { return }
        // The block, also when its text was being written. A folded one is in
        // what it's folded into.
        func seen(_ i: Int) -> NoteBlock.ID { document.blocks[document.shown(i)].id }
        let head = p.head.flatMap { document.blocks.indices.contains($0) ? $0 : nil } ?? b
        go(to: .blocks(anchor: seen(b), head: seen(head)), reveal: false)
    }

    // MARK: Heights

    /// The first block with a part on screen.
    var topBlock: Int {
        guard !rows.isEmpty else { return 0 }
        return min(document.shown(rows.count - 1), firstRow { tops[$0] + rows[$0].height > contentOffset.y + adjustedContentInset.top })
    }

    private func firstRow(_ test: (Int) -> Bool) -> Int {
        var lo = 0, hi = rows.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if test(mid) { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }

    private var wantedColumn: CGFloat { max(120, min(style.columnWidth, bounds.width - safeAreaInsets.left - safeAreaInsets.right - (bounds.width < 500 ? 36 : 80))) }
    private var columnX: CGFloat { ((bounds.width - column) / 2).rounded() }

    /// Heights for a new note or a new width. The block at the top stays.
    private func layOutAll() {
        let top = topBlock, offset = tops.isEmpty ? 0 : contentOffset.y - tops[top]
        let had = !rows.isEmpty
        column = wantedColumn
        generation += 1
        rows = document.blocks.map { Row(height: measurer.estimate($0, column: column), exact: false) }
        retop(from: 0)
        if had {
            measureScreen(from: top)
            scroll(to: tops[top] + offset, .keeping)
        }
        for (_, v) in views { recycle(v) }
        views.removeAll()
        setNeedsLayout()
        measureRest()
    }

    func retop(from start: Int) {
        if tops.count != rows.count { tops = Array(tops.prefix(start)) + Array(repeating: 0, count: rows.count - min(start, tops.count)) }
        let blocks = document.blocks, start = document.folds == knownFolds ? max(0, start) : 0
        knownFolds = document.folds
        // What is folded away has no height and no space: it's at the end of
        // the block it's folded into.
        var last = start > 0 && start <= rows.count ? document.shown(start - 1) : -1
        var listed = last >= 0 && isListed(last)
        for i in start..<max(rows.count, start) {
            let hidden = document.isHidden(i)
            rows[i].hidden = hidden
            if hidden, last >= 0 {
                rows[i].height = 0
                tops[i] = tops[last] + rows[last].height
                continue
            }
            rows[i].height = height(i)
            tops[i] = last < 0 ? style.topMargin : tops[last] + rows[last].height + style.space(above: blocks[i].type, after: blocks[last].type, listed: listed)
            listed = document.isFolded(i) || listed && isEmptyHeading(i)
            last = i
        }
        fitContent(keeping: true)
    }

    /// In a row of folded headings; ones with nothing under them are in it too.
    private func isListed(_ i: Int) -> Bool {
        var i = i
        while !document.folds.isEmpty, isEmptyHeading(i), let j = document.shown(before: i) { i = j }
        return document.isFolded(i)
    }

    private func isEmptyHeading(_ i: Int) -> Bool { if case .heading = document.blocks[i].type { !document.canFold(i) } else { false } }

    /// Of a block that is seen. Only a callout folds its own text.
    private func height(_ i: Int) -> CGFloat {
        if case .callout = document.blocks[i].type, document.isFolded(i) { return style.calloutHead + 2 * style.padY }
        return rows[i].full
    }

    /// The folding the heights are for.
    private var knownFolds: Set<NoteBlock.ID> = []

    /// The end of the note. `keeping`: not above what is on screen, or
    /// UIKit would pull the text down when blocks at the end go away.
    func fitContent(keeping: Bool) {
        let end = rows.isEmpty ? 0 : tops[rows.count - 1] + rows[rows.count - 1].height
        var height = end + max(120, bounds.height * 0.4)
        if foot != nil {
            let size = CGSize(width: bounds.width, height: placeFoot())
            if contentSize != size { contentSize = size }
            return
        }
        if keeping {
            let seen = contentOffset.y + bounds.height - adjustedContentInset.bottom
            // Pulled past its end by a finger, the note springs back: that
            // is no place to keep, or every throw would make it longer.
            height = max(height, isTracking || isDragging || isDecelerating || bySpring ? min(seen, contentSize.height) : seen)
        }
        let size = CGSize(width: bounds.width, height: height)
        if contentSize != size { contentSize = size }
    }

    /// From the end of the name and the properties to that of the screen;
    /// returns where it ends.
    @discardableResult
    private func placeFoot() -> CGFloat {
        guard let foot, !rows.isEmpty else { return 0 }
        let i = document.textStart, y = i < rows.count ? tops[i] : tops[rows.count - 1] + rows[rows.count - 1].height
        let width = min(column, bounds.width), height = max(foot.sizeThatFits(CGSize(width: width, height: 0)).height, bounds.height - adjustedContentInset.top - adjustedContentInset.bottom - y)
        let f = CGRect(x: (bounds.width - width) / 2, y: y, width: width, height: height)
        if foot.frame != f { foot.frame = f }
        return f.maxY
    }

    /// Puts exact heights in; what is on screen stays where it is.
    func setHeights(_ list: [(Int, CGFloat)]) {
        guard let first = list.map(\.0).min() else { return }
        let top = topBlock, before = tops[top]
        var moved = false
        for (i, h) in list {
            if rows[i].full != h, !rows[i].hidden { moved = true }
            rows[i].full = h
            rows[i].exact = true
        }
        guard moved else { return }
        retop(from: first)
        if tops[top] != before { scroll(to: contentOffset.y + tops[top] - before, .keeping) }
        setNeedsLayout()
    }

    /// The block being edited got a line more or less.
    func setEditedHeight(_ i: Int, _ height: CGFloat) {
        guard rows[i].height != height else { return }
        rows[i] = Row(height: height, exact: true)
        retop(from: i)
        guard window != nil else { return tile(refresh: true) }
        settling = true
        Motion.move { self.tile(refresh: true) }
        settling = false
    }
    /// While blocks are sent to new places: the caret goes with them.
    private(set) var settling = false

    /// What will be on the screen when block `top` is the first one there.
    private func measureScreen(from top: Int) {
        var list: [(Int, CGFloat)] = [], y: CGFloat = 0
        for i in top..<rows.count {
            guard y < bounds.height + 600 else { break }
            guard !rows[i].hidden else { continue }
            if !rows[i].exact { list.append((i, measurer.height(document.blocks[i], column: column))) }
            y += list.last?.0 == i ? list.last!.1 : rows[i].height
        }
        if !list.isEmpty { setHeights(list) }
    }

    /// Exact heights, wherever that takes the note. false: all are exact.
    func measureUnder(_ range: Range<Int>) -> Bool {
        let list = range.filter { !rows[$0].exact && !rows[$0].hidden }
        guard let first = list.first else { return false }
        for i in list {
            rows[i].full = measurer.height(document.blocks[i], column: column)
            rows[i].exact = true
        }
        retop(from: first)
        return true
    }

    func measure(_ range: Range<Int>) {
        let list = range.filter { !rows[$0].exact && !rows[$0].hidden }.map { ($0, measurer.height(document.blocks[$0], column: column)) }
        if !list.isEmpty { setHeights(list) }
    }

    /// Everything else is measured on other threads, right after opening.
    private func measureRest() {
        let todo = document.blocks.indices.filter { !rows[$0].exact }.map { document.blocks[$0] }
        guard !todo.isEmpty else { return }
        let generation = generation, column = column, style = style, images = images
        let parts = min(4, max(1, todo.count / 50))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = Locked<[NoteBlock.ID: (NoteBlock, CGFloat)]>([:])
            DispatchQueue.concurrentPerform(iterations: parts) { n in
                let m = Measurer(style: style, images: images)
                var mine: [(NoteBlock, CGFloat)] = []
                for i in stride(from: n, to: todo.count, by: parts) { mine.append((todo[i], m.height(todo[i], column: column))) }
                found.with { all in for x in mine { all[x.0.id] = x } }
            }
            let all = found.with { $0 }
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                self.setHeights(self.document.blocks.indices.compactMap { i in
                    let b = self.document.blocks[i]
                    guard !self.rows[i].exact, let x = all[b.id], x.0 == b else { return nil }
                    return (i, x.1)
                })
                self.allMeasured = CACurrentMediaTime()
            }
        }
    }

    /// When the last heights came in (for measurements).
    private(set) var allMeasured: CFTimeInterval = 0

    // MARK: Blocks on screen

    func frame(_ i: Int) -> CGRect {
        let indent = CGFloat(document.blocks[i].depth) * style.indentStep
        return CGRect(x: columnX - style.padX + indent, y: tops[i], width: column + 2 * style.padX - indent, height: rows[i].height)
    }

    func tableLayout(_ i: Int) -> TableLayout { TableLayout.of(document.blocks[i], width: column - CGFloat(document.blocks[i].depth) * style.indentStep, style) }

    /// Where the text of a block (or of a cell) is, the same for drawing and
    /// editing.
    func textFrame(_ i: Int, _ cell: CellIndex? = nil) -> CGRect {
        let f = frame(i)
        if let cell, document.blocks[i].type == .table {
            let t = tableLayout(i)
            return t.text(t.fits(cell)).offsetBy(dx: f.minX + style.padX - shift(i), dy: f.minY + style.padY)
        }
        let inset = style.inset(document.blocks[i].type)
        return CGRect(x: f.minX + style.padX + inset.left, y: f.minY + style.padY + inset.top, width: f.width - 2 * style.padX - inset.left - inset.right, height: f.height - inset.top - inset.bottom - 2 * style.padY)
    }

    var visible: Range<Int> {
        // While the note glides, what it leaves is still seen.
        let over: CGFloat = 300 + (CACurrentMediaTime() < glideEnd ? glideLength : 0)
        let lo = firstRow { tops[$0] + rows[$0].height > bounds.minY - over }
        return lo..<max(lo, firstRow { tops[$0] >= bounds.maxY + over })
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        settle()
        noteScroll()
        if wantedColumn != column || contentSize.width != bounds.width { layOutAll() }
        tile()
        if foot != nil { fitContent(keeping: false) }
        if titleShown != showsTitle {
            titleShown.toggle()
            onTitleShown()
        }
    }

    /// Views for the blocks on screen. `refresh`: the blocks changed too.
    func tile(refresh: Bool = false) {
        guard !rows.isEmpty else { return }
        var range = visible
        for _ in 0..<4 where range.contains(where: { !rows[$0].exact && !rows[$0].hidden }) {
            measure(range)
            range = visible
        }
        let shown = range.filter { !rows[$0].hidden }
        let ids = Set(shown.map { document.blocks[$0].id })
        for (id, v) in views where !ids.contains(id) {
            views[id] = nil
            recycle(v)
        }
        for i in shown {
            let b = document.blocks[i], f = frame(i)
            if let v = views[b.id] {
                if v.frame != f { v.frame = f }
                if refresh { v.show(b, style, images, size: f.size, fold: foldState(i)) }
            } else {
                UIView.performWithoutAnimation { _ = makeView(i, f) }
            }
            if b.type == .table { views[b.id]?.shift = shift(i) }
            if let v = views[b.id], v.isTall { v.follow((bounds.minY - f.minY)...(bounds.maxY - f.minY)) }
        }
        if lastPlaced != contentOffset.y {
            lastPlaced = contentOffset.y
            lastTiled = CACurrentMediaTime()
        }
        placeFiles(shown)
        placeFills()
        placeFound()
        if let id = editedID, let i = document.index(of: id) {
            let f = textFrame(i, editedCell)
            if textView.frame != f {
                textView.frame = f
                // Another width of the column wraps the text again.
                let wider = textView.stack.container.width != f.width
                if wider { textView.stack.container.width = f.width }
                placeCaret(settling || wider ? .settle : .glide)
            }
            maskEdited(i)
        }
    }

    private var lastPlaced: CGFloat = -1

    /// Everything goes to its place, and what `also` does with it.
    func moveAll(_ also: @escaping () -> Void = {}, done: @escaping () -> Void = {}) {
        settling = true
        Motion.move {
            self.tile(refresh: true)
            also()
        } done: { _ in done() }
        settling = false
    }

    /// The note went `by` further without being seen going.
    func shiftAll(by: CGFloat) {
        UIView.performWithoutAnimation { for v in Array(views.values) + Array(fills.values) + foundViews + [textView, caretView] { v.center.y += by } }
    }

    @discardableResult
    func makeView(_ i: Int, _ frame: CGRect) -> BlockView {
        let b = document.blocks[i]
        let v = pool.popLast() ?? BlockView(frame: frame)
        v.frame = frame
        v.alpha = 1
        v.isHidden = false
        v.isEdited = b.id == editedID
        v.editedCell = b.id == editedID ? editedCell : nil
        v.isPointed = b.id == pointed
        v.show(b, style, images, size: self.frame(i).size, fold: foldState(i))
        v.isSelected = picked?.contains(i) ?? false
        if v.superview == nil { insertSubview(v, belowSubview: textView) }
        views[b.id] = v
        return v
    }

    func recycle(_ v: BlockView) {
        v.isHidden = true
        v.layer.removeAllAnimations()
        v.isEdited = false
        v.editedCell = nil
        v.isPointed = false
        v.letGo()
        if pool.count < 60 { pool.append(v) } else { v.removeFromSuperview() }
    }

    // MARK: Changing blocks

    /// Shows a change of the document.
    func show(_ c: BlockChange, animated: Bool) {
        let oldRows = rows, oldTops = tops
        let shift = c.new.count - c.old.count
        var known: [NoteBlock.ID: (NoteBlock, Row)] = [:]
        for (n, b) in c.old.enumerated() { known[b.id] = (b, rows[c.at + n]) }
        let many = c.new.count > 300
        rows.replaceSubrange(c.at..<(c.at + c.old.count), with: c.new.map { b in
            if let (o, row) = known[b.id], o.type == b.type, o.text == b.text, o.depth == b.depth { return row }
            return many ? Row(height: measurer.estimate(b, column: column), exact: false) : Row(height: measurer.height(b, column: column), exact: true)
        })
        // What was seen stays so, wherever it is now.
        func was(_ i: Int) -> Row? { i < c.at ? oldRows[i] : i >= c.at + c.new.count ? oldRows[i - shift] : known[document.blocks[i].id]?.1 }
        document.keepSeen(from: c.at) { was($0).map { !$0.hidden } ?? false }
        retop(from: c.at)
        if many { measureRest() }
        let move = animated && !Motion.still && window != nil
        guard animated, window != nil else { return tile(refresh: true) }

        // Blocks come from where they were, new ones fade in, gone ones out.
        let gone = Set(c.old.map(\.id)).subtracting(c.new.map(\.id))
        var added = Set(c.new.map(\.id)).subtracting(c.old.map(\.id))
        for id in gone {
            guard let v = views.removeValue(forKey: id) else { continue }
            Motion.fade { v.alpha = 0 } done: { _ in self.recycle(v) }
        }
        var before: [NoteBlock.ID: CGRect] = [:]
        for (n, b) in c.old.enumerated() where !gone.contains(b.id) {
            let indent = CGFloat(b.depth) * style.indentStep
            before[b.id] = CGRect(x: columnX - style.padX + indent, y: oldTops[c.at + n], width: column + 2 * style.padX - indent, height: oldRows[c.at + n].height)
        }
        // Unfolded by the change: they come as the new ones do.
        let range = visible
        added.formUnion(range.filter { !rows[$0].hidden && was($0)?.hidden == true }.map { document.blocks[$0].id })
        UIView.performWithoutAnimation {
            for i in range where !rows[i].hidden && views[document.blocks[i].id] == nil {
                let id = document.blocks[i].id
                var from = frame(i)
                if move, let b = before[id] { from.origin = b.origin } else if move, !added.contains(id), i >= c.at + c.new.count { from.origin.y = oldTops[i - shift] }
                let v = makeView(i, from)
                v.frame.size = frame(i).size
                if added.contains(id) { v.alpha = 0 }
            }
        }
        for b in c.new { views[b.id]?.fadesNext = b.id != editedID && known[b.id].map { $0.0 != b } ?? false }
        settling = true
        Motion.move { self.tile(refresh: true) }
        settling = false
        Motion.fade { for id in added { self.views[id]?.alpha = 1 } }
    }

    /// Shows an edit and goes where it leads.
    func show(_ e: Edit?, animated: Bool = true) {
        guard let e, !readOnly else { return }
        // Where it leads is seen at once with it.
        if !e.change.isEmpty, let i = document.index(of: e.place.id) { document.unfold(toShow: i, inside: editsText(e.place)) }
        if !e.change.isEmpty { show(e.change, animated: animated) }
        go(to: e.place)
        changed()
    }

    // MARK: Modes

    /// Selected blocks, when navigating.
    var selection: ClosedRange<Int>? {
        guard case .blocks(let a, let h) = place, let i = document.index(of: a), let j = document.index(of: h) else { return nil }
        // With all that is folded into the last one.
        return min(i, j)...(document.whole(min(i, j)..<(max(i, j) + 1)).upperBound - 1)
    }

    /// Those that look so.
    public var picked: ClosedRange<Int>? {
        guard !isAsleep, let s = selection else { return nil }
        // Of a locked note there is no text to pick.
        return isLocked && s.upperBound >= document.textStart ? nil : s
    }

    /// The user went away from the note; they come back to it navigating.
    private func fallAsleep() {
        guard let p = place else { return }
        stopEditing()
        if editsText(p) { place = .blocks(anchor: p.id, head: p.id) }
        isAsleep = true
        paintSelection()
    }

    /// Whether nothing can be written in block `i`.
    func isFixed(_ i: Int) -> Bool { readOnly && !(isLocked && i < document.bodyStart) }

    private func editsText(_ p: Place) -> Bool { if case .blocks = p { false } else { true } }

    /// Goes to a place in the note: into a block's text, or to whole blocks.
    /// Whatever it's folded into opens.
    public func go(to new: Place, reveal: Bool = true) {
        let head = switch new {
        case .text(let id, _), .cell(let id, _, _), .blocks(_, let id): id
        }
        if let i = document.index(of: head) { unfold(toShow: i, inside: editsText(new) && !readOnly) }
        if !isQuiet { isAsleep = false }
        defer { keyBar?.show(editing: editedID != nil) }
        switch new {
        case .cell(let id, let at, let range):
            guard let i = document.index(of: id) else { return }
            guard document.blocks[i].type == .table, !readOnly else { return go(to: .text(id, 0..<0), reveal: reveal) }
            let at = tableLayout(i).fits(at)
            showCell(i, at)
            edit(i, range, cell: at)
            place = .cell(id, at, textView.selectedRange.range)
            paintSelection()
            if reveal { revealCaret() }
        case .text(let id, let range):
            guard let i = document.index(of: id) else { return }
            guard document.blocks[i].type.isEditable, !isFixed(i) else { return go(to: .blocks(anchor: id, head: id), reveal: reveal) }
            place = new
            edit(i, range)
            paintSelection()
            if reveal { revealCaret() }
        case .blocks(_, let head):
            stopEditing()
            place = new
            paintSelection()
            if window != nil, !isQuiet, !isFirstResponder {
                isResting = false
                becomeFirstResponder()
            }
            if reveal, let i = document.index(of: head) { self.reveal(frame(i)) }
        }
    }

    func paintSelection() {
        let range = picked
        var on: [Int] = []
        for (id, v) in views {
            let i = range == nil ? nil : document.index(of: id)
            v.isSelected = i.map { range!.contains($0) } ?? false
            if v.isSelected { on.append(i!) }
        }
        on.sort()
        let ids = Set(on.map { document.blocks[$0].id })
        let gone = fills.keys.filter { !ids.contains($0) }
        // From one block to another: the same fill goes there.
        if on.count == 1, gone.count == 1, fills.count == 1, let f = fills.removeValue(forKey: gone[0]) {
            fills[document.blocks[on[0]].id] = f
            return Motion.glide(f, to: frame(on[0]))
        }
        for id in gone {
            guard let f = fills.removeValue(forKey: id) else { continue }
            Motion.fade { f.alpha = 0 } done: { _ in
                f.isHidden = true
                self.spareFills.append(f)
            }
        }
        let kept = on.filter { fills[document.blocks[$0].id] != nil }
        for i in on where fills[document.blocks[i].id] == nil {
            let f = addFill(i), to = frame(i)
            // Grows out of the blocks selected before, or just lights up.
            if let near = kept.min(by: { abs($0 - i) < abs($1 - i) }), window != nil {
                let edge = near < i ? to.minY : to.maxY
                UIView.performWithoutAnimation { f.frame = CGRect(x: to.minX, y: edge, width: to.width, height: 0) }
                Motion.glide(f, to: to)
            } else if window != nil {
                f.alpha = 0
                Motion.fade(Motion.shade) { f.alpha = 1 }
            }
        }
    }

    private func addFill(_ i: Int) -> UIView {
        let f = spareFills.popLast() ?? UIView()
        UIView.performWithoutAnimation {
            f.layer.removeAllAnimations()
            f.frame = frame(i)
            f.alpha = 1
            f.isHidden = false
            f.isUserInteractionEnabled = false
            f.backgroundColor = style.selection
            f.layer.round(Corner.mark)
            if f.superview == nil { insertSubview(f, at: 0) } else { sendSubviewToBack(f) }
        }
        fills[document.blocks[i].id] = f
        return f
    }

    /// The fills follow their blocks: into new places, on and off the screen.
    private func placeFills() {
        guard let range = picked else { return }
        for (id, f) in fills {
            if views[id] != nil, let i = document.index(of: id), range.contains(i) {
                let to = frame(i)
                if f.frame != to { f.frame = to }
            } else {
                fills[id] = nil
                f.isHidden = true
                spareFills.append(f)
            }
        }
        for (id, v) in views where v.isSelected && fills[id] == nil {
            if let i = document.index(of: id), range.contains(i) { _ = addFill(i) }
        }
    }

    private func clearFills() {
        for (_, f) in fills {
            f.isHidden = true
            spareFills.append(f)
        }
        fills.removeAll()
    }

    /// The caret where the text view has it.
    func placeCaret(_ curve: Motion.Curve) {
        guard editedID != nil, !textView.isHidden, textView.isFirstResponder, window?.isKeyWindow == true,
              textView.selectedRange.length == 0, let at = textView.selectedTextRange?.end else { return caretView.hide() }
        let r = textView.caretRect(for: at)
        guard r.minX.isFinite, r.minY.isFinite else { return caretView.hide() }
        let f = textView.frame
        let x = (f.minX + r.midX - CaretView.width / 2).rounded()
        // In a cell that is moved out of sight.
        if editedCell != nil, let i = edited, x < frame(i).minX || x > frame(i).maxX { return caretView.hide() }
        caretView.show(at: CGRect(x: x, y: f.minY + r.minY, width: CaretView.width, height: r.height), settling ? .settle : curve)
    }

    func edit(_ i: Int, _ range: Range<Int>, cell: CellIndex? = nil) {
        let b = document.blocks[i]
        if editedID != b.id || editedCell != cell {
            let old = editedID
            editedID = b.id
            editedCell = cell
            if let old { uncover(old) }
            views[b.id]?.isEdited = true
            views[b.id]?.editedCell = cell
            document.endTyping()
        }
        isSettingText = true
        let field = field(i), type = field.type
        let text = BlockText.make(field.parsed.text, field.parsed.decorations, type, style, field.align)
        let f = textFrame(i, cell)
        if textView.frame != f { UIView.performWithoutAnimation { textView.frame = f } }
        let height = style.text(type).lineHeight
        if textView.stack.manager.lineHeight != height || textView.stack.container.size.width != f.width || !textView.stack.storage.isEqual(to: text) || textView.isHidden {
            textView.replaceText { textView.stack.set(text, type, style, width: f.width) }
        }
        textView.isHidden = false
        textView.autocorrectionType = type.isRich ? .default : .no
        textView.spellCheckingType = type.isRich ? .default : .no
        textView.autocapitalizationType = type.isRich || type == .title ? .sentences : .none
        if window != nil, !isQuiet, !textView.isFirstResponder {
            isResting = false
            _ = textView.becomeFirstResponder()
        }
        let n = textView.stack.storage.length
        let r = NSRange(min(range.lowerBound, n)..<min(range.upperBound, n))
        if textView.selectedRange != r { textView.selectedRange = r }
        isSettingText = false
        fixTypingAttributes()
        updateBar()
        placeCaret(.glide)
        setNeedsLayout()
    }

    /// The view under the text view shows the block again, as it is now.
    private func uncover(_ id: NoteBlock.ID) {
        guard let v = views[id] else { return }
        if let i = document.index(of: id), rows.indices.contains(i) { v.show(document.blocks[i], style, images, size: frame(i).size, fold: foldState(i)) }
        v.isEdited = id == editedID
        v.editedCell = id == editedID ? editedCell : nil
    }

    func stopEditing() {
        guard let id = editedID else { return }
        editedID = nil
        editedCell = nil
        uncover(id)
        textView.isHidden = true
        caretView.hide()
        panel.close()
        bar.hide()
        document.endTyping()
    }

    public override var canBecomeFirstResponder: Bool { !isResting }

    // MARK: Scrolling

    public enum ScrollReason: String, Sendable {
        /// The note was opened, or `keeping` what is on screen in its place.
        case opening, keeping
        /// The caret or the selection went off the screen.
        case reveal
        case user
        /// Nobody asked for it. Must not happen.
        case unknown
    }
    public struct Scroll: Sendable {
        public var reason: ScrollReason
        public var from: CGFloat
        public var to: CGFloat
    }
    /// Every change of the place in the note, for tests.
    public private(set) var scrollLog: [Scroll] = []
    private var knownY: CGFloat = 0
    /// The height of the bar over the note at that place.
    private var knownTop: CGFloat = 0

    func scroll(to y: CGFloat, _ reason: ScrollReason) {
        // Whole pixels, as UIKit keeps them.
        let scale = max(1, traitCollection.displayScale), y = (y * scale).rounded() / scale
        let from = contentOffset.y
        guard y != from else { return }
        knownY = y
        super.contentOffset = CGPoint(x: 0, y: y)
        log(Scroll(reason: reason, from: from, to: y))
    }

    private func log(_ s: Scroll) {
        if s.reason == .user, scrollLog.last?.reason == .user { scrollLog[scrollLog.count - 1].to = s.to } else { scrollLog.append(s) }
        if scrollLog.count > 2000 { scrollLog.removeFirst(1000) }
    }

    /// The text at the top stays there when the bar over it comes or goes:
    /// on the iPhone a note is opened before its screen is shown.
    private func settle() {
        let top = adjustedContentInset.top
        guard top != knownTop else { return }
        knownY += knownTop - top
        knownTop = top
        scroll(to: knownY, .keeping)
    }

    /// Finds changes that didn't come through `scroll(to:)`.
    private func noteScroll() {
        let y = contentOffset.y
        guard abs(y - knownY) > 0.01 else { return }
        let user = isTracking || isDragging || isDecelerating || isScrollAnimating || CACurrentMediaTime() - lastUserScroll < 1
        log(Scroll(reason: user ? .user : .unknown, from: knownY, to: y))
        if user, y < knownY {
            bySpring = true
            fitContent(keeping: true)
            bySpring = false
        }
        knownY = y
    }
    var lastUserScroll: CFTimeInterval = 0
    private var bySpring = false

    /// UIKit calls this to show the caret of a text view. The editor does it
    /// itself, and only when the caret is off the screen.
    public override func scrollRectToVisible(_ rect: CGRect, animated: Bool) {}

    /// How far the note scrolls.
    var scrollRange: ClosedRange<CGFloat> {
        let top = -adjustedContentInset.top
        return top...max(top, contentSize.height + adjustedContentInset.bottom - bounds.height)
    }

    /// Scrolls just enough to show `rect`, if it isn't.
    func reveal(_ rect: CGRect) {
        let margin: CGFloat = 12
        let top = contentOffset.y + adjustedContentInset.top, bottom = contentOffset.y + bounds.height - adjustedContentInset.bottom
        if rect.minY >= top, rect.maxY <= bottom { return }
        var y = contentOffset.y
        if rect.minY < top || rect.height > bottom - top { y -= top - rect.minY + margin } else { y += rect.maxY - bottom + margin }
        let from = contentOffset.y
        scroll(to: min(max(y, scrollRange.lowerBound), scrollRange.upperBound), .reveal)
        glideNote(by: contentOffset.y - from)
        layoutIfNeeded()
    }

    /// The note is already in its new place; the eye follows it there.
    func glideNote(by d: CGFloat) {
        guard d != 0, abs(d) < bounds.height, window != nil, !Motion.still else { return }
        layer.add(Motion.added("bounds.origin.y", -d, 0, .glide), forKey: nil)
        let now = CACurrentMediaTime()
        glideLength = abs(d) + (now < glideEnd ? glideLength : 0)
        glideEnd = now + Motion.glide
    }
    private var glideLength: CGFloat = 0
    private var glideEnd: CFTimeInterval = 0

    func revealCaret() {
        guard editedID != nil, let end = textView.selectedTextRange?.end else { return }
        reveal(textView.convert(textView.caretRect(for: end), to: self))
    }
}

/// Where a note was left.
public struct EditorPosition: Codable, Sendable, Equatable {
    public var top: Int
    public var offset: Double
    public var block: Int?
    public var head: Int?
    /// The note's name was over its text.
    var named: Bool?
    /// The height of the bar that was over the note.
    var under: Double?
    /// What the user folded; nil: nothing otherwise than in any note.
    public var folds: [[Int]]?
}
#endif
