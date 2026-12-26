// Obsidian's canvas, to look at: moved and zoomed, not changed.

#if canImport(UIKit)
import SunderstoneBlocks
import UIKit

final class CanvasBody: UIView, FileBody, UIScrollViewDelegate {
    private let facts: FileFacts
    private let images: ImageStore
    private var style: EditorStyle
    private var canvas: CanvasFile?
    private var origin = CGPoint.zero
    private let scroll = UIScrollView()
    /// Zoomed by the scroll view; what is seen is drawn by `page` at every
    /// step, so letters are sharp at any size.
    private let plane = UIView()
    private let page = Page()
    private var texts: [Int: NSAttributedString] = [:]
    private var wanted: Set<String> = []
    private var fitted = CGSize.zero
    private let smaller = FileButton("minus.magnifyingglass", tr("Мельче")), larger = FileButton("plus.magnifyingglass", tr("Крупнее"))
    var controls: [UIView] { [smaller, larger] }

    init(_ facts: FileFacts, _ style: EditorStyle, _ images: ImageStore) {
        self.facts = facts
        self.style = style
        self.images = images
        super.init(frame: .zero)
        page.backgroundColor = .clear
        page.isOpaque = false
        page.isUserInteractionEnabled = false
        page.paint = { [weak self] _ in self?.paint() }
        scroll.delegate = self
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.addSubview(plane)
        addSubview(page)
        addSubview(scroll)
        smaller.addAction(UIAction { [weak self] _ in self?.zoom(1 / 1.4) }, for: .touchUpInside)
        larger.addAction(UIAction { [weak self] _ in self?.zoom(1.4) }, for: .touchUpInside)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (v: CanvasBody, _) in v.page.setNeedsDisplay() }
        canvas = (try? Data(contentsOf: facts.url)).flatMap(CanvasFile.init)
        let b = (canvas?.bounds ?? .zero).insetBy(dx: -40, dy: -40)
        origin = b.origin
        plane.frame = CGRect(origin: .zero, size: b.size)
        scroll.contentSize = b.size
        page.isAccessibilityElement = true
        page.accessibilityLabel = words
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Drawn, so the screen reader gets its words as text.
    private var words: String {
        (canvas?.nodes ?? []).map { n in
            switch n.content {
            case .text(let s), .file(let s), .link(let s), .group(let s): s
            }
        }.joined(separator: "\n")
    }

    func colors(_ s: EditorStyle) {
        style = s
        texts = [:]
        backgroundColor = .clear
        page.setNeedsDisplay()
    }

    // MARK: Place and size

    override func layoutSubviews() {
        page.frame = bounds
        scroll.frame = bounds
        guard bounds.size != fitted, bounds.width > 0, bounds.height > 0, plane.bounds.width > 0 else { return }
        fitted = bounds.size
        // All of it at first.
        let all = min(bounds.width / plane.bounds.width, bounds.height / plane.bounds.height)
        scroll.minimumZoomScale = min(all, 1)
        scroll.maximumZoomScale = 3
        scroll.zoomScale = min(all, 1)
        center()
        scroll.contentOffset = CGPoint(x: -scroll.contentInset.left, y: -scroll.contentInset.top)
        page.setNeedsDisplay()
    }

    private func center() {
        let x = max(0, (scroll.bounds.width - scroll.contentSize.width) / 2), y = max(0, (scroll.bounds.height - scroll.contentSize.height) / 2)
        scroll.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    private func zoom(_ by: CGFloat) {
        let to = min(max(scroll.zoomScale * by, scroll.minimumZoomScale), scroll.maximumZoomScale)
        let c = plane.convert(CGPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), from: scroll)
        let size = CGSize(width: bounds.width / to, height: bounds.height / to)
        scroll.zoom(to: CGRect(x: c.x - size.width / 2, y: c.y - size.height / 2, width: size.width, height: size.height), animated: false)
        guard !Motion.still else { return }
        let t = CATransition()
        t.type = .fade
        t.duration = Motion.fade
        page.layer.add(t, forKey: "zoom")
    }

    func viewForZooming(in s: UIScrollView) -> UIView? { plane }
    func scrollViewDidScroll(_ s: UIScrollView) { page.setNeedsDisplay() }
    func scrollViewDidZoom(_ s: UIScrollView) {
        center()
        page.setNeedsDisplay()
    }

