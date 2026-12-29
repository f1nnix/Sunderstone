// What stands in place of a locked note's text: the finger, or a field for
// the password or the recovery code.

import SunderstoneBlockEditor
import SunderstoneBlocks
import SunderstoneRust
import UIKit

final class LockedView: UIView, UITextFieldDelegate {
    enum Face: Equatable {
        case finger(Locks.Reader), password, code
        /// Nothing here opens it; says why.
        case shut(String)
    }

    /// The finger was asked for; the field was sent.
    var onFinger: () -> Void = {}
    var onText: (String) -> Void = { _ in }
    /// Another way than the finger.
    var onCode: () -> Void = {}

    private(set) var face = Face.password
    private let button = UIControl()
    private let icon = UIImageView()
    private let title = Kit.label(.row, .label)
    private let message = Kit.label(.rowSmall, .label)
    private let password = Field(tr("Пароль"))
    private let code = Field(tr("Код восстановления"))
    private let wait = UIActivityIndicatorView(style: .medium)
    private lazy var go = IconButton("arrow.right", tr("Отпереть")) { [weak self] in self?.send() }
    private lazy var other = UIButton(type: .system, primaryAction: UIAction(title: tr("Ввести код")) { [weak self] _ in self?.onCode() })
    private var style = Store.shared.style
    private(set) var isBusy = false
    /// The finger didn't do: the code is offered under it.
    var offersCode = false { didSet { if offersCode != oldValue { dress() } } }
    private var over = false { didSet { if over != oldValue { shade() } } }

