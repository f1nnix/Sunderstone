// The small panels over the text: the `/` menu, the format bar, the handle.

#if canImport(UIKit)
import SunderstoneBlocks
import UIKit

class Panel: UIView {
    /// It's there for the user. One that is going away is still seen for a
    /// moment, but takes no keys and no clicks.
    private(set) var isShown = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        layer.float()
    }

    required init?(coder: NSCoder) { fatalError() }

    private var line = UIColor.separator

    func colors(_ s: EditorStyle) {
        backgroundColor = s.floating
        line = s.line
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (v: Panel, _) in v.recolor() }
        recolor()
    }

    private func recolor() { layer.borderColor = line.resolvedColor(with: traitCollection).cgColor }

    override func point(inside p: CGPoint, with event: UIEvent?) -> Bool { isShown && super.point(inside: p, with: event) }

    /// Grows out of the text a little; the next key cuts it short.
    func appear() {
        guard !isShown else { return }
        isShown = true
        superview?.bringSubviewToFront(self)
        // Called back while it was going: on from there.
        guard isHidden else { return Motion.fade(Motion.appear) { self.alpha = 1 } }
        isHidden = false
        alpha = 0
        if !Motion.still { transform = CGAffineTransform(scaleX: 0.96, y: 0.96) }
        Motion.come {
            self.alpha = 1
            self.transform = .identity
        }
    }

    func disappear() {
        guard isShown else { return }
        isShown = false
        Motion.fade { self.alpha = 0 } done: { _ in if !self.isShown { self.isHidden = true } }
    }

    /// How much of it is seen now (for tests).
    var seen: CGFloat { isHidden ? 0 : CGFloat((layer.presentation() ?? layer).opacity) }

    /// And how strong the shade of each of its buttons is.
    var lit: [CGFloat] { buttons.map { ($0.layer.presentation() ?? $0.layer).backgroundColor?.alpha ?? 0 } }
    fileprivate var buttons: [UIButton] = []

    /// At once: the note under it is another.
    func vanish() {
        isShown = false
        layer.removeAllAnimations()
        transform = .identity
        isHidden = true
    }
}

final class MenuPanel: Panel {
    struct Item {
        var title: String
        var icon: String
        var words: [String] = []
        var run: () -> Void
    }
    private var items: [Item] = []
    private let list = UIScrollView()
    private(set) var picked = 0
    private var style = EditorStyle.plain
    private var start = 0
    /// Where a panel was closed with Esc.
    var dismissed: Int?
    var isOpen: Bool { isShown }
    var titles: [String] { items.map(\.title) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        list.contentInsetAdjustmentBehavior = .never
        addSubview(list)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func colors(_ s: EditorStyle) {
        style = s
        super.colors(s)
    }

    func open(_ items: [Item], under caret: CGRect, in view: UIScrollView, start: Int) {
        let same = isOpen && items.map(\.title) == titles && self.start == start
        let row = max(28, style.scaled(28)), width = min(style.scaled(250), view.bounds.width - 12)
        self.items = items
        self.start = start
        if !same {
            picked = 0
            buttons.forEach { $0.removeFromSuperview() }
            let font = UIFont.systemFont(ofSize: max(11, style.scaled(13)))
            buttons = items.enumerated().map { n, item in
                var c = UIButton.Configuration.plain()
                c.title = item.title
                if style.scale != 1 { c.titleLineBreakMode = .byTruncatingTail }
                c.image = Self.icon(item.icon, style.scale)
                c.imagePadding = 9
                c.baseForegroundColor = style.text
                let icon = style.dim
                c.imageColorTransformer = .init { _ in icon }
                c.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10)
                c.titleTextAttributesTransformer = .init { var a = $0; a.font = font; return a }
                let b = UIButton(configuration: c, primaryAction: UIAction { [weak self] _ in
                    self?.picked = n
                    self?.pick()
                })
                b.preferredBehavioralStyle = .pad
                b.contentHorizontalAlignment = .leading
                b.frame = CGRect(x: 5, y: 5 + CGFloat(n) * row, width: width - 10, height: row)
                b.isPointerInteractionEnabled = true
                b.cornerConfiguration = .uniformCorners(radius: .fixed(Corner.item))
                b.backgroundColor = n == 0 ? style.picked : .clear
                list.addSubview(b)
                return b
            }
            list.contentOffset = .zero
        }
        let full = CGFloat(items.count) * row + 10, height = min(full, 290)
        let below = view.bounds.maxY - view.adjustedContentInset.bottom - caret.maxY
        let y = below > height + 12 ? caret.maxY + 6 : caret.minY - height - 6
        let x = min(caret.minX - 8, view.bounds.maxX - width - 10)
        transform = .identity
        frame = CGRect(x: max(6, x), y: y, width: width, height: height)
        list.frame = bounds
        list.contentSize = CGSize(width: width, height: full)
        appear()
    }

