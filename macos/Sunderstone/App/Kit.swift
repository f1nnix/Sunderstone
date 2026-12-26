// Small pieces every pane is made of.

import SunderstoneBlockEditor
import SunderstoneBlocks
import SwiftUI
import UIKit

extension UIFont {
    static let row = UIFont.systemFont(ofSize: Kit.phone ? 17 : 13)
    static let rowBold = UIFont.systemFont(ofSize: Kit.phone ? 17 : 13, weight: .semibold)
    static let rowSmall = UIFont.systemFont(ofSize: Kit.phone ? 15 : 12)
    static let caption = UIFont.systemFont(ofSize: Kit.phone ? 13 : 11, weight: .medium)
}

@MainActor enum Kit {
    nonisolated static let phone = MainActor.assumeIsolated { UIDevice.current.userInterfaceIdiom == .phone }
    static let mac = UIDevice.current.userInterfaceIdiom == .mac
    /// Buttons 26 high start here in a pane's bar: with the card's margin
    /// their middle is that of the window's own buttons.
    static let barTop: CGFloat = 5
    /// The height of a pane's bar on a Mac.
    static let bar: CGFloat = 38
    /// An icon's button, in a bar or a strip.
    static let button = phone ? CGSize(width: 44, height: 36) : CGSize(width: 28, height: 26)
    /// Icons: in a bar, in a row, and the small ones, arrows and crosses.
    nonisolated static let barIcon: CGFloat = phone ? 17 : 13, rowIcon: CGFloat = phone ? 17 : 12.5, smallIcon: CGFloat = phone ? 12 : 9

    static func symbol(_ name: String, _ size: CGFloat = barIcon, _ weight: UIImage.SymbolWeight = .regular) -> UIImage? {
        UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: weight))
    }

    static func label(_ font: UIFont, _ color: UIColor, _ text: String = "") -> UILabel {
        let l = UILabel()
        l.font = font
        l.textColor = color
        l.text = text
        return l
    }

    /// Changes places with the editor's own quick spring.
    static func move(_ body: @escaping () -> Void, done: (() -> Void)? = nil) { Motion.move(body) { _ in done?() } }

    static func fade(_ seconds: Double = Motion.fade, _ body: @escaping () -> Void, done: (() -> Void)? = nil) { Motion.fade(seconds, body) { _ in done?() } }

    /// The same for a label's text and colour.
    static func fade(_ seconds: Double = Motion.fade, _ label: UILabel, _ body: @escaping () -> Void) {
        guard Motion.enabled, label.window != nil else { return body() }
        UIView.transition(with: label, duration: seconds, options: [.transitionCrossDissolve, .beginFromCurrentState, .allowUserInteraction], animations: body)
    }

    /// And for what SwiftUI draws.
    static func fading(_ seconds: Double = Motion.fade) -> Animation? { Motion.enabled ? .easeOut(duration: seconds) : nil }
}

/// A strip between a pane's bar and its text. It comes and goes with a fade
/// in its own place, and the text makes room for it.
class Strip: UIView {
    /// One that is going away is still seen for a moment, and isn't there any more.
    private(set) var isShown = false
    private var isNew = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        alpha = 0
    }

    required init?(coder: NSCoder) { fatalError() }

    override func point(inside p: CGPoint, with event: UIEvent?) -> Bool { isShown && super.point(inside: p, with: event) }

    func come() {
        guard !isShown else { return }
        isShown = true
        // Called back while it was going: on from there.
        if isHidden {
            isHidden = false
            isNew = true
        }
        Kit.fade(Motion.appear) { self.alpha = 1 }
    }

    func go() {
        guard isShown else { return }
        isShown = false
        Kit.fade { self.alpha = 0 } done: { if !self.isShown { self.isHidden = true } }
    }

    /// One that has just come isn't seen flying to its place.
    func place(_ f: CGRect) {
        guard isNew else { return frame = f }
        isNew = false
        UIView.performWithoutAnimation {
            frame = f
            layoutIfNeeded()
        }
    }
}

