// One block on screen: its marker, text or picture.
// Views are reused as blocks scroll by.

#if canImport(UIKit)
import SunderstoneBlocks
import UIKit

final class BlockView: UIView {
    private let content = BlockDrawing()
    /// What draws the block: one view, or several over each other for a
    /// block much higher than the screen. A layer of a whole long table
    /// would take hundreds of megabytes and many frames.
    private var tiles: [Int: Tile] = [:]
    /// The file of an embed, on loan from the editor.
    private(set) weak var file: FileBlockView?
    private static let tile: CGFloat = 600
    /// One, or those of a gallery.
    private var pictures: [CALayer] = []
    private(set) var block: NoteBlock?
    private var style = EditorStyle.plain
    private var pictureKeys: [String] = []
    private var size = CGSize.zero
    private var visible: ClosedRange<CGFloat> = 0...0
    /// How far a table wider than the column is moved to the left.
    var shift: CGFloat = 0 {
        didSet {
            guard shift != oldValue else { return }
            for t in tiles.values { t.frame.origin.x = -shift }
        }
    }
    /// The whole width of what is drawn.
    private var wide: CGFloat { max(size.width, (content.table?.width ?? 0) + 2 * style.padX) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (v: BlockView, _) in v.recolor() }
        isAccessibilityElement = true
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The text's place, in this view.
    var textFrame: CGRect { content.textFrame }
    var stack: TextStack { content.stack }
    var table: TableLayout? { content.table }
    func cell(_ at: CellIndex) -> TextStack? { content.cell(at) }

    /// The text isn't drawn: the block is being edited over this view.
    var isEdited: Bool {
        get { content.hidesText }
        set {
            guard newValue != content.hidesText else { return }
            content.hidesText = newValue
            redraw()
        }
    }

    /// The same for a cell of a table.
    var editedCell: CellIndex? {
        get { content.hiddenCell }
        set {
            guard newValue != content.hiddenCell else { return }
            let old = content.hiddenCell
            content.hiddenCell = newValue
            for at in [old, newValue].compactMap({ $0 }) { redraw(content.rows(of: at)) }
        }
    }

    private func redraw(_ part: ClosedRange<CGFloat>? = nil) {
        for t in tiles.values where part.map({ $0.overlaps(t.frame.minY...t.frame.maxY) }) ?? true { t.setNeedsDisplay() }
    }

    // MARK: Tiles

    var isTall: Bool { size.height > 2 * Self.tile }

    /// `part`: what is on screen (and a little more), in this view.
    func follow(_ part: ClosedRange<CGFloat>) {
        visible = part
        if isTall { place() }
    }

    private func place() {
        let count = isTall ? Int((size.height / Self.tile).rounded(.up)) : 1
        let height = isTall ? Self.tile : size.height
        var want = 0..<1
        if isTall {
            let lo = min(max(0, Int(((visible.lowerBound - 150) / Self.tile).rounded(.down))), count - 1)
            want = lo..<min(count, max(lo + 1, Int(((visible.upperBound + 150) / Self.tile).rounded(.up))))
        }
        for (n, t) in tiles where !want.contains(n) {
            tiles[n] = nil
            if n > 0 || !want.contains(where: { tiles[$0] == nil }) { t.removeFromSuperview() } else {
                // The one tile most blocks have is used again.
                let to = want.first { tiles[$0] == nil }!
                tiles[to] = t
                t.setNeedsDisplay()
            }
        }
        for n in want {
            let f = CGRect(x: -shift, y: CGFloat(n) * height, width: wide, height: min(height, size.height - CGFloat(n) * height))
            let t = tiles[n] ?? {
                let t = Tile(content)
                insertSubview(t, at: 0)
                tiles[n] = t
                return t
            }()
            if t.frame != f {
                if t.frame.size != f.size || t.frame.minY != f.minY { t.setNeedsDisplay() }
                without { t.frame = f }
            }
        }
    }

    // MARK: The arrow

    private lazy var mark: FoldMark = {
        let m = FoldMark()
        addSubview(m)
        return m
    }()
    private var fold = FoldMark.State.none
    /// The pointer is on the block: its arrow is seen.
    var isPointed = false {
        didSet { if isPointed != oldValue, fold != .none { Motion.fade(isPointed ? Motion.appear : Motion.fade) { self.placeMark() } } }
    }
    private static let phone = UIDevice.current.userInterfaceIdiom == .phone

