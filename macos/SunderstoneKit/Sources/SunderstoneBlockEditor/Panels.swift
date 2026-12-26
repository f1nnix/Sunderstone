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
        layer.cornerRadius = 9
        layer.cornerCurve = .continuous
        layer.shadowOpacity = 0.22
        layer.shadowRadius = 14
        layer.shadowOffset = CGSize(width: 0, height: 5)
        layer.borderWidth = 0.5
    }

    required init?(coder: NSCoder) { fatalError() }

    private var line = UIColor.separator

    func colors(_ s: EditorStyle) {
        backgroundColor = s.panel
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
    private var buttons: [UIButton] = []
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
        self.items = items
        self.start = start
        if !same {
            picked = 0
            buttons.forEach { $0.removeFromSuperview() }
            buttons = items.enumerated().map { n, item in
                var c = UIButton.Configuration.plain()
                c.title = item.title
                c.image = Self.icon(item.icon)
                c.imagePadding = 9
                c.baseForegroundColor = style.text
                let icon = style.dim
                c.imageColorTransformer = .init { _ in icon }
                c.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10)
                c.titleTextAttributesTransformer = .init { var a = $0; a.font = .systemFont(ofSize: 13); return a }
                c.background.cornerRadius = 6
                let b = UIButton(configuration: c, primaryAction: UIAction { [weak self] _ in
                    self?.picked = n
                    self?.pick()
                })
                b.preferredBehavioralStyle = .pad
                b.contentHorizontalAlignment = .leading
                b.frame = CGRect(x: 5, y: 5 + CGFloat(n) * 28, width: 240, height: 28)
                b.isPointerInteractionEnabled = true
                list.addSubview(b)
                return b
            }
            mark()
        }
        let full = CGFloat(items.count) * 28 + 10, height = min(full, 290)
        let below = view.bounds.maxY - view.adjustedContentInset.bottom - caret.maxY
        let y = below > height + 12 ? caret.maxY + 6 : caret.minY - height - 6
        let x = min(caret.minX - 8, view.bounds.maxX - 260)
        transform = .identity
        frame = CGRect(x: max(6, x), y: y, width: 250, height: height)
        list.frame = bounds
        list.contentSize = CGSize(width: 250, height: full)
        appear()
    }

    /// Icons of one width, so that the titles stand in a column.
    private static func icon(_ name: String) -> UIImage? {
        guard let symbol = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: 12)) else { return nil }
        let size = CGSize(width: 20, height: 18)
        return UIGraphicsImageRenderer(size: size).image { _ in
            symbol.draw(at: CGPoint(x: (size.width - symbol.size.width) / 2, y: (size.height - symbol.size.height) / 2))
        }.withRenderingMode(.alwaysTemplate)
    }

    private func mark() {
        for (n, b) in buttons.enumerated() { b.configuration?.background.backgroundColor = n == picked ? style.picked : .clear }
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
    private var buttons: [UIButton] = []
    private var style = EditorStyle.plain

    override init(frame: CGRect) {
        super.init(frame: frame)
        for (n, m) in marks.enumerated() {
            var c = UIButton.Configuration.plain()
            c.image = UIImage(systemName: m.1, withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium))
            c.contentInsets = .zero
            c.background.cornerRadius = 6
            let b = UIButton(configuration: c, primaryAction: UIAction { [weak self] _ in self?.editor?.perform(m.2) })
            // The Mac's own look of a button knows no colours.
            b.preferredBehavioralStyle = .pad
            b.frame = CGRect(x: 4 + CGFloat(n) * 32, y: 4, width: 30, height: 26)
            addSubview(b)
            buttons.append(b)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func colors(_ s: EditorStyle) {
        style = s
        super.colors(s)
    }

    func show(over rect: CGRect, in view: UIScrollView, marks on: Marks) {
        for (b, m) in zip(buttons, marks) {
            let active = m.0.map(on.contains) ?? false
            let color = active ? style.accent : style.text
            b.configuration?.imageColorTransformer = .init { _ in color }
            b.configuration?.background.backgroundColor = active ? style.picked : .clear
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
        badge.font = .systemFont(ofSize: 10, weight: .semibold)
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
            badge.frame = CGRect(x: -16, y: 0, width: 16, height: bounds.height)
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
