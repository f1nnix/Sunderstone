// A file inside a note: a strip with its name and buttons, and under it
// what is in the file. The same view fills the pane when the file is open
// by itself.

#if canImport(UIKit)
public import SunderstoneBlocks
public import UIKit

/// What is under the strip.
@MainActor protocol FileBody: UIView {
    /// On the screen, and the note stands still: whatever takes time to
    /// make is made now.
    func wake()
    /// Off the screen.
    func sleep()
    func pause()
    func colors(_ s: EditorStyle)
    /// The same file with other words in its link.
    func take(_ ref: FileReference)
    /// Of the strip, before its own buttons.
    var controls: [UIView] { get }
    func menu() -> [UIMenuElement]
    /// It goes on when it's off the screen: sound.
    var isBusy: Bool { get }
    func focus() -> Bool
    /// Asks for words to look for; false: it can't.
    func find() -> Bool
}

extension FileBody {
    func wake() {}
    func sleep() {}
    func pause() {}
    func take(_ ref: FileReference) {}
    var controls: [UIView] { [] }
    func menu() -> [UIMenuElement] { [] }
    var isBusy: Bool { false }
    func focus() -> Bool { false }
    func find() -> Bool { false }
}

public final class FileBlockView: UIView {
    public private(set) var ref: FileReference
    public let facts: FileFacts
    /// The file is the whole pane, and not a block of a note.
    let isFull: Bool
    private(set) var style: EditorStyle
    private let strip = UIView()
    private let icon = UIImageView()
    private let name = UILabel()
    private let line = UIView()
    private let expand = FileButton("arrow.up.left.and.arrow.down.right", tr("Открыть"))
    private let share = FileButton("square.and.arrow.up", tr("Поделиться…"))
    private let more = FileButton("ellipsis", tr("Ещё"))
    let body: any FileBody
    private let grip = Grip()

    /// The user drags the lower edge: the height now, and whether it's the last one.
    var onHeight: (CGFloat, _ ended: Bool) -> Void = { _, _ in }
    /// Another page or height for the link in the note; nil takes it away.
    var onOption: ((_ key: String, _ value: Int?) -> Void)? { didSet { grip.isHidden = onOption == nil } }