    private func show(fold new: FoldMark.State) {
        let first = fold == .none && new != .none
        fold = new
        content.isFolded = new == .folded
        accessibilityLabel = switch block?.type {
        case .table: tr("Таблица")
        case .callout(let header): BlockDrawing.title(header) + (new == .folded ? "" : "\n" + content.stack.storage.string)
        default: content.stack.storage.string
        }
        guard new != .none || subviews.contains(where: { $0 is FoldMark }) else { return }
        if first { UIView.performWithoutAnimation { placeMark() } } else { placeMark() }
        accessibilityValue = new == .folded ? tr("свёрнуто") : nil
        accessibilityCustomActions = new == .none ? nil : [UIAccessibilityCustomAction(name: new == .folded ? tr("Развернуть · блок") : tr("Свернуть · блок")) { [weak self] _ in
            guard let self, let editor = superview as? BlockEditorView, let i = block.flatMap({ editor.document.index(of: $0.id) }) else { return false }
            editor.turnFold(i)
            return true
        }]
    }

    private func placeMark() {
        guard let block else { return }
        if case .callout(let header) = block.type {
            let color = style.callout(BlockDrawing.kind(header)).title
            return mark.show(fold, at: CGPoint(x: size.width - style.padX - 18, y: style.padY + style.boxTop + style.lineHeight / 2), color, alpha: fold == .none ? 0 : 0.75, scale: style.scale)
        }
        // A finger can't look for it, so there it's always seen. The margin
        // is as wide as it was.
        let seen = fold == .folded || Self.phone || isPointed
        mark.show(fold, at: CGPoint(x: -FoldMark.width / 2 + 2, y: style.padY + style.text(block.type).lineHeight / 2), fold == .folded ? style.dim : style.faint, alpha: fold != .none && seen ? 1 : 0, scale: min(style.scale, 1.35))
    }

    /// The next change of the block is seen as a short fade.
    var fadesNext = false

    /// `fold`: nil when it is as it was.
    func show(_ b: NoteBlock, _ style: EditorStyle, _ images: ImageStore, size: CGSize, fold: FoldMark.State? = nil) {
        let fades = fadesNext
        fadesNext = false
        let sameSize = self.size == size
        if let block, block == b, sameSize, self.style.serial == style.serial {
            if let fold, fold != self.fold { show(fold: fold) }
            return
        }
        defer { show(fold: fold ?? self.fold) }
        if case .callout = b.type, let fold { content.isFolded = fold == .folded }
        if fades, block != nil, Motion.enabled {
            for tile in tiles.values {
                let t = CATransition()
                t.type = .fade
                t.duration = Motion.fade
                tile.layer.add(t, forKey: "fade")
            }
        }
        let recolored = self.style.serial != style.serial
        block = b
        self.style = style
        let keeps = sameSize && content.keepsLook(b, style)
        self.size = size
        content.images = images
        content.set(b, style, size)
        if !keeps { redraw() }
        if b.type != .table { shift = 0 }
        clipsToBounds = wide > size.width
        place()
        showPictures(b, images)
        if recolored { recolor() }
    }

    /// Its files may be others now: it is shown anew, whatever it looked like.
    func forget() {
        block = nil
        pictureKeys = []
    }

    private func showPictures(_ b: NoteBlock, _ images: ImageStore) {
        // One that isn't there has its name in its place (`BlockDrawing`).
        let all = images.places(b.type, width: bounds.width - 2 * style.padX).filter { images.size($0.target) != nil }
        let scale = window?.screen.scale ?? traitCollection.displayScale
        while pictures.count > all.count { pictures.removeLast().removeFromSuperlayer() }
        let old = pictureKeys
        pictureKeys = all.map { "\($0.target) \($0.frame.width)" }
        for (n, p) in all.enumerated() {
            if n == pictures.count { pictures.append(newPicture()) }
            let picture = pictures[n], key = pictureKeys[n]
            without { picture.frame = p.frame.offsetBy(dx: style.padX, dy: style.padY) }
            guard n >= old.count || old[n] != key || picture.contents == nil else { continue }
            if let ready = images.cached(p.target, width: p.frame.width, scale: scale) {
                without { picture.contents = ready.cgImage }
                continue
            }
            without { picture.contents = nil }
            images.load(p.target, size: p.frame.size, scale: scale) { [weak self, weak picture] image in
                guard let self, n < pictureKeys.count, pictureKeys[n] == key else { return }
                picture?.contents = image.cgImage
            }
        }
    }

