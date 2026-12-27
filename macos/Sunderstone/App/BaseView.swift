// Obsidian's bases, to look at: the notes of a view as a table or cards.
// The file and the notes are only read.

import ImageIO
import SunderstoneBlockEditor
import SunderstoneBlocks
import SunderstoneRust
import UIKit

/// Reads a base and asks it, off the main thread.
final class BaseReader: @unchecked Sendable {
    struct Answer: Sendable {
        var base: Base
        var view: Int
        var groups: [Base.Group]
        var count: Int
        var error: String?
    }

    private let queue = DispatchQueue(label: "com.sunderstone.base", qos: .userInitiated)
    /// Notes as they were read; one that didn't change isn't read again.
    private var notes: [String: (NoteHead, BaseNote)] = [:]
    static let shared = BaseReader()

    /// `view`: its name; nil is the first.
    func ask(_ core: Core, _ file: URL, view: String?, sort: Base.Sort?, done: @escaping @MainActor @Sendable (Answer?) -> Void) {
        queue.async { [self] in
            guard let data = Self.read(file), let text = String(data: data, encoding: .utf8) else { return DispatchQueue.main.async { MainActor.assumeIsolated { done(nil) } } }
            let base = Base(text)
            var all: [BaseNote] = [], now: [String: (NoteHead, BaseNote)] = [:]
            func date(_ ms: Int64?) -> Date? { ms.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
            for h in core.noteHeads() {
                let n: BaseNote
                if let old = notes[h.note.path], old.0 == h {
                    n = old.1
                } else {
                    n = BaseNote(path: h.note.path, name: h.note.name, folder: h.note.folder, modified: date(h.note.modifiedMs), created: date(h.note.createdMs), size: Int(h.size), tags: h.tags, properties: h.properties)
                }
                now[h.note.path] = (h, n)
                all.append(n)
            }
            notes = now
            let i = base.views.firstIndex { $0.name == view } ?? 0
            let r = base.rows(i, of: all, again: sort)
            let answer = Answer(base: base, view: i, groups: r.groups, count: r.count, error: r.error)
            DispatchQueue.main.async { MainActor.assumeIsolated { done(answer) } }
        }
    }

    private static func read(_ u: URL) -> Data? {
        #if targetEnvironment(macCatalyst)
            return try? Data(contentsOf: u)
        #else
            var data: Data?, error: NSError?
            NSFileCoordinator().coordinate(readingItemAt: u, options: .withoutChanges, error: &error) { data = try? Data(contentsOf: $0) }
            return data
        #endif
    }
}

/// Pictures of the cards, cut to what is shown.
final class Thumbs: @unchecked Sendable {
    static let shared = Thumbs()
    private let cache = NSCache<NSString, UIImage>()
    private let queue = OperationQueue()

    private init() {
        cache.totalCostLimit = 150 << 20
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
    }

    private func key(_ t: String, _ s: CGSize) -> NSString { "\(Int(s.width))x\(Int(s.height)) \(t)" as NSString }
    func ready(_ target: String, _ size: CGSize) -> UIImage? { cache.object(forKey: key(target, size)) }

    /// Cancelled when the card has gone by.
    func load(_ target: String, _ size: CGSize, scale: CGFloat, core: Core, done: @escaping @MainActor @Sendable (UIImage) -> Void) -> Operation {
        let key = key(target, size) as String
        let op = BlockOperation()
        op.addExecutionBlock { [weak op, cache] in
            guard op?.isCancelled == false, let path = core.resolveFile(target: target) else { return }
            guard let source = CGImageSourceCreateWithURL(URL(filePath: path) as CFURL, nil), let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any], let w = p[kCGImagePropertyPixelWidth] as? CGFloat,
                let h = p[kCGImagePropertyPixelHeight] as? CGFloat, w > 0, h > 0
            else { return }
            let by = min(1, max(size.width * scale / w, size.height * scale / h))
            guard op?.isCancelled == false,
                let image = CGImageSourceCreateThumbnailAtIndex(
                    source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: (max(w, h) * by).rounded(.up)] as CFDictionary)
            else { return }
            let ready = UIImage(cgImage: image, scale: scale, orientation: .up)
            cache.setObject(ready, forKey: key as NSString, cost: image.bytesPerRow * image.height)
            DispatchQueue.main.async { MainActor.assumeIsolated { done(ready) } }
        }
        queue.addOperation(op)
        return op
    }
}

