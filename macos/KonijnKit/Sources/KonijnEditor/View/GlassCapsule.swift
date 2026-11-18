#if os(macOS)
// One component for transient messages (notices) and the note's banner
// (docs/design-crest.md §3.7): a glass capsule with an optional symbol,
// the text and at most a few buttons. At least 36 pt tall and fully
// rounded; it rises 8 pt and fades in, and fades out (only fades under
// Reduce Motion).

public import AppKit
import KonijnDesign

@MainActor
public final class GlassCapsule: NSGlassEffectView {
    public static let minHeight: CGFloat = 36
    private var handlers: [() -> Void] = []

    /// `centered`: a one-line notice, its text centred; `maxTextWidth`
    /// wraps the text there.
    public init(message: String, symbol: String? = nil, tint: NSColor? = nil, actions: [(String, () -> Void)] = [],
                centered: Bool = false, maxTextWidth: CGFloat? = nil) {
        super.init(frame: .zero)
        cornerRadius = Self.minHeight / 2
        var views: [NSView] = []
        if let symbol, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            let icon = NSImageView(image: image)
            icon.symbolConfiguration = .init(textStyle: .callout, scale: .large)
            icon.contentTintColor = tint ?? .secondaryLabelColor
            icon.setContentHuggingPriority(.required, for: .horizontal)
            views.append(icon)
        }
        let label = NSTextField(wrappingLabelWithString: message)
        label.font = .style(.callout, weight: .semibold)
        label.alignment = centered ? .center : .natural
        if let maxTextWidth {
            label.preferredMaxLayoutWidth = maxTextWidth
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
        } else {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        views.append(label)
        for (i, (title, action)) in actions.enumerated() {
            let b = NSButton(title: title, target: self, action: #selector(pressed(_:)))
            b.tag = i
            b.bezelStyle = .push
            b.controlSize = .regular
            b.setContentHuggingPriority(.required, for: .horizontal)
            handlers.append(action)
            views.append(b)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = Spacing.s
        if views.count > 1, views.first is NSImageView { stack.setCustomSpacing(Spacing.s + 2, after: views[0]) }
        stack.setCustomSpacing(Spacing.l, after: label)
        stack.edgeInsets = NSEdgeInsets(top: Spacing.s, left: 14, bottom: Spacing.s, right: actions.isEmpty ? 14 : Spacing.s)
        let content = NSView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.minHeight),
        ])
        setFittingContent(content)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .vertical)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(message)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    public override func layout() {
        super.layout()
        // A capsule while it is one line; a rounded rectangle when the text wraps.
        let r = min(bounds.height / 2, Self.minHeight / 2 + 4)
        if cornerRadius != r { cornerRadius = r }
    }

    @objc func pressed(_ sender: NSButton) {
        handlers[sender.tag]()
    }

    /// Fade in, rising 8 pt (fade only under Reduce Motion).
    public func appear() {
        wantsLayer = true
        guard let layer else { return }
        let reduce = Animate.reduceMotion
        CATransaction.begin()
        CATransaction.setAnimationDuration(reduce ? Motion.reducedFade : Motion.feedback)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        layer.add(fade, forKey: "appear.fade")
        if !reduce {
            let rise = CABasicAnimation(keyPath: "transform.translation.y")
            rise.fromValue = -Motion.appearRise
            rise.toValue = 0
            layer.add(rise, forKey: "appear.rise")
        }
        CATransaction.commit()
    }

    /// Fade out, then `completion` (which usually removes the capsule).
    public func disappear(completion: @escaping @MainActor () -> Void) {
        Animate.run(Animate.reduceMotion ? Motion.reducedFade : Motion.dismissal, curve: .easeIn, {
            animator().alphaValue = 0
        }, completion: completion)
    }
}
#endif