    /// For tests.
    var drawnPictures: [CGRect] { pictures.filter { $0.contents != nil }.map(\.frame) }

    private func newPicture() -> CALayer {
        let p = CALayer()
        p.contentsGravity = .resize
        p.masksToBounds = true
        p.round(Corner.mark)
        p.backgroundColor = style.fill.resolvedColor(with: traitCollection).cgColor
        layer.addSublayer(p)
        return p
    }

    private func recolor() {
        let fill = style.fill.resolvedColor(with: traitCollection).cgColor
        without { for p in pictures { p.backgroundColor = fill } }
        redraw()
    }

    /// The fill is the editor's; this is for the screen reader.
    var isSelected = false {
        didSet {
            guard isSelected != oldValue else { return }
            accessibilityTraits = isSelected ? .selected : []
            file?.isPicked = isSelected
        }
    }

    func hold(_ f: FileBlockView) {
        file?.removeFromSuperview()
        file = f
        addSubview(f)
        // Its buttons and text are there for the screen reader, too.
        isAccessibilityElement = false
    }

    func letGo() {
        guard let f = file else { return }
        file = nil
        isAccessibilityElement = true
        guard f.superview === self else { return }
        f.sleep()
        f.removeFromSuperview()
    }

    private func without(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    /// The checkbox, in this view.
    var boxFrame: CGRect? {
        guard let block, case .task = block.type else { return nil }
        return CGRect(x: 0, y: 0, width: style.padX + style.markerWidth, height: style.lineHeight + 2 * style.padY)
    }
}

private final class Tile: UIView {
    private let content: BlockDrawing

    init(_ content: BlockDrawing) {
        self.content = content
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .topLeft
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ rect: CGRect) {
        guard let c = UIGraphicsGetCurrentContext() else { return }
        c.translateBy(x: 0, y: -frame.minY)
        content.draw(frame.minY...frame.maxY)
    }
}

/// `2026-12-25` as people write it.
@MainActor enum PropertyDate {
    private static let written: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func shown(_ s: String) -> String {
        guard let d = written.date(from: String(s.prefix(10))) else { return s }
        let time = s.dropFirst(10).trimmingCharacters(in: CharacterSet(charactersIn: "T "))
        return Language.dates("dMMMyyyy").string(from: d) + (time.isEmpty ? "" : ", " + time.prefix(5))
    }
}

/// Draws the marker and the text.
@MainActor private final class BlockDrawing {
    let stack = TextStack()
    var hidesText = false
    var hiddenCell: CellIndex?
    /// Only the title of a callout is seen.
    var isFolded = false
    var images: ImageStore?
    private var block: NoteBlock?
    private var style = EditorStyle.plain
    private var full = CGRect.zero
    private(set) var textFrame = CGRect.zero
    private(set) var table: TableLayout?

    /// Whether only the cell under the text view is different: then what is
    /// drawn stays right.
    func keepsLook(_ b: NoteBlock, _ style: EditorStyle) -> Bool {
        guard let cell = hiddenCell, let old = table, b.type == .table, style.serial == self.style.serial else { return false }
        let new = TableLayout.of(b, width: full.width - 2 * style.padX, style)
        guard new.xs == old.xs, new.ys == old.ys, new.table.rows == old.table.rows, new.table.columns == old.table.columns else { return false }
        for r in 0..<new.table.rows {
            for c in 0..<new.table.columns where CellIndex(r, c) != cell && new.table.cell(CellIndex(r, c)) != old.table.cell(CellIndex(r, c)) { return false }
        }
        return (0..<new.table.columns).allSatisfy { new.table.alignment($0) == old.table.alignment($0) }
    }

    func set(_ b: NoteBlock, _ style: EditorStyle, _ size: CGSize) {
        block = b
        self.style = style
        full = CGRect(origin: .zero, size: size)
        let inset = style.inset(b.type)
        let width = max(40, size.width - 2 * style.padX - inset.left - inset.right)
        table = b.type == .table ? TableLayout.of(b, width: size.width - 2 * style.padX, style) : nil
        cells.removeAll()
        if b.type.isEditable { stack.set(BlockText.make(b, style), b.type, style, width: width) } else { stack.set(NSAttributedString(), .paragraph, style, width: width) }
        textFrame = CGRect(x: style.padX + inset.left, y: style.padY + inset.top, width: width, height: size.height - inset.top - inset.bottom - 2 * style.padY)
    }