    /// Icons of one width, so that the titles stand in a column.
    private static func icon(_ name: String, _ scale: CGFloat) -> UIImage? {
        guard let symbol = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5 * scale)) else { return nil }
        let size = CGSize(width: 20 * scale, height: 18 * scale)
        return UIGraphicsImageRenderer(size: size).image { _ in
            symbol.draw(at: CGPoint(x: (size.width - symbol.size.width) / 2, y: (size.height - symbol.size.height) / 2))
        }.withRenderingMode(.alwaysTemplate)
    }

    private func mark() {
        Motion.fade(Motion.shade) { for (n, b) in self.buttons.enumerated() { b.backgroundColor = n == self.picked ? self.style.picked : .clear } }
        if buttons.indices.contains(picked) { list.scrollRectToVisible(buttons[picked].frame.insetBy(dx: 0, dy: -5), animated: false) }
    }

    func move(_ by: Int) {
        guard !items.isEmpty else { return }
        picked = (picked + by + items.count) % items.count
        mark()
    }

    func pick() {
        guard items.indices.contains(picked) else { return close() }
        let item = items[picked]
        disappear()
        item.run()
    }

    func close() {
        if isOpen { dismissed = start }
        disappear()
    }
}

final class FormatBar: Panel {
    weak var editor: BlockEditorView?
    private let marks: [(Marks?, String, Command)] = [
        (.bold, "bold", .bold), (.italic, "italic", .italic), (.strike, "strikethrough", .strike), (.highlight, "highlighter", .highlight),
        (.code, "chevron.left.forwardslash.chevron.right", .code), (nil, "link", .link),
    ]
    private var active: [Bool] = []
    private var style = EditorStyle.plain

