#if os(macOS)
// The system's text styles (the macOS type ramp), with a weight where the
// design calls for one — so chrome text follows the system, not constants.

public import AppKit

extension NSFont {
    /// The text style's font, optionally at another weight
    /// (Large Title 26, Title 2 17, Body 13, Callout 12, Subheadline 11…).
    public static func style(_ style: NSFont.TextStyle, weight: NSFont.Weight? = nil) -> NSFont {
        let base = NSFont.preferredFont(forTextStyle: style)
        guard let weight else { return base }
        return .systemFont(ofSize: base.pointSize, weight: weight)
    }
}
#endif