    /// Where the row of a cell is.
    func rows(of at: CellIndex) -> ClosedRange<CGFloat> {
        guard let table, at.row < table.table.rows else { return 0...full.height }
        return (table.ys[at.row] + style.padY - 1)...(table.ys[at.row + 1] + style.padY + 1)
    }

    /// Draws the part of the block at `part`.
    func draw(_ part: ClosedRange<CGFloat>) {
        guard let block else { return }
        drawFrame(block)
        if let table { drawTable(table, part) }
        guard !hidesText, block.type.isEditable else { return }
        if isFolded, case .callout = block.type { return }
        let glyphs: NSRange
        if part.upperBound - part.lowerBound < full.height {
            _ = stack.height
            glyphs = stack.manager.glyphRange(forBoundingRect: CGRect(x: 0, y: part.lowerBound - textFrame.minY, width: textFrame.width, height: part.upperBound - part.lowerBound), in: stack.container)
        } else {
            glyphs = stack.manager.glyphRange(for: stack.container)
        }
        stack.manager.drawBackground(forGlyphRange: glyphs, at: textFrame.origin)
        stack.manager.drawGlyphs(forGlyphRange: glyphs, at: textFrame.origin)
    }

    // MARK: Tables

    private var cells: [CellIndex: TextStack] = [:]

    /// The text of a cell, for drawing and for finding a click in it.
    func cell(_ at: CellIndex) -> TextStack? {
        guard let table else { return nil }
        if let s = cells[at] { return s }
        let s = TextStack()
        s.set(TableLayout.text(table.table, at, style), TableLayout.type(at), style, width: table.text(at).width)
        cells[at] = s
        return s
    }