    public init(_ ref: FileReference, _ facts: FileFacts, _ style: EditorStyle, _ images: ImageStore, full: Bool = false, key: String? = nil) {
        self.ref = ref
        self.facts = facts
        self.style = style
        isFull = full
        let key = key ?? facts.url.path(percentEncoded: false)
        body = switch facts.kind {
        case .pdf: PdfBody(ref, facts, style, full: full, key: key)
        case .video: VideoBody(ref, facts, style)
        case .audio: AudioBody(ref, facts, style)
        case .table: SheetBody(facts, style)
        case .text(let language): TextBody(facts, language, style)
        case .canvas: CanvasBody(facts, style, images)
        case .image: PictureBody(facts)
        case .base: BaseBody(ref, facts, style)
        case .note, .web, .other: CardBody(facts, style)
        }
        super.init(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        clipsToBounds = true
        layer.cornerCurve = .continuous
        name.lineBreakMode = .byTruncatingMiddle
        // On a phone its name is in the bar over it.
        name.text = full && UIDevice.current.userInterfaceIdiom == .phone ? facts.about : ref.name
        body.clipsToBounds = true
        addSubview(body)
        if hasStrip {
            addSubview(strip)
            icon.contentMode = .center
            for v in [icon, name, line, expand, share, more] + body.controls { strip.addSubview(v) }
            expand.isHidden = full
        }
        if !full, facts.kind.isShown, facts.kind != .audio {
            addSubview(grip)
            grip.onDrag = { [weak self] by, ended in
                guard let self else { return }
                if grip.from == nil { grip.from = bounds.height }
                let h = min(max(grip.from! + by, FileLook.least), FileLook.most).rounded()
                if ended { grip.from = nil }
                onHeight(h, ended)
            }
        }
        expand.addAction(UIAction { [weak self] _ in if let self { FileHost.open(facts.url) } }, for: .touchUpInside)
        share.addAction(UIAction { [weak self] _ in if let self { FileHost.share([facts.url], from: share) } }, for: .touchUpInside)
        more.menu = { [weak self] in self?.menu() ?? [] }
        isAccessibilityElement = false
        accessibilityIdentifier = ref.name
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (v: FileBlockView, _) in v.colors(v.style) }
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovering(_:))))
        colors(style)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// A card has its buttons on itself.
    private var hasStrip: Bool { facts.kind.isShown }

    /// The same file, with other words in its link.
    func take(_ new: FileReference) {
        ref = new
        body.take(new)
    }

    public func colors(_ s: EditorStyle) {
        style = s
        backgroundColor = facts.kind.isShown ? s.host : s.fill
        layer.cornerRadius = isFull ? 0 : Corner.block
        layer.borderWidth = isFull ? 0 : 1
        strip.backgroundColor = isFull ? .clear : s.fill
        line.backgroundColor = s.line
        name.font = s.font(size: s.bodySize - 1.5, weight: .medium)
        name.textColor = s.text
        icon.tintColor = s.dim
        icon.image = UIImage(systemName: Self.icon(facts.kind), withConfiguration: UIImage.SymbolConfiguration(pointSize: FileButton.icon))
        for case let b as FileButton in strip.subviews { b.colors(s) }
        grip.color = s.faint
        body.colors(s)
        paintEdge()
    }

    static func icon(_ kind: FileKind) -> String {
        switch kind {
        case .pdf: "doc.richtext"
        case .video: "film"
        case .audio: "waveform"
        case .table, .base: "tablecells"
        case .text(let language): language.isEmpty ? "doc.plaintext" : "curlybraces"
        case .canvas: "rectangle.3.group"
        case .image: "photo"
        case .note: "doc.text"
        case .web: "link"
        case .other: "doc"
        }
    }

    /// The block is picked: its fill is under the file, so the edge says it.
    var isPicked = false {
        didSet { if isPicked != oldValue { Motion.fade(Motion.shade) { self.paintEdge() } } }
    }

    private func paintEdge() {
        layer.borderColor = (isPicked ? style.accent : style.line).resolvedColor(with: traitCollection).cgColor
        if !isFull { layer.borderWidth = isPicked ? 1.5 : 1 }
        grip.isLit = isPicked || isHovered
    }

    private var isHovered = false
    @objc private func hovering(_ g: UIHoverGestureRecognizer) {
        let on = g.state == .began || g.state == .changed
        guard on != isHovered else { return }
        isHovered = on
        grip.isLit = isPicked || on
    }

    // MARK: Layout

    public override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width, h = hasStrip ? style.strip : 0
        body.frame = CGRect(x: 0, y: h, width: w, height: max(0, bounds.height - h))
        grip.frame = CGRect(x: (w - 80) / 2, y: bounds.height - 12, width: 80, height: 12)
        guard hasStrip else { return }
        strip.frame = CGRect(x: 0, y: 0, width: w, height: h)
        line.frame = CGRect(x: 0, y: h - 1, width: w, height: 1)
        // The widest icon is as wide as two letters.
        let lead = FileButton.icon * 2 - 2
        icon.frame = CGRect(x: 8, y: 0, width: lead, height: h)
        var x = w - 6
        for v in [more, share, expand] where !v.isHidden {
            x -= FileButton.step
            v.frame = FileButton.place(x, h)
        }
        x -= 4
        for v in body.controls.reversed() where !v.isHidden {
            let size = v.sizeThatFits(CGSize(width: 120, height: h)), isNumber = (v as? FileButton)?.text != nil, isIcon = v is FileButton && !isNumber
            let room = isIcon ? FileButton.step : size.width
            // The name is worth more than the arrows.
            v.alpha = x - room > 130 || isNumber ? 1 : 0
            guard v.alpha > 0 else { continue }
            x -= room
            v.frame = isIcon ? FileButton.place(x, h) : CGRect(x: x, y: (h - size.height) / 2, width: size.width, height: size.height).integral
        }
        name.frame = CGRect(x: lead + 12, y: 0, width: max(0, x - lead - 18), height: h)
    }

    /// The strip says something else now: another page.
    func stripChanged() { setNeedsLayout() }

    /// Whether a touch there is the file's, and not the block's.
    func takes(_ p: CGPoint) -> Bool {
        if grip.superview != nil, grip.frame.contains(p) { return true }
        guard hasStrip else { return (body as? CardBody)?.takes(convert(p, to: body)) ?? false }
        if p.y >= style.strip { return true }
        return strip.subviews.contains { ($0 is UIControl) && !$0.isHidden && $0.alpha > 0 && $0.frame.insetBy(dx: 0, dy: -4).contains(p) }
    }

    // MARK: The menu

    public func menu() -> [UIMenuElement] {
        let own = body.menu()
        return own + [UIMenu(options: .displayInline, children: common)] + (heightMenu.map { [$0] } ?? [])
    }

    private var common: [UIMenuElement] {
        let url = facts.url
        var list: [UIMenuElement] = []
        if !isFull { list.append(UIAction(title: tr("Открыть"), image: UIImage(systemName: "arrow.up.left.and.arrow.down.right")) { _ in FileHost.open(url) }) }
        if let elsewhere = FileHost.openElsewhere { list.append(UIAction(title: tr("Открыть в другой программе"), image: UIImage(systemName: "arrow.up.forward.square")) { _ in elsewhere(url) }) }
        list.append(UIAction(title: tr("Поделиться…"), image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in if let self { FileHost.share([url], from: more.window == nil ? self : more) } })
        list.append(Self.reveal(url))
        return list
    }

    static func reveal(_ url: URL) -> UIAction {
        UIAction(title: UIDevice.current.userInterfaceIdiom == .mac ? tr("Показать в Finder") : tr("Показать в «Файлах»"), image: UIImage(systemName: "folder")) { _ in FileHost.reveal(url) }
    }

    private var heightMenu: UIMenuElement? {
        guard let onOption, ref.shownHeight != nil, facts.kind.isShown, facts.kind != .audio else { return nil }
        return UIAction(title: tr("Обычная высота"), image: UIImage(systemName: "arrow.up.and.down")) { _ in onOption("height", nil) }
    }

    @discardableResult public func focus() -> Bool { body.focus() }
    @discardableResult public func find() -> Bool { body.find() }
    public func wake() { body.wake() }
    public func sleep() { body.sleep() }
    var isBusy: Bool { body.isBusy }
    /// The reader itself is there, and not its picture (for tests).
    public var isAwake: Bool { (body as? PdfBody)?.isAwake ?? true }
    public var isPlaying: Bool { body.isBusy }
    /// The page of a PDF that is read, from 1 (for tests).
    public var page: Int? { (body as? PdfBody)?.page }
}