final class BaseView: UIView, StoreObserver, UITableViewDataSource, UITableViewDelegate, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
    private let store = Store.shared!
    /// What the file is called; on a phone it's in the bar.
    private let title = Kit.label(.row, .label)
    private let strip = UIScrollView()
    private var pills: [PillView] = []
    private let number = Kit.label(.rowSmall, .label)
    private let message = Kit.label(.row, .label)
    private let side = UIScrollView()
    private let head = UIView()
    private var heads: [HeadCell] = []
    private let headLine = UIView()
    private let table = RowTable()
    private let flow = UICollectionViewFlowLayout()
    private lazy var cards = UICollectionView(frame: .zero, collectionViewLayout: flow)
    private(set) var path: String?
    private(set) var answer: BaseReader.Answer?
    private var again: Base.Sort?
    private var chosen: String?
    private var widths: [CGFloat] = []
    private var right: [Bool] = []
    private var picked: IndexPath?
    private var asked = 0
    private var waiting = false
    private var style = Store.shared.style
    var onOpen: (_ path: String, _ newTab: Bool) -> Void = { _, _ in }
    private var rowHeight: CGFloat { Kit.touched(Kit.phone ? 44 : 32) }
    private var stripHeight: CGFloat { Kit.touched(Kit.phone ? 46 : 38) }
    private var headHeight: CGFloat { Kit.touched(Kit.phone ? 34 : 28) }
    private static var groupHeight: CGFloat { Kit.touched(Kit.phone ? 38 : 32) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        strip.showsHorizontalScrollIndicator = false
        strip.alwaysBounceHorizontal = false
        strip.contentInsetAdjustmentBehavior = .never
        number.textAlignment = .right
        message.numberOfLines = 0
        message.textAlignment = .center
        side.contentInsetAdjustmentBehavior = .never
        side.alwaysBounceVertical = false
        side.isDirectionalLockEnabled = true
        side.delegate = self
        head.addSubview(headLine)
        side.addSubview(table)
        side.addSubview(head)
        table.dataSource = self
        table.delegate = self
        table.register(BaseCell.self, forCellReuseIdentifier: "b")
        table.step = { [weak self] in self?.step($0) }
        table.enter = { [weak self] in if let self, let p = picked { open(p, newTab: false) } }
        table.side = { if $0 < 0, !Kit.phone { Commands.main?.focus(.list) } }
        cards.backgroundColor = .clear
        cards.dataSource = self
        cards.delegate = self
        cards.alwaysBounceVertical = true
        cards.allowsFocus = false
        cards.register(CardCell.self, forCellWithReuseIdentifier: "c")
        cards.register(GroupHeader.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader, withReuseIdentifier: "h")
        for v in [side, cards, title, strip, number, message] as [UIView] { addSubview(v) }
        store.observe(self)
        colors()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: State

    /// Inside a block of a note, which has its name already.
    var isInNote = false { didSet { colors() } }
    private var hasTitle: Bool { !Kit.phone && !isInNote }

    func open(_ path: String, view: String? = nil) {
        guard path != self.path || view != nil else { return }
        self.path = path
        title.text = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        chosen = view ?? store.prefs.local.baseViews?[path]
        again = nil
        picked = nil
        answer = nil
        show()
        ask()
    }

    func close() {
        path = nil
        answer = nil
        asked += 1
    }

    func storeChanged(_ what: Store.Change) {
        if what.contains(.look) {
            colors()
            Kit.redraw(self) { self.show() }
        }
        guard what.contains(.files), path != nil, !waiting else { return }
        waiting = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.waiting = false
            self?.ask()
        }
    }

    private func ask() {
        guard let path, let root = store.root else { return }
        asked += 1
        let n = asked
        BaseReader.shared.ask(store.core, URL(filePath: root).appending(path: path), view: chosen, sort: again) { [weak self] a in
            guard let self, asked == n else { return }
            guard let a else {
                answer = nil
                message.text = tr("Файл не удалось прочитать.")
                return show()
            }
            let old = answer
            guard old?.base != a.base || old?.view != a.view || old?.groups != a.groups || old?.error != a.error else { return }
            answer = a
            message.text = a.error ?? (a.count == 0 ? tr("Под условия этого вида ничего не подходит") : "")
            show(new: old?.view != a.view || old?.base != a.base)
        }
    }

    private var view: Base.View? { answer.map { $0.base.views[$0.view] } }

    /// `new`: another view than was shown: it starts at the top.
    private func show(new: Bool = true) {
        let isCards = view?.kind == .cards
        side.isHidden = answer == nil || isCards || answer?.count == 0
        cards.isHidden = answer == nil || !isCards || answer?.count == 0
        message.isHidden = answer?.count ?? 0 > 0 || message.text?.isEmpty != false
        if answer?.error != nil { message.isHidden = false }
        number.text = answer.map { "\($0.count)" } ?? ""
        if new {
            makeStrip()
            picked = nil
        }
        if let answer, let view, !isCards {
            measure(answer, view)
            makeHeads(answer.base, view)
        }
        layout()
        if isCards {
            cards.reloadData()
            if new { cards.setContentOffset(CGPoint(x: 0, y: -cards.adjustedContentInset.top), animated: false) }
        } else {
            table.reloadData()
            if new {
                table.setContentOffset(CGPoint(x: 0, y: -table.adjustedContentInset.top), animated: false)
                side.contentOffset = .zero
            }
        }
    }

    private func choose(_ i: Int) {
        guard let answer, let path, i != answer.view else { return }
        chosen = answer.base.views[i].name
        again = nil
        if isInNote { return ask() }
        store.prefs.local.baseViews = (store.prefs.local.baseViews ?? [:]).merging([path: chosen!]) { $1 }
        ask()
    }

    /// For the check of the whole app.
    func choose(named: String) { if let i = answer?.base.views.firstIndex(where: { $0.name == named }) { choose(i) } }

    // MARK: The look

    private func colors() {
        style = store.style
        backgroundColor = style.host
        title.isHidden = !hasTitle
        title.face = { [style] in style.titleFont }
        table.rowHeight = rowHeight
        title.textColor = style.titleColor
        number.textColor = style.faint
        message.textColor = style.dim
        head.backgroundColor = style.host
        headLine.backgroundColor = style.line
    }

    private func makeStrip() {
        let names = answer?.base.views.map(\.name) ?? []
        if names != pills.map(\.name) {
            pills.forEach { $0.removeFromSuperview() }
            pills = names.enumerated().map { i, name in
                let b = PillView(name)
                b.isOn = i == answer?.view
                b.addAction(UIAction { [weak self] _ in self?.choose(i) }, for: .touchUpInside)
                strip.addSubview(b)
                return b
            }
        }
        for (i, b) in pills.enumerated() {
            b.style = style
            b.isOn = i == answer?.view
        }
    }

    private func makeHeads(_ base: Base, _ v: Base.View) {
        while heads.count < v.order.count {
            let h = HeadCell()
            heads.append(h)
            head.addSubview(h)
        }
        for (i, h) in heads.enumerated() {
            h.isHidden = i >= v.order.count
            guard i < v.order.count else { continue }
            let p = v.order[i], now = again ?? v.sort.first
            h.set(base.title(p), right: right[i], down: now?.property == p ? now?.down : nil, style)
            h.action = { [weak self] in
                guard let self else { return }
                again = Base.Sort(p, down: now?.property == p ? now?.down == false : false)
                ask()
            }
        }
    }

    /// Columns as wide as what is in them, up to a point.
    private func measure(_ a: BaseReader.Answer, _ v: Base.View) {
        let rows = a.groups.lazy.flatMap(\.rows).prefix(300), bold = UIFont.rowBold, plain = UIFont.row, caption = UIFont.caption
        widths = []
        right = []
        for (i, p) in v.order.enumerated() {
            var w = (a.base.title(p) as NSString).size(withAttributes: [.font: caption]).width + 14, numbers = true, any = false
            for r in rows {
                let value = r.values[i]
                if case .number = value { any = true } else if !value.isEmpty { numbers = false }
                if case .check = value { w = max(w, Kit.sized(20)) } else { w = max(w, (value.shown as NSString).size(withAttributes: [.font: i == 0 ? bold : plain]).width) }
            }
            right.append(numbers && any)
            widths.append(v.widths[p].map { Kit.sized(CGFloat($0)) } ?? min(max(w + 24, 56), Kit.sized(i == 0 ? (Kit.phone ? 220 : 380) : (Kit.phone ? 200 : 260))).rounded(.up))
        }
    }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        layout()
    }

    private func layout() {
        let b = bounds, pad: CGFloat = Kit.phone ? 10 : 12
        guard b.width > 0 else { return }
        let nw = number.intrinsicContentSize.width + pad + 8
        let under = !hasTitle ? 0 : (title.font.lineHeight + 16).rounded()
        title.frame = CGRect(x: pad + 9, y: 6, width: b.width - 2 * (pad + 9), height: under - 12)
        strip.frame = CGRect(x: 0, y: under, width: b.width - nw, height: stripHeight)
        number.frame = CGRect(x: b.width - nw, y: under, width: nw - pad - 4, height: stripHeight)
        var x = pad
        for p in pills {
            p.frame = CGRect(origin: CGPoint(x: x, y: (stripHeight - p.size.height) / 2), size: p.size)
            x += p.size.width + 2
        }
        strip.contentSize = CGSize(width: x + pad, height: stripHeight)
        if let i = answer?.view, pills.indices.contains(i), !strip.isDragging, !strip.isDecelerating, !strip.bounds.contains(pills[i].frame) { strip.scrollRectToVisible(pills[i].frame.insetBy(dx: -20, dy: 0), animated: false) }
        let body = CGRect(x: 0, y: under + stripHeight, width: b.width, height: b.height - under - stripHeight)
        message.frame = CGRect(x: 24, y: under + stripHeight + 60, width: b.width - 48, height: 60)
        cards.frame = body
        side.frame = body
        // What is left over goes to the names.
        var shown = widths
        let total = shown.reduce(0, +) + 2 * pad
        if total < b.width, !shown.isEmpty { shown[0] = min(shown[0] + b.width - total, max(shown[0], 640)) }
        let wide = max(b.width, shown.reduce(0, +) + 2 * pad)
        side.contentSize = CGSize(width: wide, height: body.height)
        head.frame = CGRect(x: 0, y: 0, width: wide, height: headHeight)
        headLine.frame = CGRect(x: 0, y: headHeight - 1, width: wide, height: 1)
        x = pad
        columns = shown.map { w in
            defer { x += w }
            return (x, w)
        }
        for (h, c) in zip(heads, columns) { h.frame = CGRect(x: c.x, y: 0, width: c.w, height: headHeight - 1) }
        table.frame = CGRect(x: 0, y: headHeight, width: wide, height: body.height - headHeight)
        indicator()
        for case let c as BaseCell in table.visibleCells { c.columns = columns }
        let gap: CGFloat = 12
        let want = min(CGFloat(view?.cardSize ?? 200), Kit.phone ? (b.width - 3 * gap) / 2 : 1000)
        // A card may be a fifth narrower than asked for if one more fits so.
        let n = max(1, ((b.width - gap) / (want + gap) + 0.2).rounded(.down))
        let w = ((b.width - gap * (n + 1)) / n).rounded(.down)
        picture = CGSize(width: w, height: view?.image == nil ? 0 : (w * CGFloat(view?.imageRatio ?? 1)).rounded())
        let size = CGSize(width: w, height: picture.height + CardCell.textHeight(max(0, (view?.order.count ?? 1) - 1)))
        if flow.itemSize != size {
            flow.itemSize = size
            flow.minimumInteritemSpacing = gap
            flow.minimumLineSpacing = gap
            flow.sectionInset = UIEdgeInsets(top: 4, left: gap, bottom: gap, right: gap)
        }
        flow.sectionHeadersPinToVisibleBounds = false
        flow.headerReferenceSize = answer?.groups.first?.title == nil ? .zero : CGSize(width: b.width, height: Kit.touched(34))
    }
    private var columns: [(x: CGFloat, w: CGFloat)] = []
    private var picture = CGSize.zero

    /// The table is wider than the screen, its indicator isn't lost.
    private func indicator() { table.verticalScrollIndicatorInsets.right = max(0, side.contentSize.width - side.bounds.width - side.contentOffset.x) }

    func scrollViewDidScroll(_ s: UIScrollView) { if s === side { indicator() } }

    // MARK: Rows

    private func row(_ i: IndexPath) -> Base.Row? {
        guard let g = answer?.groups, g.indices.contains(i.section), g[i.section].rows.indices.contains(i.item) else { return nil }
        return g[i.section].rows[i.item]
    }

    private func open(_ i: IndexPath, newTab: Bool) {
        guard let r = row(i) else { return }
        onOpen(r.path, newTab)
    }

    func focus() { if !Kit.phone { table.becomeFirstResponder() } }
    override var isFocused: Bool { table.isFirstResponder }

    private func step(_ by: Int) {
        guard let g = answer?.groups, view?.kind != .cards, let first = g.firstIndex(where: { !$0.rows.isEmpty }) else { return }
        var i = picked ?? IndexPath(row: by > 0 ? -1 : 0, section: first)
        i.row += by
        if i.row < 0 { i = i.section > 0 ? IndexPath(row: g[i.section - 1].rows.count - 1, section: i.section - 1) : IndexPath(row: 0, section: i.section) }
        if i.row >= g[i.section].rows.count { i = i.section + 1 < g.count ? IndexPath(row: 0, section: i.section + 1) : IndexPath(row: g[i.section].rows.count - 1, section: i.section) }
        let old = picked
        picked = i
        for p in [old, i].compactMap(\.self) { (table.cellForRow(at: p) as? BaseCell)?.isPicked = p == i }
        table.scrollToRow(at: i, at: .none, animated: false)
    }

    func numberOfSections(in t: UITableView) -> Int { view?.kind == .cards ? 0 : answer?.groups.count ?? 0 }
    func tableView(_ t: UITableView, numberOfRowsInSection s: Int) -> Int { answer?.groups[s].rows.count ?? 0 }

    func tableView(_ t: UITableView, cellForRowAt i: IndexPath) -> UITableViewCell {
        let c = t.dequeueReusableCell(withIdentifier: "b", for: i) as! BaseCell
        c.recolor()
        c.columns = columns
        if let r = row(i) { c.set(r.values, right: right) }
        c.isPicked = i == picked
        return c
    }

    func tableView(_ t: UITableView, heightForHeaderInSection s: Int) -> CGFloat { answer?.groups[s].title == nil ? 0 : Self.groupHeight }

    func tableView(_ t: UITableView, viewForHeaderInSection s: Int) -> UIView? {
        guard let g = answer?.groups[s], let title = g.title else { return nil }
        let h = GroupHeader()
        h.set(title, g.rows.count, style)
        return h
    }

    func tableView(_ t: UITableView, didSelectRowAt i: IndexPath) {
        t.deselectRow(at: i, animated: false)
        open(i, newTab: Keys.held.contains(.command))
    }

    func tableView(_ t: UITableView, contextMenuConfigurationForRowAt i: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? { menu(i) }

    private func menu(_ i: IndexPath) -> UIContextMenuConfiguration? {
        guard let r = row(i) else { return nil }
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            UIMenu(children: [
                UIAction(title: tr("Открыть"), image: UIImage(systemName: "doc.text")) { _ in self?.open(i, newTab: false) },
                UIAction(title: tr("Открыть в новой вкладке"), image: UIImage(systemName: "plus.square.on.square")) { _ in self?.open(i, newTab: true) },
                UIAction(title: tr("Скопировать ссылку"), image: UIImage(systemName: "link")) { _ in UIPasteboard.general.string = "[[\(r.name)]]" },
            ])
        })
    }

    // MARK: Cards

    func numberOfSections(in c: UICollectionView) -> Int { view?.kind == .cards ? answer?.groups.count ?? 0 : 0 }
    func collectionView(_ c: UICollectionView, numberOfItemsInSection s: Int) -> Int { answer?.groups[s].rows.count ?? 0 }

    func collectionView(_ c: UICollectionView, cellForItemAt i: IndexPath) -> UICollectionViewCell {
        let cell = c.dequeueReusableCell(withReuseIdentifier: "c", for: i) as! CardCell
        if let r = row(i), let answer, let view { cell.set(r, view.order.map(answer.base.title), picture, fits: view.imageFits, style, store.core) }
        return cell
    }

    func collectionView(_ c: UICollectionView, viewForSupplementaryElementOfKind k: String, at i: IndexPath) -> UICollectionReusableView {
        let h = c.dequeueReusableSupplementaryView(ofKind: k, withReuseIdentifier: "h", for: i) as! GroupHeader
        if let g = answer?.groups[i.section] { h.set(g.title ?? "", g.rows.count, style) }
        return h
    }

    func collectionView(_ c: UICollectionView, didSelectItemAt i: IndexPath) {
        c.deselectItem(at: i, animated: false)
        open(i, newTab: Keys.held.contains(.command))
    }

    func collectionView(_ c: UICollectionView, contextMenuConfigurationForItemsAt list: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? { list.first.flatMap(menu) }
}