    init() {
        super.init(frame: .zero)
        icon.contentMode = .center
        title.textAlignment = .center
        message.textAlignment = .center
        message.numberOfLines = 0
        button.layer.round(Corner.palette)
        button.isAccessibilityElement = true
        button.accessibilityTraits = .button
        button.accessibilityLabel = tr("Отпереть")
        button.addAction(UIAction { [weak self] _ in if self?.isBusy == false { self?.onFinger() } }, for: .touchUpInside)
        button.addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover)))
        for v in [icon, title] as [UIView] {
            v.isUserInteractionEnabled = false
            button.addSubview(v)
        }
        for f in [password, code] {
            f.delegate = self
            f.returnKeyType = .go
            f.isSecureTextEntry = f === password
            f.enablesReturnKeyAutomatically = true
            f.onEscape = { [weak f] in f?.resignFirstResponder() }
        }
        // The system offers its own passwords only for sites.
        password.textContentType = .init(rawValue: "")
        code.autocapitalizationType = .allCharacters
        other.preferredBehavioralStyle = .pad
        for v in [button, password, code, go, wait, message, other] as [UIView] { addSubview(v) }
        colors(style)
        dress()
    }

    required init?(coder: NSCoder) { fatalError() }

    func colors(_ s: EditorStyle) {
        style = s
        for f in [password, code] { f.colors(s) }
        go.colors(s)
        wait.color = s.dim
        other.tintColor = s.dim
        other.titleLabel?.font = .rowSmall
        dress()
    }

    // MARK: State

    func show(_ f: Face) {
        guard f != face else { return }
        let had = field?.isFirstResponder == true
        face = f
        say(nil)
        offersCode = false
        Kit.redraw(self) { self.dress() }
        if had { field?.becomeFirstResponder() }
    }

    func work(_ on: Bool) {
        guard on != isBusy else { return }
        isBusy = on
        dress()
    }

    /// Why it's still closed. With `shake` the field says no by itself.
    func say(_ text: String?, shake: Bool = false) {
        if message.text ?? "" != text ?? "" {
            Kit.fade(Motion.fade, message) { self.message.text = text }
            if let text { UIAccessibility.post(notification: .announcement, argument: text) }
            setNeedsLayout()
        }
        guard shake, Motion.enabled else { return }
        let a = CAKeyframeAnimation(keyPath: "transform.translation.x")
        a.values = [0, -7, 6, -4, 2, 0]
        a.duration = 0.28
        a.isAdditive = true
        for v in [field, go, field == nil ? button : nil].compactMap(\.self) as [UIView] { v.layer.add(a, forKey: "no") }
    }

    var said: String { message.text ?? "" }

    /// The keyboard for the way this note is opened.
    func focus() {
        field?.becomeFirstResponder()
        field?.selectAll(nil)
    }

    func empty() { for f in [password, code] { f.text = "" } }

    var field: Field? {
        switch face {
        case .password: password
        case .code: code
        default: nil
        }
    }

    private func dress() {
        var symbol = "lock", isFinger = false
        if case .finger(let r) = face { (symbol, isFinger) = (r.icon, true) }
        icon.image = Kit.symbol(symbol, Kit.sized(isFinger ? 46 : 26), .light)
        icon.tintColor = isFinger ? style.accent : style.dim
        title.text = isFinger ? tr("Отпереть") : ""
        title.textColor = style.text
        message.textColor = style.dim
        if case .shut(let s) = face { message.text = s }
        button.isEnabled = isFinger
        button.isAccessibilityElement = isFinger
        password.isHidden = face != .password
        code.isHidden = face != .code
        go.isHidden = field == nil || isBusy
        other.isHidden = !isFinger || !offersCode
        field?.isEnabled = !isBusy
        isBusy ? wait.startAnimating() : wait.stopAnimating()
        Kit.fade(Motion.shade) { self.icon.alpha = self.isBusy ? 0.4 : 1 }
        shade()
        setNeedsLayout()
    }

    private func shade() {
        let color = button.isEnabled && over && !isBusy ? style.over : .clear
        Kit.fade(Motion.shade) { self.button.backgroundColor = color }
    }

    @objc private func hover(_ g: UIHoverGestureRecognizer) { over = g.state == .began || g.state == .changed }

    private func send() {
        guard !isBusy, let t = field?.text, !t.isEmpty else { return }
        onText(t)
    }

    func textFieldShouldReturn(_ f: UITextField) -> Bool {
        send()
        return false
    }

    // MARK: Layout

    private var high: CGFloat { max(Kit.phone ? 44 : 30, Kit.sized(30)) }
    private var plate: CGSize { field == nil && !isShut ? CGSize(width: Kit.sized(132), height: Kit.sized(112)) : CGSize(width: Kit.sized(60), height: Kit.sized(44)) }
    private var isShut: Bool { if case .shut = face { true } else { false } }

    private func tall(_ width: CGFloat) -> (message: CGFloat, all: CGFloat) {
        let m = message.text?.isEmpty == false ? message.sizeThatFits(CGSize(width: min(width - 24, 360), height: 400)).height.rounded(.up) : 0
        // The message has its place from the start: nothing jumps when it comes.
        return (m, plate.height + (field == nil ? 0 : 10 + high) + 10 + max(m, Kit.sized(34)) + (other.isHidden ? 0 : high))
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize { CGSize(width: size.width, height: tall(size.width).all + 40) }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = bounds, (m, all) = tall(b.width), middle = b.midX, p = plate
        // A little over the middle, where the eye is.
        var y = max(20, ((b.height - all) * 0.4).rounded())
        button.frame = CGRect(x: (middle - p.width / 2).rounded(), y: y, width: p.width, height: p.height)
        let words = title.text?.isEmpty == false ? Kit.sized(22) : 0
        icon.frame = CGRect(x: 0, y: words > 0 ? 10 : 0, width: p.width, height: p.height - words - (words > 0 ? 18 : 0))
        title.frame = CGRect(x: 4, y: p.height - words - 8, width: p.width - 8, height: words)
        y += p.height
        if let f = field {
            let w = min(b.width - 24, f === code ? 420 : 260)
            f.frame = CGRect(x: (middle - w / 2).rounded(), y: y + 10, width: w, height: high)
            f.rightView = f.rightView ?? UIView(frame: CGRect(x: 0, y: 0, width: Kit.button.width + 4, height: 1))
            f.rightViewMode = .always
            go.frame = CGRect(x: f.frame.maxX - Kit.button.width - 2, y: f.frame.midY - Kit.button.height / 2, width: Kit.button.width, height: Kit.button.height)
            wait.center = go.center
            y += 10 + high
        } else {
            wait.center = CGPoint(x: middle, y: button.frame.minY + icon.frame.midY)
        }
        let w = min(b.width - 24, 360)
        message.frame = CGRect(x: middle - w / 2, y: y + 10, width: w, height: m)
        if !other.isHidden {
            let s = other.intrinsicContentSize
            other.frame = CGRect(x: middle - s.width / 2 - 8, y: y + 10 + max(m, Kit.sized(34)), width: s.width + 16, height: high)
        }
    }
}