    private func drawTable(_ t: TableLayout, _ visible: ClosedRange<CGFloat>) {
        let o = CGPoint(x: style.padX, y: style.padY)
        let box = CGRect(x: o.x, y: o.y, width: t.width, height: t.height)
        let shape = UIBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), cornerRadius: Corner.block)
        let c = UIGraphicsGetCurrentContext()
        c?.saveGState()
        shape.addClip()
        style.fill.setFill()
        UIRectFill(CGRect(x: box.minX, y: box.minY, width: box.width, height: t.ys[1]))
        style.line.setFill()
        let rows = t.rows(in: (visible.lowerBound - o.y)...(visible.upperBound - o.y))
        for y in t.ys[1..<(t.ys.count - 1)] where visible.contains(y + o.y) { UIRectFill(CGRect(x: box.minX, y: o.y + y - 0.5, width: box.width, height: 1)) }
        for x in t.xs[1..<(t.xs.count - 1)] { UIRectFill(CGRect(x: o.x + x - 0.5, y: box.minY, width: 1, height: box.height)) }
        c?.restoreGState()
        style.line.setStroke()
        shape.lineWidth = 1
        shape.stroke()
        if cells.count > 1200 { cells.removeAll() }
        for r in rows {
            for column in 0..<t.table.columns {
                let at = CellIndex(r, column)
                guard at != hiddenCell, !t.table.cell(at).isEmpty, let s = cell(at) else { continue }
                let f = t.text(at).offsetBy(dx: o.x, dy: o.y), glyphs = s.manager.glyphRange(for: s.container)
                s.manager.drawBackground(forGlyphRange: glyphs, at: f.origin)
                s.manager.drawGlyphs(forGlyphRange: glyphs, at: f.origin)
            }
        }
    }

    private func drawFrame(_ b: NoteBlock) {
        let x = style.padX, y = style.padY, line = style.lineHeight
        let box = full.insetBy(dx: x, dy: y)
        switch b.type {
        case .title:
            guard b.text.isEmpty else { return }
            let t = style.text(.title), font = style.font(size: t.size, weight: t.weight)
            let base = ((t.lineHeight - font.ascender + font.descender) / 2 + font.ascender).rounded()
            NSAttributedString(string: tr("Без названия"), attributes: [.font: font, .foregroundColor: style.faint]).draw(at: CGPoint(x: x, y: y + base - font.ascender))
        case .bullet:
            let r = 3 * style.scale, dot = CGRect(x: x + r, y: y + line / 2 - r, width: 2 * r, height: 2 * r)
            if b.depth % 2 == 0 {
                style.text.setFill()
                UIBezierPath(ovalIn: dot).fill()
            } else {
                style.text.setStroke()
                UIBezierPath(ovalIn: dot.insetBy(dx: 0.5, dy: 0.5)).stroke()
            }
        case .ordered:
            let font = style.font(size: style.bodySize, weight: .regular)
            let s = NSAttributedString(string: b.marker, attributes: [.font: font, .foregroundColor: style.text])
            let w = s.size().width
            let base = ((line - font.ascender + font.descender) / 2 + font.ascender).rounded()
            s.draw(at: CGPoint(x: min(x, x + style.markerWidth - style.scaled(4) - w), y: y + base - font.ascender))
        case .task(let state):
            // A square on the first level, a circle on the next one.
            let k = style.scale, size = 14 * k
            let box = CGRect(x: x - 1, y: y + (line - size) / 2, width: size, height: size)
            let shape = { (r: CGRect, inset: CGFloat) in b.depth % 2 == 0 ? UIBezierPath(roundedRect: r, cornerRadius: Corner.mark * k - inset) : UIBezierPath(ovalIn: r) }
            if state == " " {
                style.faint.setStroke()
                let half = 0.75 * k, p = shape(box.insetBy(dx: half, dy: half), half)
                p.lineWidth = 2 * half
                p.stroke()
            } else {
                style.accent.setFill()
                shape(box, 0).fill()
                let p = UIBezierPath()
                p.move(to: CGPoint(x: box.minX + 3.9 * k, y: box.minY + 7.3 * k))
                p.addLine(to: CGPoint(x: box.minX + 6.1 * k, y: box.minY + 9.5 * k))
                p.addLine(to: CGPoint(x: box.minX + 10.1 * k, y: box.minY + 4.9 * k))
                p.lineWidth = 1.6 * k
                p.lineCapStyle = .round
                p.lineJoinStyle = .round
                style.host.setStroke()
                p.stroke()
            }
        case .quote:
            style.text.setFill()
            UIBezierPath(roundedRect: CGRect(x: x, y: y, width: 4 * style.scale, height: box.height), cornerRadius: 2 * style.scale).fill()
        case .callout(let header):
            let look = style.callout(Self.kind(header))
            look.fill.setFill()
            UIBezierPath(roundedRect: box, cornerRadius: Corner.block).fill()
            let font = style.font(size: style.bodySize, weight: .semibold)
            NSAttributedString(string: Self.title(header), attributes: [.font: font, .foregroundColor: look.title])
                .draw(with: CGRect(x: x + style.boxSide, y: y + style.boxTop + (line - font.lineHeight) / 2, width: box.width - style.boxSide - (b.text.isEmpty ? style.boxSide : 20 + style.boxSide), height: line), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
        case .code, .math:
            style.fill.setFill()
            UIBezierPath(roundedRect: box, cornerRadius: Corner.block).fill()
        case .frontmatter: drawProperties(NoteProperty.read(b.text), box)
        case .embed(let ref): if images?.shownKind(ref) == nil { drawCard(ref.target, box) }
        case .rule:
            style.line.setFill()
            UIRectFill(CGRect(x: x, y: (full.height / 2).rounded(), width: box.width, height: 1))
        case .image, .gallery:
            guard let images else { return }
            let font = style.font(size: style.codeSize, weight: .regular)
            for p in images.places(b.type, width: box.width) where images.size(p.target) == nil {
                let f = p.frame.offsetBy(dx: x, dy: y)
                style.fill.setFill()
                UIBezierPath(roundedRect: f, cornerRadius: Corner.block).fill()
                NSAttributedString(string: p.target, attributes: [.font: font, .foregroundColor: style.dim])
                    .draw(with: CGRect(x: f.minX + 14, y: f.midY - font.lineHeight / 2, width: max(0, f.width - 28), height: max(20, font.lineHeight + 1)), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
            }
        default:
            break
        }
    }

    /// An embedded note or file: its name and how it starts.
    private func drawCard(_ target: String, _ box: CGRect) {
        let name = target.split(separator: "#", maxSplits: 1).first.map(String.init) ?? target
        let start = images?.note(target)
        let shape = UIBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), cornerRadius: Corner.block)
        style.fill.setFill()
        shape.fill()
        style.line.setStroke()
        shape.stroke()
        let missing = start == nil && !(images?.has(target) ?? false) && !target.contains("://")
        let icon = start != nil ? "doc.text" : target.contains("://") ? "link" : missing ? "questionmark.square.dashed" : "paperclip"
        if let i = UIImage(systemName: icon, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16 * style.scale))?.withTintColor(style.dim, renderingMode: .alwaysOriginal) {
            i.draw(at: CGPoint(x: box.minX + 24 * style.scale - i.size.width / 2, y: box.midY - i.size.height / 2))
        }
        let title = style.font(size: style.bodySize, weight: .medium), small = style.font(size: style.bodySize - 2, weight: .regular)
        let lead = style.scaled(46), x = box.minX + lead, w = box.width - lead - 14, top = box.minY + style.scaled(11)
        func put(_ s: String, _ font: UIFont, _ color: UIColor, _ y: CGFloat, _ line: CGFloat) {
            NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
                .draw(with: CGRect(x: x, y: y + (line - font.lineHeight) / 2, width: w, height: line), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
        }
        put((name as NSString).lastPathComponent.replacingOccurrences(of: ".md", with: ""), title, missing ? style.dim : style.text, top, style.lineHeight)
        let below = start ?? (missing ? tr("Нет такого файла") : target.contains("://") ? target : (name as NSString).pathExtension.uppercased())
        put(below.isEmpty ? tr("Пустая заметка") : below, small, style.dim, top + style.lineHeight, style.smallLine)
    }

    /// The note's properties: a name and a value on a line.
    private func drawProperties(_ list: [NoteProperty], _ box: CGRect) {
        style.fill.setFill()
        UIBezierPath(roundedRect: box, cornerRadius: Corner.block).fill()
        let font = style.font(size: style.bodySize - 1.5, weight: .regular), h = style.propertyHeight
        let names = min(box.width * 0.32, style.scaled(150))
        func put(_ s: String, _ color: UIColor, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat) {
            guard w > 10 else { return }
            NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
                .draw(with: CGRect(x: x, y: y + (h - font.lineHeight) / 2, width: w, height: font.lineHeight + 1), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
        }
        if list.isEmpty { put(tr("Свойства"), style.dim, box.minX + 14, box.minY + 6, box.width - 28) }
        let shown = EditorStyle.propertyRows(list.count).shown
        if shown < list.count { put(tr("Ещё \(list.count - shown)"), style.faint, box.minX + 14, box.minY + 6 + CGFloat(shown) * h, box.width - 28) }
        for (n, p) in list.prefix(shown).enumerated() {
            let y = box.minY + 6 + CGFloat(n) * h
            var x = box.minX + 14 + names
            let end = box.maxX - 14
            put(p.key, style.dim, box.minX + 14, y, names - 8)
            switch p.value {
            case .empty: put("—", style.faint, x, y, 40)
            case .text(let s) where s.hasPrefix("[[") && s.hasSuffix("]]"):
                let link = s.dropFirst(2).dropLast(2)
                put(link.split(separator: "|").last.map(String.init) ?? "", style.accent, x, y, end - x)
            case .text(let s), .number(let s): put(s.replacing("\n", with: " "), style.text, x, y, end - x)
            case .date(let s): put(PropertyDate.shown(s), style.text, x, y, end - x)
            case .check(let on):
                let i = UIImage(systemName: on ? "checkmark.square.fill" : "square", withConfiguration: UIImage.SymbolConfiguration(pointSize: font.pointSize))?.withTintColor(on ? style.accent : style.dim, renderingMode: .alwaysOriginal)
                i?.draw(at: CGPoint(x: x, y: y + (h - (i?.size.height ?? 0)) / 2))
            case .list(let all):
                for item in all {
                    let w = (item as NSString).size(withAttributes: [.font: font]).width.rounded(.up) + 14
                    guard x + min(w, 60) < end else {
                        put("…", style.dim, x, y, end - x)
                        break
                    }
                    let chip = CGRect(x: x, y: y + 3, width: min(w, end - x), height: h - 6)
                    style.picked.setFill()
                    UIBezierPath(roundedRect: chip, cornerRadius: chip.height / 2).fill()
                    put(item, style.text, x + 7, y, chip.width - 14)
                    x = chip.maxX + 5
                }
            }
        }
    }

    /// `[!note]- Title` → `Title`, or `Note`.
    /// `[!Tip]- Title`: `tip`.
    static func kind(_ header: String) -> String { header.prefix { $0 != "]" }.dropFirst(2).lowercased() }

    static func title(_ header: String) -> String {
        guard let close = header.firstIndex(of: "]") else { return header }
        let rest = header[header.index(after: close)...].drop { $0 == "-" || $0 == "+" }.trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? String(header[..<close].dropFirst(2)).capitalized : rest
    }
}
#endif