/// A view of a base. The one that is shown is lit; the others are under the
/// pointer. As wide as if it were lit, so that a choice moves nothing.
final class PillView: UIControl {
    private static var medium: UIFont { Kit.font(Kit.phone ? 15 : 12, .medium) }
    private let label = Kit.label(.rowSmall, .label)
    let name: String
    private(set) var size = CGSize.zero
    var style = Store.shared.style {
        didSet {
            measure()
            lit()
        }
    }
    var isOn = false { didSet { if isOn != oldValue { lit() } } }
    private var over = false { didSet { if over != oldValue { lit() } } }

    init(_ name: String) {
        self.name = name
        super.init(frame: .zero)
        measure()
        frame.size = size
        label.text = name
        label.textAlignment = .center
        addSubview(label)
        layer.round(Corner.control)
        isAccessibilityElement = true
        accessibilityLabel = name
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover)))
        lit()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func measure() { size = CGSize(width: ((name as NSString).size(withAttributes: [.font: Self.medium]).width + 18).rounded(.up), height: Kit.sized(Kit.phone ? 32 : 24)) }

    private func lit() {
        accessibilityTraits = isOn ? [.button, .selected] : .button
        let color = isOn ? style.row : over ? style.over : .clear, font = isOn ? Self.medium : .rowSmall, ink = isOn ? style.text : style.dim
        Kit.fade(Motion.shade) { self.backgroundColor = color }
        guard label.font != font || label.textColor != ink else { return }
        Kit.fade(Motion.shade, label) {
            self.label.face = { font }
            self.label.textColor = ink
        }
    }

    @objc private func hover(_ g: UIHoverGestureRecognizer) { over = g.state == .began || g.state == .changed }
    override func layoutSubviews() { label.frame = bounds }
}

