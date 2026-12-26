// A PDF: pages that scroll inside the block, as in Obsidian.
//
// A note may have dozens of them, so while it scrolls only a picture of the
// page is there; the reader itself takes its place when the note stands still.

#if canImport(UIKit)
import SunderstoneBlocks
import PDFKit
import UIKit

/// The colours a page is drawn in: the theme's, or its own.
private struct PageColors: @unchecked Sendable, Hashable {
    var paper: CGColor
    var isDark: Bool

    /// Over a page that is drawn already.
    func apply(_ c: CGContext, _ area: CGRect) {
        c.saveGState()
        if isDark {
            // White paper turns black, and then as dark as the note.
            c.setBlendMode(.difference)
            c.setFillColor(gray: 1, alpha: 1)
            c.fill(area)
            c.setBlendMode(.screen)
        } else {
            c.setBlendMode(.multiply)
        }
        c.setFillColor(paper)
        c.fill(area)
        c.restoreGState()
    }
}

/// Gives a document its pages; PDFKit draws them on its own threads.
private final class PageLook: NSObject, PDFDocumentDelegate, @unchecked Sendable {
    let colors = Locked<PageColors?>(nil)
    func classForPage() -> AnyClass { ThemedPage.self }
}

private final class ThemedPage: PDFPage {
    override func draw(with box: PDFDisplayBox, to c: CGContext) {
        guard let colors = (document?.delegate as? PageLook)?.colors.with({ $0 }) else { return super.draw(with: box, to: c) }
        let area = c.boundingBoxOfClipPath
        c.setFillColor(gray: 1, alpha: 1)
        c.fill(area)
        c.saveGState()
        super.draw(with: box, to: c)
        c.restoreGState()
        colors.apply(c, area)
    }
}

/// Where a PDF was left, while the app runs.
struct PdfPlace: Equatable {
    var page: Int
    /// The point of the page at the top left of the view.
    var x: CGFloat, y: CGFloat
    /// nil: as the options have it.
    var scale: CGFloat?
}