/// A button of the strip. Not a UIButton: a block has up to six of them,
/// and is made while the note scrolls.
final class FileButton: UIControl {
    private static let phone = UIDevice.current.userInterfaceIdiom == .phone
    /// From one to the next. On a phone they stand closer than in a bar, for
    /// the name and the arrows of the pages to have room, and take a touch
    /// over the whole height of the strip.
    static let step: CGFloat = 30
    static let size = phone ? CGSize(width: 30, height: 36) : CGSize(width: 28, height: 26)
    static let icon: CGFloat = phone ? 17 : 13
    private static var symbols: [String: UIImage] = [:]
    private let picture = CALayer()
    private var icon = ""
    private var label: UILabel?
    private var shade = UIColor.clear
    private var over = false { didSet { lit() } }
    override var isHighlighted: Bool { didSet { lit() } }
    override var isEnabled: Bool { didSet { if isEnabled != oldValue { paint() } } }
    /// Shown on a click, instead of doing anything.
    var menu: (() -> [UIMenuElement])? { didSet { (isContextMenuInteractionEnabled, showsMenuAsPrimaryAction) = (menu != nil, menu != nil) } }

    /// In the middle of the room it has from `x` on.
    static func place(_ x: CGFloat, _ height: CGFloat) -> CGRect { CGRect(x: x + (step - size.width) / 2, y: ((height - size.height) / 2).rounded(), width: size.width, height: size.height) }