/// The name of a column; a click puts the rows in its order.
private final class HeadCell: UIControl {
    private let title = Kit.label(.caption, .label)
    private let arrow = UIImageView()
    private var isRight = false
    var action: () -> Void = {}

    init() {
        super.init(frame: .zero)
        arrow.contentMode = .center
        addSubview(title)
        addSubview(arrow)
        isAccessibilityElement = true
        accessibilityTraits = .button
        addAction(UIAction { [weak self] _ in self?.action() }, for: .touchUpInside)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ t: String, right: Bool, down: Bool?, _ s: EditorStyle) {
        title.text = t
        title.textColor = s.dim
        isRight = right
        arrow.isHidden = down == nil
        arrow.image = Kit.symbol(down == true ? "chevron.down" : "chevron.up", Kit.smallIcon, .semibold)
        arrow.tintColor = s.dim
        accessibilityLabel = t
        setNeedsLayout()
    }

    override func layoutSubviews() {
        let room = bounds.width - 16 - (arrow.isHidden ? 0 : Kit.sized(10) + 2), w = min(title.intrinsicContentSize.width, max(0, room)), mark = Kit.sized(10)
        title.frame = CGRect(x: isRight ? bounds.width - 8 - w : 8, y: 0, width: w, height: bounds.height)
        arrow.frame = CGRect(x: isRight ? title.frame.minX - 3 - mark : title.frame.maxX + 3, y: 0, width: mark, height: bounds.height)
    }
}