/// A button with an icon, lit under the pointer.
final class IconButton: UIControl {
    private let image = UIImageView()
    var action: () -> Void = {}
    var menu: (() -> UIMenu)? { didSet { isContextMenuInteractionEnabled = menu != nil; showsMenuAsPrimaryAction = menu != nil } }
    var shade = UIColor.clear
    var isOn = false { didSet { if isOn != oldValue { lit() } } }
    private var over = false { didSet { if over != oldValue { lit() } } }
    override var isHighlighted: Bool { didSet { if isHighlighted != oldValue { lit() } } }
    override var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            Kit.fade { self.image.alpha = self.isEnabled ? 1 : 0.35 }
            lit()
        }
    }

    init(_ icon: String, _ name: String, _ size: CGFloat = Kit.barIcon, action: @escaping () -> Void = {}) {
        self.action = action
        super.init(frame: CGRect(origin: .zero, size: Kit.button))
        image.image = Kit.symbol(icon, size)
        image.contentMode = .center
        addSubview(image)
        layer.round(Corner.control)
        accessibilityLabel = name
        accessibilityTraits = .button
        isAccessibilityElement = true
        toolTip = name
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover)))
        addAction(UIAction { [weak self] _ in self?.action() }, for: .touchUpInside)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ icon: String, _ size: CGFloat = Kit.barIcon) { image.image = Kit.symbol(icon, size) }

    func colors(_ s: EditorStyle) {
        image.tintColor = s.dim
        shade = s.row
        lit()
    }

    private func lit() {
        let color = (over && isEnabled) || isOn || isHighlighted ? shade : .clear
        Kit.fade(Motion.shade) { self.backgroundColor = color }
    }
    @objc private func hover(_ g: UIHoverGestureRecognizer) { over = g.state == .began || g.state == .changed }
    override func layoutSubviews() { image.frame = bounds }
    override func contextMenuInteraction(_ i: UIContextMenuInteraction, configurationForMenuAtLocation p: CGPoint) -> UIContextMenuConfiguration? {
        guard let menu else { return nil }
        return UIContextMenuConfiguration(actionProvider: { _ in menu() })
    }
}

/// A row of a pane: a rounded shade under the picked one and, fainter,
/// under the pointer. Its name can be changed in place.
class RowCell: UITableViewCell, UITextFieldDelegate {
    let back = UIView()
    let title = Kit.label(.row, .label)
    private var field: UITextField?
    private var rename: ((String?) -> Void)?
    var style = Store.shared.style
    var inset: CGFloat { Kit.phone ? 0 : 6 }
    var isPicked = false { didSet { if isPicked != oldValue { shade() } } }
    /// Under the picked one.
    var lit: UIColor { style.row }
    private var over = false { didSet { if over != oldValue { shade() } } }
    /// Something is being dragged over it.
    var isTarget = false { didSet { shade() } }
    var isRenaming: Bool { rename != nil }

    override init(style: CellStyle, reuseIdentifier: String?) {
        super.init(style: .default, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        backgroundConfiguration = .clear()
        back.layer.round(Kit.phone ? 0 : Corner.control)
        contentView.addSubview(back)
        contentView.addSubview(title)
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover)))
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func hover(_ g: UIHoverGestureRecognizer) { over = g.state == .began || g.state == .changed }

    override func prepareForReuse() {
        super.prepareForReuse()
        over = false
        isTarget = false
        finish(nil)
    }

    private func shade() {
        let color = isTarget ? style.selection : isPicked ? lit : over ? style.over : .clear
        Kit.fade(Motion.shade) { self.back.backgroundColor = color }
    }

    func recolor() {
        style = Store.shared.style
        shade()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        back.frame = contentView.bounds.insetBy(dx: inset, dy: 0)
        field?.frame = title.frame.insetBy(dx: -4, dy: -2)
    }

    // MARK: Renaming

    func startRenaming(_ name: String, done: @escaping (String?) -> Void) {
        let f = UITextField(frame: title.frame.insetBy(dx: -4, dy: -2))
        f.font = title.font
        f.text = name
        f.textColor = style.text
        f.backgroundColor = style.host
        f.layer.round(Corner.mark)
        f.layer.borderWidth = 1
        f.layer.borderColor = style.accent.resolvedColor(with: traitCollection).cgColor
        f.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 3, height: 1))
        f.leftViewMode = .always
        f.focusEffect = nil
        f.delegate = self
        f.returnKeyType = .done
        contentView.addSubview(f)
        field = f
        rename = done
        title.isHidden = true
        f.becomeFirstResponder()
        f.selectAll(nil)
    }

    private func finish(_ name: String?) {
        guard let done = rename else { return }
        rename = nil
        title.isHidden = false
        field?.removeFromSuperview()
        field = nil
        done(name)
    }

    func textFieldShouldReturn(_ f: UITextField) -> Bool {
        finish(f.text)
        return true
    }

    func textFieldDidEndEditing(_ f: UITextField) { finish(f.text) }

    override var keyCommands: [UIKeyCommand]? {
        guard isRenaming else { return nil }
        let k = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(cancelName))
        k.wantsPriorityOverSystemBehavior = true
        return [k]
    }

    @objc private func cancelName() { finish(nil) }
}