final class PdfBody: UIView, FileBody {
    private static var places: [String: PdfPlace] = [:]
    private static let pictures: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 60 << 20
        return c
    }()

    private var ref: FileReference
    private let facts: FileFacts
    private let isFull: Bool
    private let key: String
    private var style: EditorStyle
    private let picture = UIImageView()
    private var pictureKey = ""
    private var reader: PdfReader?
    private let look = PageLook()
    private var isLoading = false
    /// The page it was sent to, until the user scrolls. PDFKit learns of it a
    /// moment later, and of the last ones never: they don't reach the top.
    private var aim: (page: Int, at: CGPoint, y: CGFloat, until: CFTimeInterval)?
    /// Opened by a link to a page: that is where to be, and not where the
    /// file was left, until it has been there.
    private var linked: Int?
    private var moves: NSKeyValueObservation?
    private var scale: CGFloat?
    private var options = FileHost.options

    private let back = FileButton("chevron.left", tr("Предыдущая страница"), 11)
    private let forward = FileButton("chevron.right", tr("Следующая страница"), 11)
    private let number = FileButton("", tr("Перейти к странице…"), 12)
    var controls: [UIView] { facts.pages > 1 ? [back, number, forward] : [] }

    init(_ ref: FileReference, _ facts: FileFacts, _ style: EditorStyle, full: Bool, key: String) {
        self.ref = ref
        self.facts = facts
        self.style = style
        self.key = key
        isFull = full
        super.init(frame: .zero)
        linked = full ? ref.page : nil
        picture.contentMode = .topLeft
        picture.clipsToBounds = true
        addSubview(picture)
        back.addAction(UIAction { [weak self] _ in self?.turn(-1) }, for: .touchUpInside)
        forward.addAction(UIAction { [weak self] _ in self?.turn(1) }, for: .touchUpInside)
        number.addAction(UIAction { [weak self] _ in self?.askPage() }, for: .touchUpInside)
        NotificationCenter.default.addObserver(self, selector: #selector(optionsChanged), name: FileHost.changed, object: nil)
        colors(style)
        showNumber()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The page that is read, from 1.
    var page: Int {
        if let aim { return aim.page }
        if let reader, let p = reader.currentPage, let i = reader.document?.index(for: p), i != NSNotFound { return i + 1 }
        return min(max(1, linked ?? Self.places[key].map { $0.page + 1 } ?? ref.page ?? 1), max(1, facts.pages))
    }

    var isAwake: Bool { reader != nil }
    func take(_ new: FileReference) { ref = new }

    // MARK: Look

    func colors(_ s: EditorStyle) {
        style = s
        backgroundColor = s.fill
        for b in [back, number, forward] { b.colors(s) }
        recolor()
    }

    private var pageColors: PageColors? {
        guard options.themed else { return nil }
        return PageColors(paper: style.background.resolvedColor(with: traitCollection).cgColor, isDark: traitCollection.userInterfaceStyle == .dark)
    }

    private func recolor() {
        let new = pageColors
        guard new != look.colors.with({ $0 }) else { return }
        look.colors.with { $0 = new }
        reader?.backgroundColor = .clear
        if let reader, let d = reader.document {
            // The tiles it has are in the old colours.
            keepPlace()
            reader.document = nil
            reader.document = d
            fit()
            restorePlace()
        }
        paintPicture()
    }

    // MARK: The picture

    override func layoutSubviews() {
        super.layoutSubviews()
        if picture.frame != bounds {
            picture.frame = bounds
            paintPicture()
        }
        guard let reader, reader.frame != bounds, bounds.width > 0 else { return }
        let wide = reader.frame.width != bounds.width || options.fit == .page || options.pages == .single
        if wide { keepPlace() }
        reader.frame = bounds
        if wide {
            reader.layoutIfNeeded()
            fit()
            restorePlace()
        }
    }

    /// A page as wide as the block, or whole.
    private func paintPicture() {
        guard reader == nil, bounds.width > 40, bounds.height > 20, facts.pages > 0 else { return }
        let page = page, size = bounds.size, density = traitCollection.displayScale, url = facts.url, colors = pageColors, whole = options.fit == .page
        let key = "\(page) \(Int(size.width))x\(Int(size.height)) \(colors?.hashValue ?? 0) \(whole) \(facts.changed?.timeIntervalSince1970 ?? 0) \(url.path(percentEncoded: false))"
        guard key != pictureKey else { return }
        pictureKey = key
        if let ready = Self.pictures.object(forKey: key as NSString) { return picture.image = ready }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let d = CGPDFDocument(url as CFURL), let p = d.page(at: page), let made = Self.draw(p, size, density, colors, whole: whole) else { return }
            DispatchQueue.main.async {
                Self.pictures.setObject(made, forKey: key as NSString, cost: Int(size.width * size.height * density * density) * 4)
                guard let self, self.pictureKey == key, self.reader == nil else { return }
                self.picture.image = made
                self.picture.alpha = 0
                Motion.fade { self.picture.alpha = 1 }
            }
        }
    }

    private nonisolated static func draw(_ p: CGPDFPage, _ size: CGSize, _ density: CGFloat, _ colors: PageColors?, whole: Bool) -> UIImage? {
        let box = p.getBoxRect(.cropBox), turned = p.rotationAngle % 180 != 0
        let own = turned ? CGSize(width: box.height, height: box.width) : box.size
        guard own.width > 0, own.height > 0 else { return nil }
        let by = whole ? min(size.width / own.width, size.height / own.height) : size.width / own.width
        let page = CGRect(x: ((size.width - own.width * by) / 2).rounded(), y: 0, width: own.width * by, height: own.height * by)
        let f = UIGraphicsImageRendererFormat()
        f.scale = density
        return UIGraphicsImageRenderer(size: size, format: f).image { r in
            let c = r.cgContext
            c.clip(to: page)
            c.setFillColor(gray: 1, alpha: 1)
            c.fill(page)
            c.saveGState()
            c.translateBy(x: page.minX, y: page.maxY)
            c.scaleBy(x: by, y: -by)
            // Only turns and moves it: it never makes a page larger.
            c.concatenate(p.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: own), rotate: 0, preserveAspectRatio: true))
            c.drawPDFPage(p)
            c.restoreGState()
            colors?.apply(c, page)
        }
    }

    // MARK: The reader

    func wake() {
        guard reader == nil, !isLoading, bounds.width > 40 else { return }
        isLoading = true
        let url = facts.url, look = look
        struct Box: @unchecked Sendable { let document: PDFDocument? }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let d = PDFDocument(url: url)
            d?.delegate = look
            let box = Box(document: d)
            DispatchQueue.main.async { self?.start(box.document) }
        }
    }

    private func start(_ d: PDFDocument?) {
        isLoading = false
        guard let d, reader == nil, superview != nil else { return }
        let r = PdfReader(frame: bounds)
        aim = nil
        r.link = { [weak self] in self.map { "[[\(FileHost.link($0.facts.url))#page=\($0.page)]]" } ?? "" }
        r.backgroundColor = .clear
        r.pageShadowsEnabled = false
        r.displaysPageBreaks = true
        r.pageBreakMargins = UIEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
        r.isFindInteractionEnabled = true
        r.accessibilityIdentifier = "pdf"
        r.displayMode = Self.mode(options.pages)
        r.document = d
        reader = r
        insertSubview(r, belowSubview: picture)
        r.layoutIfNeeded()
        fit()
        restorePlace()
        moves = r.scroll?.observe(\.contentOffset) { [weak self] _, _ in MainActor.assumeIsolated { self?.scrolled() } }
        NotificationCenter.default.addObserver(self, selector: #selector(pageChanged), name: .PDFViewPageChanged, object: r)
        NotificationCenter.default.addObserver(self, selector: #selector(scaleChanged), name: .PDFViewScaleChanged, object: r)
        showNumber()
        // Its first tiles are drawn a moment later.
        UIView.animate(withDuration: Motion.enabled ? Motion.fade : 0, delay: 0.12, options: [.allowUserInteraction]) { self.picture.alpha = 0 } completion: { _ in
            self.picture.isHidden = true
        }
    }

    func sleep() { keepPlace() }

    private static func mode(_ p: FileOptions.Pages) -> PDFDisplayMode {
        switch p {
        case .scroll: .singlePageContinuous
        case .single: .singlePage
        case .two: .twoUpContinuous
        }
    }

    /// The page as wide as the block, or all of it.
    private var fitting: CGFloat {
        guard let reader, let p = reader.currentPage ?? reader.document?.page(at: 0) else { return 1 }
        let b = p.bounds(for: reader.displayBox), turned = p.rotation % 180 != 0
        let w = (turned ? b.height : b.width) * (options.pages == .two ? 2 : 1), h = turned ? b.width : b.height
        guard w > 0, h > 0 else { return 1 }
        let wide = bounds.width / w
        return options.fit == .page ? min(wide, bounds.height / h) : wide
    }

    private var isScaling = false
    private func fit() {
        guard let reader else { return }
        let f = fitting
        isScaling = true
        reader.minScaleFactor = min(f * 0.5, scale ?? f)
        reader.maxScaleFactor = max(f * 8, scale ?? f)
        reader.scaleFactor = scale ?? f
        isScaling = false
    }

    @objc private func scaleChanged() {
        guard !isScaling, let reader else { return }
        let f = fitting
        scale = abs(reader.scaleFactor - f) < f * 0.01 ? nil : reader.scaleFactor
    }

    private func zoom(_ by: CGFloat) {
        guard let reader else { return }
        keepPlace()
        scale = min(max(reader.scaleFactor * by, reader.minScaleFactor), reader.maxScaleFactor)
        fit()
        restorePlace()
    }

    // MARK: The place

    private var scroll: UIScrollView? { reader?.scroll }

    private func keepPlace() {
        if let aim, reader != nil { return Self.places[key] = PdfPlace(page: aim.page - 1, x: aim.at.x, y: aim.at.y, scale: scale) }
        guard let reader, let d = reader.document, bounds.height > 0, let p = reader.page(for: CGPoint(x: bounds.midX, y: 4), nearest: true) else { return }
        let at = reader.convert(CGPoint(x: 0, y: 0), to: p)
        Self.places[key] = PdfPlace(page: d.index(for: p), x: at.x, y: at.y, scale: scale)
        if Self.places.count > 2000 { Self.places.removeAll() }
    }

    private func restorePlace() {
        guard let reader, let d = reader.document else { return }
        if let n = linked, let p = d.page(at: min(n, d.pageCount) - 1) {
            linked = nil
            top(of: p)
        } else if let k = Self.places[key], let p = d.page(at: k.page) {
            if let s = k.scale, scale == nil {
                scale = s
                fit()
            }
            move(p, CGPoint(x: scale == nil ? p.bounds(for: reader.displayBox).minX : k.x, y: k.y))
        } else if let n = ref.page, let p = d.page(at: min(n, d.pageCount) - 1) {
            top(of: p)
        } else if let p = d.page(at: 0) {
            top(of: p)
        }
    }

    private func top(of p: PDFPage) {
        guard let reader else { return }
        let b = p.bounds(for: reader.displayBox)
        // The corner that is at the top on a page that is turned.
        let corner: CGPoint = switch ((p.rotation % 360) + 360) % 360 {
        case 90: CGPoint(x: b.minX, y: b.minY)
        case 180: CGPoint(x: b.maxX, y: b.minY)
        case 270: CGPoint(x: b.maxX, y: b.maxY)
        default: CGPoint(x: b.minX, y: b.maxY)
        }
        move(p, corner)
    }

    /// Puts a point of the page at the top left.
    private func move(_ p: PDFPage, _ at: CGPoint, animated: Bool = false) {
        guard let reader else { return }
        aim = nil
        if options.pages == .single, reader.currentPage != p { reader.go(to: p) }
        reader.layoutIfNeeded()
        guard let s = scroll else { return reader.go(to: p) }
        let now = reader.convert(at, from: p)
        let most = CGPoint(x: max(0, s.contentSize.width - s.bounds.width), y: max(0, s.contentSize.height - s.bounds.height))
        let to = CGPoint(x: min(max(0, s.contentOffset.x + now.x), most.x), y: min(max(0, s.contentOffset.y + now.y), most.y))
        let isShort = now.y > to.y - s.contentOffset.y + 1
        if isShort || !animated, let i = reader.document?.index(for: p) { aim = (i + 1, at, to.y, CACurrentMediaTime() + (animated ? 0.6 : 0)) }
        s.setContentOffset(to, animated: animated && !Motion.still)
        showNumber()
    }

    private func scrolled() {
        guard let aim, let s = scroll, abs(s.contentOffset.y - aim.y) > 2, CACurrentMediaTime() > aim.until else { return }
        self.aim = nil
        showNumber()
    }

    /// Goes to a page, from 1.
    func show(page n: Int) {
        guard let reader, let p = reader.document?.page(at: min(max(1, n), facts.pages) - 1) else {
            Self.places[key] = PdfPlace(page: n - 1, x: 0, y: .greatestFiniteMagnitude, scale: nil)
            return paintPicture()
        }
        if options.pages == .single {
            let t = CATransition()
            t.type = .fade
            t.duration = Motion.fade
            if !Motion.still { reader.layer.add(t, forKey: "page") }
            reader.go(to: p)
        }
        top(of: p)
        pageChanged()
    }

    private func turn(_ by: Int) {
        wake()
        let step = options.pages == .two ? 2 * by : by, to = min(max(1, page + step), facts.pages)
        guard let reader, let p = reader.document?.page(at: to - 1), options.pages != .single else { return show(page: to) }
        let b = p.bounds(for: reader.displayBox)
        move(p, CGPoint(x: b.minX, y: b.maxY), animated: true)
    }

    @objc private func pageChanged() {
        // By find, where one page takes the place of another.
        if options.pages == .single { aim = nil }
        showNumber()
    }

    private func showNumber() {
        let now = page, text = "\(now) / \(facts.pages)"
        back.isEnabled = now > 1
        forward.isEnabled = now < facts.pages
        guard number.text != text else { return }
        number.text = text
        (superview as? FileBlockView)?.stripChanged()
    }

    private func askPage() {
        guard let c = controller else { return }
        let a = UIAlertController(title: tr("Перейти к странице…"), message: nil, preferredStyle: .alert)
        a.addTextField { [facts] f in
            f.placeholder = "1–\(facts.pages)"
            f.keyboardType = .numberPad
        }
        a.addAction(UIAlertAction(title: tr("Отмена"), style: .cancel))
        let go = UIAlertAction(title: tr("Перейти"), style: .default) { [weak self, weak a] _ in
            guard let n = a?.textFields?.first?.text.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) else { return }
            self?.show(page: n)
        }
        a.addAction(go)
        a.preferredAction = go
        c.present(a, animated: true)
    }

    // MARK: Options

    @objc private func optionsChanged() {
        // Asked for before the pages are laid out anew.
        let old = options, now = page
        options = FileHost.options
        guard old != options else { return }
        recolor()
        guard old.fit != options.fit || old.pages != options.pages else { return }
        paintPicture()
        guard let reader else { return }
        scale = nil
        Self.places[key] = nil
        reader.displayMode = Self.mode(options.pages)
        fit()
        show(page: now)
    }

    func menu() -> [UIMenuElement] {
        func pick(_ title: String, _ icon: String, _ on: Bool, _ body: @escaping () -> Void) -> UIAction { UIAction(title: title, image: UIImage(systemName: icon), state: on ? .on : .off) { _ in body() } }
        let o = FileHost.options
        let smaller = UIAction(title: tr("Мельче"), image: UIImage(systemName: "minus.magnifyingglass"), attributes: .keepsMenuPresented) { [weak self] _ in self?.zoom(1 / 1.2) }
        let larger = UIAction(title: tr("Крупнее"), image: UIImage(systemName: "plus.magnifyingglass"), attributes: .keepsMenuPresented) { [weak self] _ in self?.zoom(1.2) }
        let zooms = UIMenu(options: .displayInline, children: [smaller, larger])
        zooms.preferredElementSize = .medium
        let view = UIMenu(title: tr("Вид · файл"), image: UIImage(systemName: "eye"), children: [
            UIMenu(options: .displayInline, children: [
                pick(tr("По ширине"), "arrow.left.and.right.square", o.fit == .width && scale == nil) { [weak self] in self?.fit(.width) },
                pick(tr("Страница целиком"), "arrow.up.left.and.down.right.and.arrow.up.right.and.down.left", o.fit == .page && scale == nil) { [weak self] in self?.fit(.page) },
            ]),
            UIMenu(options: .displayInline, children: [
                pick(tr("Страницы лентой"), "scroll", o.pages == .scroll) { FileHost.options.pages = .scroll },
                pick(tr("По одной странице"), "doc", o.pages == .single) { FileHost.options.pages = .single },
                pick(tr("По две страницы"), "book", o.pages == .two) { FileHost.options.pages = .two },
            ]),
            pick(tr("В цветах темы"), "circle.lefthalf.filled", o.themed) { FileHost.options.themed.toggle() },
        ])
        var places: [UIMenuElement] = []
        if let list = outline(), !list.isEmpty { places.append(UIMenu(title: tr("Содержание"), image: UIImage(systemName: "list.bullet.indent"), children: list)) }
        if facts.pages > 1 { places.append(UIAction(title: tr("Перейти к странице…"), image: UIImage(systemName: "number")) { [weak self] _ in self?.askPage() }) }
        places.append(UIAction(title: tr("Найти в файле"), image: UIImage(systemName: "magnifyingglass")) { [weak self] _ in _ = self?.find() })
        let now = page
        var link: [UIMenuElement] = [
            UIAction(title: tr("Скопировать ссылку на страницу"), image: UIImage(systemName: "link")) { [facts] _ in UIPasteboard.general.string = "[[\(FileHost.link(facts.url))#page=\(now)]]" },
        ]
        if facts.pages > 1 { link.append(UIAction(title: tr("Поделиться этой страницей"), image: UIImage(systemName: "doc")) { [weak self] _ in self?.sharePage(now) }) }
        if let onOption = (superview as? FileBlockView)?.onOption, facts.pages > 1 {
            let isFirst = (ref.page ?? 1) == now
            if !isFirst { link.append(UIAction(title: tr("Начинать с этой страницы"), image: UIImage(systemName: "bookmark")) { _ in onOption("page", now == 1 ? nil : now) }) }
        }
        return [zooms, view, UIMenu(options: .displayInline, children: places), UIMenu(options: .displayInline, children: link)]
    }

    private func fit(_ f: FileOptions.Fit) {
        if FileHost.options.fit != f { return FileHost.options.fit = f }
        // The same fit again: back from the reader's own zoom.
        keepPlace()
        scale = nil
        Self.places[key]?.scale = nil
        fit()
        restorePlace()
    }

    /// The document's own table of contents, two levels of it.
    private func outline() -> [UIMenuElement]? {
        guard let root = reader?.document?.outlineRoot else { return nil }
        func items(_ o: PDFOutline, _ depth: Int) -> [UIMenuElement] {
            (0..<min(o.numberOfChildren, 60)).compactMap { i in
                guard let c = o.child(at: i), let title = c.label, !title.isEmpty else { return nil }
                let go = UIAction(title: title) { [weak self] _ in
                    guard let self, let p = (c.destination ?? (c.action as? PDFActionGoTo)?.destination)?.page, let i = reader?.document?.index(for: p) else { return }
                    show(page: i + 1)
                }
                guard depth < 1, c.numberOfChildren > 0 else { return go }
                return UIMenu(title: title, children: [go] + items(c, depth + 1))
            }
        }
        return items(root, 0)
    }

    private func sharePage(_ n: Int) {
        wake()
        guard let p = PDFDocument(url: facts.url)?.page(at: n - 1) else { return }
        let one = PDFDocument()
        one.insert(p, at: 0)
        let to = FileManager.default.temporaryDirectory.appending(path: "\(facts.url.deletingPathExtension().lastPathComponent), \(tr("с. \(n)")).pdf")
        guard one.write(to: to) else { return }
        FileHost.share([to], from: number)
    }

    func find() -> Bool {
        guard let reader else { return false }
        reader.findInteraction.presentFindNavigator(showingReplace: false)
        return true
    }

    func focus() -> Bool { reader?.becomeFirstResponder() ?? false }
}