private final class BaseCell: RowCell {
    private var labels: [UILabel] = []
    private var ticks: [Int: UIImageView] = [:]
    private var count = 0
    private var right: [Bool] = []
    private let line = UIView()
    var columns: [(x: CGFloat, w: CGFloat)] = [] { didSet { setNeedsLayout() } }

    override init(style: CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        title.isHidden = true
        contentView.addSubview(line)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ values: [BaseValue], right: [Bool]) {
        count = values.count
        self.right = right
        line.backgroundColor = style.line.withAlphaComponent(style.line.cgColor.alpha * 0.6)
        while labels.count < count {
            let isName = labels.isEmpty, l = Kit.label(isName ? .rowBold : .row, .label)
            labels.append(l)
            contentView.addSubview(l)
        }
        ticks.values.forEach { $0.isHidden = true }
        for (i, l) in labels.enumerated() {
            l.isHidden = i >= count
            guard i < count else { continue }
            if case .check(let on) = values[i] {
                let t = ticks[i] ?? UIImageView()
                if ticks[i] == nil {
                    ticks[i] = t
                    t.contentMode = .left
                    contentView.addSubview(t)
                }
                t.isHidden = false
                t.image = Kit.symbol(on ? "checkmark.square.fill" : "square", Kit.rowIcon)
                t.tintColor = on ? style.accent : style.faint
                l.text = ""
                l.accessibilityLabel = on ? tr("Да") : tr("Нет")
                continue
            }
            l.text = values[i].shown.replacing("\n", with: " ")
            l.accessibilityLabel = nil
            l.textColor = i == 0 ? style.text : style.dim
            if case .link = values[i], i > 0 { l.textColor = style.accent }
            l.textAlignment = right[i] ? .right : .natural
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = contentView.bounds.height
        for (i, c) in columns.enumerated() where i < count {
            let f = CGRect(x: c.x + 8, y: 0, width: max(0, c.w - 16), height: h)
            labels[i].frame = f
            ticks[i]?.frame = f
        }
        line.frame = CGRect(x: 0, y: h - 0.5, width: contentView.bounds.width, height: 0.5)
    }
}

/// The name of a group and how many are in it.
private final class GroupHeader: UICollectionReusableView {
    private let title = Kit.label(.rowBold, .label), number = Kit.label(.rowSmall, .label)

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(title)
        addSubview(number)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ t: String, _ n: Int, _ s: EditorStyle) {
        title.text = t
        number.text = "\(n)"
        title.textColor = s.text
        number.textColor = s.faint
        backgroundColor = s.host
        setNeedsLayout()
    }