/// A table the arrows walk through.
final class RowTable: UITableView {
    var step: (Int) -> Void = { _ in }
    var enter: () -> Void = {}
    var delete: () -> Void = {}
    var side: (Int) -> Void = { _ in }
    override var canBecomeFirstResponder: Bool { true }

    init() {
        super.init(frame: .zero, style: .plain)
        separatorStyle = .none
        backgroundColor = .clear
        focusEffect = nil
        allowsFocus = false
        contentInsetAdjustmentBehavior = Kit.phone ? .automatic : .never
        sectionHeaderTopPadding = 0
        estimatedRowHeight = 0
        estimatedSectionHeaderHeight = 0
        estimatedSectionFooterHeight = 0
        keyboardDismissMode = .onDrag
    }

    required init?(coder: NSCoder) { fatalError() }

    override var keyCommands: [UIKeyCommand]? {
        func k(_ input: String, _ a: Selector) -> UIKeyCommand {
            let c = UIKeyCommand(input: input, modifierFlags: [], action: a)
            c.wantsPriorityOverSystemBehavior = true
            return c
        }
        return [
            k(UIKeyCommand.inputUpArrow, #selector(up)), k(UIKeyCommand.inputDownArrow, #selector(down)), k("\r", #selector(ret)),
            k(UIKeyCommand.inputLeftArrow, #selector(left)), k(UIKeyCommand.inputRightArrow, #selector(right)), k(UIKeyCommand.inputDelete, #selector(del)),
        ]
    }

    @objc private func up() { step(-1) }
    @objc private func down() { step(1) }
    @objc private func ret() { enter() }
    @objc private func left() { side(-1) }
    @objc private func right() { side(1) }
    @objc private func del() { delete() }
}

/// A line between panes; dragged, it changes their widths.
final class Splitter: UIView {
    private let line = UIView()
    var drag: (CGFloat) -> Void = { _ in }
    var end: () -> Void = {}
    private var from: CGFloat = 0
    var width: () -> CGFloat = { 0 }

    init(visible: Bool) {
        super.init(frame: .zero)
        line.isHidden = !visible
        addSubview(line)
        addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(pan)))
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover)))
    }

    required init?(coder: NSCoder) { fatalError() }

    func colors(_ s: EditorStyle) { line.backgroundColor = s.line }
    override func layoutSubviews() { line.frame = CGRect(x: (bounds.width / 2).rounded(.down), y: 0, width: 1, height: bounds.height) }
    /// The height of the bars is for dragging the window.
    override func point(inside p: CGPoint, with event: UIEvent?) -> Bool { p.y >= Kit.bar && super.point(inside: p, with: event) }

    @objc private func pan(_ g: UIPanGestureRecognizer) {
        if g.state == .began { from = width() }
        drag(from + g.translation(in: superview).x)
        if g.state == .ended || g.state == .cancelled { end() }
    }

    @objc private func hover(_ g: UIHoverGestureRecognizer) {
        #if targetEnvironment(macCatalyst)
            let name = g.state == .began || g.state == .changed ? "resizeLeftRightCursor" : "arrowCursor"
            guard let kind = NSClassFromString("NSCursor") as? NSObject.Type, let c = kind.perform(NSSelectorFromString(name))?.takeUnretainedValue() as? NSObject else { return }
            c.perform(NSSelectorFromString("set"))
        #endif
    }
}

/// Dates as Notes shows them: a time today, a weekday this week, a date.
@MainActor enum Dates {
    private static let calendar = Calendar.current

    static func short(_ ms: Int64?) -> String {
        guard let ms else { return "" }
        let d = Date(timeIntervalSince1970: Double(ms) / 1000)
        if calendar.isDateInToday(d) { return Language.dates("Hm").string(from: d) }
        if calendar.isDateInYesterday(d) { return tr("Вчера") }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: d), to: Date()).day ?? 99
        if days >= 0, days < 7 { return Language.dates("EEEE").string(from: d).capitalized }
        return calendar.isDate(d, equalTo: Date(), toGranularity: .year) ? Language.dates("dMMM").string(from: d) : Language.dates("dMMyy").string(from: d)
    }
}
