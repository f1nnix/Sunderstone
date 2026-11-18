// Konijn's design tokens (docs/design-crest.md §3.9): one spacing scale,
// corner radii, opacities and motion durations shared by the macOS and
// iOS interfaces. CoreGraphics and Foundation only, so both use it.
// Behaviour-bound constants (the Rust app's sidebar and editor metrics)
// stay where they are: they are parity, not style.

public import CoreGraphics
public import Foundation

/// The spacing scale, in points.
public enum Spacing {
    public static let xxs: CGFloat = 2
    public static let xs: CGFloat = 4
    public static let s: CGFloat = 8
    public static let m: CGFloat = 12
    public static let l: CGFloat = 16
    public static let xl: CGFloat = 20
    public static let xxl: CGFloat = 24
    public static let section: CGFloat = 32
    public static let screen: CGFloat = 40
}

/// Corner radii, in points. Nested shapes use `concentric(_:inset:)`.
public enum RadiusToken {
    /// Code blocks, callouts, small chips.
    public static let compact: CGFloat = 8
    /// Controls and the fallback for cards without a window corner.
    public static let control: CGFloat = 12
    public static let card: CGFloat = 16
    /// Floating panels (Quick Open, the palette).
    public static let panel: CGFloat = 24

    /// The radius of a shape inset `inset` inside one of radius `outer`,
    /// so the gap between them is the same all along the corner.
    public static func concentric(_ outer: CGFloat, inset: CGFloat) -> CGFloat {
        max(outer - inset, 0)
    }

    /// A selection inside a panel (Crest's rule): concentric with the
    /// panel, but never more than half the row's height.
    public static func selection(panel: CGFloat, inset: CGFloat, rowHeight: CGFloat) -> CGFloat {
        min(concentric(panel, inset: inset), rowHeight / 2)
    }
}

public enum OpacityToken {
    public static let hover: Double = 0.08
    public static let selection: Double = 0.13
    public static let border: Double = 0.12
    public static let shadow: Double = 0.11
    /// The card under a floating panel.
    public static let scrim: Double = 0.18
}

/// Animation durations, in seconds. Under Reduce Motion, movement is
/// dropped and only a `reducedFade` cross-fade (or nothing) remains.
public enum Motion {
    public static let surface: TimeInterval = 0.12
    public static let hover: TimeInterval = 0.14
    public static let dismissal: TimeInterval = 0.18
    public static let disclosure: TimeInterval = 0.20
    public static let feedback: TimeInterval = 0.22
    public static let collection: TimeInterval = 0.22
    public static let floatingPane: TimeInterval = 0.24
    public static let chrome: TimeInterval = 0.28
    public static let styleChange: TimeInterval = 0.35
    public static let reducedFade: TimeInterval = 0.20
    /// A panel grows into place from this scale.
    public static let appearScale: CGFloat = 0.97
    /// A notice rises this far as it appears.
    public static let appearRise: CGFloat = 8
}

/// The note card in the window (docs/design-crest.md §3.1).
public enum CardMetrics {
    /// The backdrop around the card: from the window's edges and the sidebar.
    public static let margin: CGFloat = 8
    /// The window's corner radius where AppKit can't tell (macOS 26); the
    /// card's radius is concentric with it.
    public static let fallbackWindowRadius: CGFloat = 16
    /// The title strip's height: a compact toolbar's, with the traffic
    /// lights on its middle line. The note's bar fills it, the card and the
    /// sidebar's first row start under it.
    public static let titleStrip: CGFloat = 40
}