/// PDFKit's view, with a few words of its own in the menu of a selection.
final class PdfReader: PDFView {
    var link: () -> String = { "" }

    /// UIKit asks a view it searches which of its scroll views to move from
    /// under the search bar; PDFKit doesn't say.
    @objc(_findInteractionScrollViewForInsetAdjustment:) func scrollUnderFind(_ i: UIFindInteraction) -> UIScrollView? { scroll }

    /// What is found comes to the very top, where the search bar is on the Mac.
    override func go(to r: CGRect, on p: PDFPage) {
        super.go(to: r, on: p)
        guard findInteraction.isFindNavigatorVisible, traitCollection.userInterfaceIdiom == .mac, let s = scroll else { return }
        let top = convert(r, from: p).minY, room = s.adjustedContentInset.top + 24
        if top < room { s.contentOffset.y = max(-s.adjustedContentInset.top, s.contentOffset.y - (room - top)) }
    }

    var scroll: UIScrollView? {
        func find(_ v: UIView) -> UIScrollView? {
            if let s = v as? UIScrollView { return s }
            for x in v.subviews { if let s = find(x) { return s } }
            return nil
        }
        return find(self)
    }

    override func buildMenu(with b: any UIMenuBuilder) {
        super.buildMenu(with: b)
        guard currentSelection?.string?.isEmpty == false else { return }
        let quote = UIAction(title: tr("Скопировать как цитату"), image: UIImage(systemName: "text.quote")) { [weak self] _ in
            guard let self, let text = currentSelection?.string else { return }
            UIPasteboard.general.string = text.split(separator: "\n").map { "> " + $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n") + "\n>\n> " + link()
        }
        b.insertSibling(UIMenu(options: .displayInline, children: [quote]), afterMenu: .standardEdit)
    }
}
#endif
