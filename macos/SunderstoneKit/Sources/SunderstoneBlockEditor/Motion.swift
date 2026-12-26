// How things move (docs/tz-v1.md, section 7): at once, but not in one jump.
// Everything is where it belongs the moment a key is pressed; what the eye
// sees catches up within a tenth of a second or two, and the next key never
// waits for it. The times are Craft's, measured frame by frame.

#if canImport(UIKit)
public import UIKit

@MainActor public enum Motion {
    /// The user's choice. The movements are short and small, so they are
    /// there with the system's Reduce Motion too (as in Craft), unless the
    /// user wants the editor to follow it.
    public enum Mode: String, CaseIterable, Sendable { case always, system, never }
    public static var mode = Mode.always
    public static var enabled: Bool { mode != .never }
    static var still: Bool { mode == .never || (mode == .system && UIAccessibility.isReduceMotionEnabled) }

    /// What goes to a new place, blocks and panels: a spring that doesn't bounce.
    static let settle = 0.21
    /// The caret and the selection.
    static let glide = 0.13
    static let typing = 0.08
    /// A shade under the pointer and under what is picked.
    public static let shade = 0.08
    /// A colour, one text for another, what goes away.
    public static let fade = 0.1
    /// What floats, or stands over the text, comes.
    public static let appear = 0.12
    /// A message goes; the whole window is another.
    public static let leave = 0.2

    /// Fast at first, then slowing: half of the way is behind in a frame or two.
    static let out = CAMediaTimingFunction(controlPoints: 0.16, 0.9, 0.3, 1)

    public static func move(_ body: @escaping () -> Void, done: ((Bool) -> Void)? = nil) {
        guard !still else {
            body()
            done?(true)
            return
        }
        UIView.animate(springDuration: settle, bounce: 0, initialSpringVelocity: 0, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: body, completion: done)
    }

    public static func fade(_ duration: Double = fade, _ body: @escaping () -> Void, done: ((Bool) -> Void)? = nil) {
        UIView.animate(withDuration: enabled ? duration : 0, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut], animations: body, completion: done)
    }

    /// Something that wasn't there comes: from what it has just been given,
    /// and not from how it was last seen.
    static func come(_ body: @escaping () -> Void) {
        UIView.animate(withDuration: enabled ? appear : 0, delay: 0, options: [.allowUserInteraction, .curveEaseOut], animations: body)
    }

    enum Curve { case glide, typing, settle }

    /// `view` is put at `to` at once and seen going there. Motions add up,
    /// so that a key held down gives one even movement.
    static func glide(_ view: UIView, to: CGRect, _ curve: Curve = .glide) {
        let from = view.frame
        guard from != to else { return }
        UIView.performWithoutAnimation { view.frame = to }
        guard !still else { return }
        let l = view.layer
        l.add(added("position", CGPoint(x: from.midX - to.midX, y: from.midY - to.midY), CGPoint.zero, curve), forKey: nil)
        if from.size != to.size {
            l.add(added("bounds.size", CGSize(width: from.width - to.width, height: from.height - to.height), CGSize.zero, curve), forKey: nil)
        }
    }

    static func added(_ path: String, _ from: Any, _ to: Any, _ curve: Curve) -> CAAnimation {
        let a: CABasicAnimation
        if curve == .settle {
            let s = CASpringAnimation(perceptualDuration: settle, bounce: 0)
            s.keyPath = path
            s.duration = s.settlingDuration
            a = s
        } else {
            a = CABasicAnimation(keyPath: path)
            a.duration = curve == .typing ? typing : glide
            a.timingFunction = out
        }
        a.fromValue = from
        a.toValue = to
        a.isAdditive = true
        a.isRemovedOnCompletion = true
        // The screen's full rate, where it has more than 60 frames.
        a.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        return a
    }
}

/// The caret. The system's own jumps, so the editor draws this one.
final class CaretView: UIView {
    static let width: CGFloat = 2

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.cornerRadius = Self.width / 2
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(at rect: CGRect, _ curve: Motion.Curve) {
        if isHidden {
            layer.removeAllAnimations()
            UIView.performWithoutAnimation {
                frame = rect
                isHidden = false
            }
            blink()
        } else if frame != rect {
            Motion.glide(self, to: rect, curve)
            blink()
        }
    }

    func hide() {
        guard !isHidden else { return }
        isHidden = true
        layer.removeAllAnimations()
    }

    /// Lit for half a second after every move, then in and out with fades.
    private func blink() {
        let a = CAKeyframeAnimation(keyPath: "opacity")
        a.values = [1, 1, 0, 0, 1]
        a.keyTimes = [0, 0.535, 0.65, 0.883, 1]
        a.duration = 1
        a.repeatCount = .infinity
        a.isRemovedOnCompletion = false
        layer.add(a, forKey: "blink")
    }
}

/// Stands in for the system's caret and draws nothing.
final class NoCursor: UIView, UITextCursorView {
    var isBlinking = false
    func resetBlinkAnimation() {}
}
#endif