    // MARK: Drawing

    private func paint() {
        guard let c = UIGraphicsGetCurrentContext(), let canvas else { return }
        let shown = plane.frame, offset = scroll.contentOffset
        let scale = plane.bounds.width > 0 ? shown.width / plane.bounds.width : 1
        guard scale > 0 else { return }
        c.translateBy(x: shown.minX - offset.x, y: shown.minY - offset.y)
        c.scaleBy(x: scale, y: scale)
        c.translateBy(x: -origin.x, y: -origin.y)
        let seen = c.boundingBoxOfClipPath
        for e in canvas.edges { draw(e, canvas, scale) }
        for (i, n) in canvas.nodes.enumerated() where n.frame.insetBy(dx: -30, dy: -40).intersects(seen) { draw(n, i, scale) }
    }

    private func color(_ v: CanvasFile.Color?) -> UIColor? {
        switch v {
        case .preset(let n): [UIColor.systemRed, .systemOrange, .systemYellow, .systemGreen, .systemTeal, .systemPurple][n - 1]
        case .rgb(let v): UIColor(red: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        case nil: nil
        }
    }

    private func draw(_ n: CanvasFile.Node, _ i: Int, _ scale: CGFloat) {
        let own = color(n.color), shape = UIBezierPath(roundedRect: n.frame, cornerRadius: Corner.host)
        shape.lineWidth = max(1.5, 1 / scale)
        if case .group(let label) = n.content {
            (own ?? style.dim).withAlphaComponent(0.07).setFill()
            shape.fill()
            (own ?? style.line).setStroke()
            shape.stroke()
            NSAttributedString(string: label, attributes: [.font: style.font(size: 18, weight: .medium), .foregroundColor: own ?? style.dim]).draw(at: CGPoint(x: n.frame.minX + 4, y: n.frame.minY - 28))
            return
        }
        style.host.setFill()
        shape.fill()
        (own?.withAlphaComponent(0.1) ?? style.fill).setFill()
        shape.fill()
        let c = UIGraphicsGetCurrentContext()
        c?.saveGState()
        shape.addClip()
        let inside = n.frame.insetBy(dx: 16, dy: 12)
        if case .file(let path) = n.content, ImageReference.isImage(path), let image = picture(path, n.frame.size) {
            // Whole, as wide or as high as the card.
            let by = min(n.frame.width / image.size.width, n.frame.height / image.size.height), size = CGSize(width: image.size.width * by, height: image.size.height * by)
            image.draw(in: CGRect(x: n.frame.midX - size.width / 2, y: n.frame.midY - size.height / 2, width: size.width, height: size.height))
        } else if scale * style.bodySize > 2.5 {
            text(i, n).draw(with: inside, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
        }
        c?.restoreGState()
        (own ?? style.line).setStroke()
        shape.stroke()
    }

    private func picture(_ path: String, _ size: CGSize) -> UIImage? {
        guard let own = images.size(path) else { return nil }
        let w = min(size.width, own.width), fit = CGSize(width: w, height: w * own.height / own.width), density = traitCollection.displayScale
        if let ready = images.cached(path, width: fit.width, scale: density) { return ready }
        if wanted.insert(path).inserted { images.load(path, size: fit, scale: density) { [weak self] _ in self?.page.setNeedsDisplay() } }
        return nil
    }

    /// The Markdown of a card, as the note would have it.
    private func text(_ i: Int, _ n: CanvasFile.Node) -> NSAttributedString {
        if let t = texts[i] { return t }
        let out = NSMutableAttributedString()
        func title(_ s: String) { out.append(NSAttributedString(string: s, attributes: [.font: style.font(size: style.bodySize + 1, weight: .semibold), .foregroundColor: style.text])) }
        func body(_ s: String) {
            for b in BlockDocument(text: String(s.prefix(4000))).blocks {
                if out.length > 0 { out.append(NSAttributedString(string: "\n", attributes: [.font: style.font(size: 6, weight: .regular)])) }
                let lead: String = switch b.type {
                case .bullet: "•  "
                case .ordered: b.marker + " "
                case .task(let state): state == " " ? "☐ " : "☑ "
                default: ""
                }
                if !lead.isEmpty { out.append(NSAttributedString(string: String(repeating: "    ", count: b.depth) + lead, attributes: [.font: style.font(size: style.bodySize, weight: .regular), .foregroundColor: style.dim])) }
                out.append(BlockText.make(b, style))
                out.append(NSAttributedString(string: "\n"))
            }
        }
        switch n.content {
        case .text(let s): body(s)
        case .link(let s): out.append(NSAttributedString(string: s, attributes: [.font: style.font(size: style.bodySize, weight: .regular), .foregroundColor: style.accent]))
        case .file(let path):
            title(FileReference(path).name.replacingOccurrences(of: ".md", with: "") + "\n")
            if let start = images.note(path) { out.append(NSAttributedString(string: start, attributes: [.font: style.font(size: style.bodySize - 1, weight: .regular), .foregroundColor: style.dim])) }
        case .group: break
        }
        texts[i] = out
        return out
    }

    private func draw(_ e: CanvasFile.Edge, _ canvas: CanvasFile, _ scale: CGFloat) {
        let a = canvas.nodes[e.from].frame, b = canvas.nodes[e.to].frame
        let across = abs(a.midX - b.midX) > abs(a.midY - b.midY)
        let out = e.fromSide ?? (across ? (b.midX > a.midX ? .right : .left) : (b.midY > a.midY ? .bottom : .top))
        let into = e.toSide ?? (across ? (b.midX > a.midX ? .left : .right) : (b.midY > a.midY ? .top : .bottom))
        func point(_ f: CGRect, _ s: CanvasFile.Side) -> (CGPoint, CGVector) {
            switch s {
            case .top: (CGPoint(x: f.midX, y: f.minY), CGVector(dx: 0, dy: -1))
            case .bottom: (CGPoint(x: f.midX, y: f.maxY), CGVector(dx: 0, dy: 1))
            case .left: (CGPoint(x: f.minX, y: f.midY), CGVector(dx: -1, dy: 0))
            case .right: (CGPoint(x: f.maxX, y: f.midY), CGVector(dx: 1, dy: 0))
            }
        }
        let (p, pd) = point(a, out), (q, qd) = point(b, into)
        let reach = max(30, hypot(p.x - q.x, p.y - q.y) * 0.4)
        let c1 = CGPoint(x: p.x + pd.dx * reach, y: p.y + pd.dy * reach), c2 = CGPoint(x: q.x + qd.dx * reach, y: q.y + qd.dy * reach)
        let ink = color(e.color) ?? style.faint
        ink.setStroke()
        ink.setFill()
        let path = UIBezierPath()
        path.lineWidth = max(2, 1 / scale)
        path.move(to: p)
        path.addCurve(to: q, controlPoint1: c1, controlPoint2: c2)
        path.stroke()
        func arrow(_ at: CGPoint, _ d: CGVector) {
            let t = UIBezierPath()
            t.move(to: at)
            t.addLine(to: CGPoint(x: at.x + d.dx * 12 - d.dy * 6, y: at.y + d.dy * 12 + d.dx * 6))
            t.addLine(to: CGPoint(x: at.x + d.dx * 12 + d.dy * 6, y: at.y + d.dy * 12 - d.dx * 6))
            t.close()
            t.fill()
        }
        if e.endsWithArrow { arrow(q, qd) }
        if e.startsWithArrow { arrow(p, pd) }
        guard !e.label.isEmpty else { return }
        let label = NSAttributedString(string: e.label, attributes: [.font: style.font(size: style.bodySize - 1, weight: .regular), .foregroundColor: style.dim]), size = label.size()
        let m = CGPoint(x: (p.x + 3 * c1.x + 3 * c2.x + q.x) / 8, y: (p.y + 3 * c1.y + 3 * c2.y + q.y) / 8)
        style.host.setFill()
        UIBezierPath(roundedRect: CGRect(x: m.x - size.width / 2 - 5, y: m.y - size.height / 2 - 2, width: size.width + 10, height: size.height + 4), cornerRadius: Corner.mark).fill()
        label.draw(at: CGPoint(x: m.x - size.width / 2, y: m.y - size.height / 2))
    }
}
#endif