    init(_ icon: String, _ title: String) {
        super.init(frame: .zero)
        layer.round(Corner.control)
        layer.addSublayer(picture)
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = title
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover)))
        set(icon)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ icon: String) {
        self.icon = icon
        paint()
    }

    /// Words in place of the picture.
    var text: String? {
        get { label?.text }
        set {
            if label == nil {
                let l = UILabel()
                l.font = digits
                l.textAlignment = .center
                addSubview(l)
                label = l
                picture.isHidden = true
            }
            label?.text = newValue
            accessibilityValue = newValue
            paint()
        }
    }

    private var digits = EditorStyle.plain.digits

    override func sizeThatFits(_ s: CGSize) -> CGSize { label.map { CGSize(width: ceil($0.intrinsicContentSize.width) + 12, height: max(24, ceil($0.font.lineHeight) + 8)) } ?? Self.size }

    func colors(_ s: EditorStyle) {
        tintColor = s.dim
        shade = s.row
        digits = s.digits
        label?.font = digits
        lit()
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        paint()
    }

    private func paint() {
        let color = (tintColor ?? .label).resolvedColor(with: traitCollection)
        label?.textColor = color
        guard label == nil, !icon.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let scale = traitCollection.displayScale, key = "\(icon) \(scale) \(color.cgColor.components ?? [])"
        let image: UIImage
        if let known = Self.symbols[key] {
            image = known
        } else {
            guard let s = UIImage(systemName: icon, withConfiguration: UIImage.SymbolConfiguration(pointSize: Self.icon))?.withTintColor(color, renderingMode: .alwaysOriginal) else { return }
            image = UIGraphicsImageRenderer(size: s.size).image { _ in s.draw(at: .zero) }
            if Self.symbols.count > 300 { Self.symbols.removeAll() }
            Self.symbols[key] = image
        }
        picture.contents = image.cgImage
        picture.bounds.size = image.size
        picture.opacity = isEnabled ? 1 : 0.35
        place()
    }

    private func place() { picture.frame = CGRect(x: ((bounds.width - picture.bounds.width) / 2).rounded(), y: ((bounds.height - picture.bounds.height) / 2).rounded(), width: picture.bounds.width, height: picture.bounds.height) }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        place()
        CATransaction.commit()
        label?.frame = bounds
    }

    private func lit() {
        let color = isEnabled && (over || isHighlighted) ? shade : .clear
        guard color != backgroundColor else { return }
        Motion.fade(Motion.shade) { self.backgroundColor = color }
    }

    @objc private func hover(_ g: UIHoverGestureRecognizer) {
        over = g.state == .began || g.state == .changed
        if toolTip == nil { toolTip = accessibilityLabel }
    }

    override func contextMenuInteraction(_ i: UIContextMenuInteraction, configurationForMenuAtLocation p: CGPoint) -> UIContextMenuConfiguration? {
        guard let menu else { return nil }
        return UIContextMenuConfiguration(actionProvider: { _ in UIMenu(children: menu()) })
    }
}

/// The lower edge: dragged, it changes the height.
private final class Grip: UIView {
    var onDrag: (CGFloat, Bool) -> Void = { _, _ in }
    var from: CGFloat?
    private let bar = UIView()
    var color = UIColor.clear { didSet { bar.backgroundColor = color } }
    var isLit = false { didSet { if isLit != oldValue { Motion.fade { self.bar.alpha = self.isLit ? 1 : 0 } } } }

    init() {
        super.init(frame: .zero)
        bar.alpha = 0
        bar.layer.cornerRadius = 2
        addSubview(bar)
        addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(pan(_:))))
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityLabel = tr("Высота")
    }

    required init?(coder: NSCoder) { fatalError() }

    // By the screen reader's own gesture.
    override func accessibilityIncrement() { step(60) }
    override func accessibilityDecrement() { step(-60) }
    private func step(_ by: CGFloat) { onDrag(by, true) }

    override func layoutSubviews() { bar.frame = CGRect(x: (bounds.width - 36) / 2, y: bounds.height - 7, width: 36, height: 4) }

    @objc private func pan(_ g: UIPanGestureRecognizer) {
        // Measured in the window: the edge itself moves under the finger.
        switch g.state {
        case .began, .changed: onDrag(g.translation(in: window).y, false)
        case .ended, .cancelled, .failed: onDrag(g.translation(in: window).y, true)
        default: break
        }
    }
}
#endif
