#if os(macOS)
// Animations that respect the accessibility display options
// (docs/design-crest.md §3.9): under Reduce Motion nothing moves or
// scales — callers drop the movement and keep at most a short cross-fade.

public import AppKit
public import KonijnDesign

@MainActor
public enum Animate {
    public static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    public static var reduceTransparency: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }
    public static var increaseContrast: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }

    /// Run `changes` (through `animator()` proxies or implicit layer
    /// animation) over `duration`, then `completion`.
    public static func run(_ duration: TimeInterval, curve: CAMediaTimingFunctionName = .easeInEaseOut,
                           _ changes: () -> Void, completion: (@MainActor () -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: curve)
            ctx.allowsImplicitAnimation = true
            changes()
        }, completionHandler: {
            MainActor.assumeIsolated { completion?() }
        })
    }

    /// The "snappy" curve for things that appear (quick start, soft end).
    public static let appear = CAMediaTimingFunctionName.easeOut
}
#endif