    override func layoutSubviews() {
        let x: CGFloat = Kit.phone ? 18 : 20, w = min(title.intrinsicContentSize.width, max(0, (superview?.superview?.bounds.width ?? bounds.width) - 90))
        title.frame = CGRect(x: x, y: 2, width: w, height: bounds.height - 2)
        number.frame = CGRect(x: title.frame.maxX + 8, y: 2, width: Kit.sized(60), height: bounds.height - 2)
    }
}

private final class CardCell: UICollectionViewCell {
    private let picture = UIImageView()
    private let title = Kit.label(.rowBold, .label)
    private var lines: [UILabel] = []
    private var target: String?
    private var loading: Operation?
    private var style = Store.shared.style
    private var size = CGSize.zero
    private var over = false { didSet { if over != oldValue { shade() } } }
    private static var lineHeight: CGFloat { Kit.sized(Kit.phone ? 20 : 17) }
    private static var titleHeight: CGFloat { Kit.sized(Kit.phone ? 42 : 34) }

    static func textHeight(_ lines: Int) -> CGFloat { 9 + titleHeight + (lines > 0 ? 4 + CGFloat(lines) * lineHeight : 0) + 9 }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.layer.round(Corner.host)
        contentView.layer.borderWidth = 1
        contentView.clipsToBounds = true
        picture.clipsToBounds = true
        title.numberOfLines = 2
        contentView.addSubview(picture)
        contentView.addSubview(title)
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover)))
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func hover(_ g: UIHoverGestureRecognizer) { over = g.state == .began || g.state == .changed }
    private func shade() { Kit.fade(Motion.shade) { self.contentView.backgroundColor = self.over ? self.style.row : self.style.host } }

    override func prepareForReuse() {
        super.prepareForReuse()
        loading?.cancel()
        loading = nil
        target = nil
        picture.image = nil
        over = false
    }

    func set(_ r: Base.Row, _ names: [String], _ size: CGSize, fits: Bool, _ s: EditorStyle, _ core: Core) {
        style = s
        self.size = size
        contentView.backgroundColor = s.host
        contentView.layer.borderColor = s.line.resolvedColor(with: traitCollection).cgColor
        picture.backgroundColor = s.fill
        picture.contentMode = fits ? .scaleAspectFit : .scaleAspectFill
        title.text = r.values.first?.shown ?? r.name
        title.textColor = s.text
        while lines.count < r.values.count - 1 {
            let l = Kit.label(.rowSmall, .label)
            lines.append(l)
            contentView.addSubview(l)
        }
        for (i, l) in lines.enumerated() {
            l.isHidden = i + 1 >= r.values.count
            guard i + 1 < r.values.count else { continue }
            let v = r.values[i + 1]
            var text = v.shown
            if case .check(let on) = v { text = on ? tr("да") : tr("нет") }
            let a = NSMutableAttributedString(string: names[i + 1] + "  ", attributes: [.foregroundColor: s.faint])
            a.append(NSAttributedString(string: text.isEmpty ? "—" : text, attributes: [.foregroundColor: s.dim]))
            l.attributedText = a
        }
        let want: String? = switch r.image {
        case .link(let t, _): t
        case .text(let t) where !t.contains("://"): t
        default: nil
        }
        guard want != target || picture.image == nil else { return setNeedsLayout() }
        loading?.cancel()
        target = want
        picture.image = nil
        if let want, size.height > 0 {
            if let ready = Thumbs.shared.ready(want, size) {
                picture.image = ready
            } else {
                loading = Thumbs.shared.load(want, size, scale: traitCollection.displayScale, core: core) { [weak self] image in
                    guard let self, target == want else { return }
                    picture.image = image
                    picture.alpha = 0
                    Kit.fade(Motion.appear) { self.picture.alpha = 1 }
                }
            }
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = contentView.bounds.width - 20
        picture.frame = CGRect(x: 0, y: 0, width: contentView.bounds.width, height: size.height)
        let h = min(title.sizeThatFits(CGSize(width: w, height: 100)).height, Self.titleHeight)
        title.frame = CGRect(x: 10, y: size.height + 9, width: w, height: h)
        for (i, l) in lines.enumerated() { l.frame = CGRect(x: 10, y: size.height + 9 + Self.titleHeight + 4 + CGFloat(i) * Self.lineHeight, width: w, height: Self.lineHeight) }
    }
}