    override init(frame: CGRect) {
        super.init(frame: frame)
        for (n, m) in marks.enumerated() {
            var c = UIButton.Configuration.plain()
            c.image = UIImage(systemName: m.1, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13))
            c.contentInsets = .zero
            let b = UIButton(configuration: c, primaryAction: UIAction { [weak self] _ in self?.editor?.perform(m.2) })
            // The Mac's own look of a button knows no colours.
            b.preferredBehavioralStyle = .pad
            b.frame = CGRect(x: 4 + CGFloat(n) * 32, y: 4, width: 30, height: 26)
            b.cornerConfiguration = .uniformCorners(radius: .fixed(Corner.item))
            addSubview(b)
            buttons.append(b)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func colors(_ s: EditorStyle) {
        style = s
        active = []
        super.colors(s)
    }

    func show(over rect: CGRect, in view: UIScrollView, marks on: Marks) {
        let now = marks.map { $0.0.map(on.contains) ?? false }, old = active
        active = now
        for (n, b) in buttons.enumerated() where old.isEmpty || old[n] != now[n] {
            let ink = now[n] ? style.accent : style.text, shade = now[n] ? style.picked : .clear
            guard isShown else {
                b.configuration?.imageColorTransformer = .init { _ in ink }
                UIView.performWithoutAnimation { b.backgroundColor = shade }
                continue
            }
            Motion.fade(Motion.shade) { b.backgroundColor = shade }
            // An icon's colour doesn't fade by itself.
            UIView.transition(with: b, duration: Motion.enabled ? Motion.shade : 0, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                b.configuration?.imageColorTransformer = .init { _ in ink }
                b.layoutIfNeeded()
            }
        }
        let size = CGSize(width: 4 + CGFloat(marks.count) * 32 + 2, height: 34)
        var y = rect.minY - size.height - 6
        if y < view.contentOffset.y + view.adjustedContentInset.top { y = rect.maxY + 6 }
        transform = .identity
        frame = CGRect(x: max(6, min(rect.minX, view.bounds.maxX - size.width - 6)), y: y, width: size.width, height: size.height)
        appear()
    }

    func hide() { disappear() }
}

/// `⋮⋮` on the left of the block under the pointer, `…` on its right.
final class BlockHandle: UIView {
    weak var editor: BlockEditorView?
    private let grip = UIButton(type: .custom)
    private let more = UIButton(type: .custom)
    private let badge = UILabel()
    private var shown = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        alpha = 0
        let symbol = UIImage.SymbolConfiguration(pointSize: 13, weight: .light)
        grip.setImage(Self.dots, for: .normal)
        more.setImage(UIImage(systemName: "ellipsis.circle", withConfiguration: symbol), for: .normal)
        more.showsMenuAsPrimaryAction = true
        more.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in done(self?.editor?.blockMenu().children ?? []) }])
        grip.addAction(UIAction { [weak self] _ in
            guard let e = self?.editor, let id = e.hovered else { return }
            e.go(to: .blocks(anchor: id, head: id), reveal: false)
        }, for: .touchUpInside)
        badge.font = .systemFont(ofSize: 11, weight: .medium)
        badge.textAlignment = .center
        badge.isHidden = true
        for v in [grip, more, badge] as [UIView] { addSubview(v) }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// `⋮⋮`: there is no such system symbol.
    private static let dots = UIGraphicsImageRenderer(size: CGSize(width: 7, height: 12)).image { c in
        for x in 0..<2 { for y in 0..<3 { c.cgContext.fillEllipse(in: CGRect(x: CGFloat(x) * 4.5, y: CGFloat(y) * 4.5, width: 2.5, height: 2.5)) } }
    }.withRenderingMode(.alwaysTemplate)

    func colors(_ s: EditorStyle) {
        grip.tintColor = s.faint
        more.tintColor = s.faint
        badge.textColor = s.accent
    }

    /// `arrow`: the block has one, and the dots stand on the left of it.
    func show(beside f: CGRect, line: CGFloat, count: Int, arrow: Bool) {
        let lead = 24 + (arrow ? FoldMark.width : 0)
        UIView.performWithoutAnimation {
            frame = CGRect(x: f.minX - lead, y: f.minY, width: f.width + 28 + lead, height: min(f.height, line + 2))
            grip.frame = CGRect(x: 0, y: 0, width: 22, height: bounds.height)
            more.frame = CGRect(x: bounds.width - 26, y: 0, width: 26, height: bounds.height)
            badge.frame = CGRect(x: -20, y: 0, width: 24, height: bounds.height)
            badge.text = "\(count)"
            badge.isHidden = count < 2
        }
        fade(1)
    }

    func hide() { fade(0) }

    private func fade(_ to: CGFloat) {
        guard shown != (to > 0) else { return }
        shown = to > 0
        Motion.fade(shown ? Motion.appear : Motion.fade) { self.alpha = to }
    }

    func isUnder(_ p: CGPoint) -> Bool { shown && grip.frame.insetBy(dx: -4, dy: 0).contains(convert(p, from: superview)) }

    func isOver(_ p: CGPoint) -> Bool { shown && point(inside: convert(p, from: superview), with: nil) }

    /// Only the buttons take clicks; between them is the block.
    override func point(inside p: CGPoint, with event: UIEvent?) -> Bool { shown && (grip.frame.contains(p) || more.frame.contains(p)) }
}
#endif
