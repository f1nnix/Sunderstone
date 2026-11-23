#if os(macOS)
// AppKit's toolbar badges. `NSItemBadge.indicator` is a static `var` in the
// SDK's Swift overlay, which strict concurrency rejects; read here, where
// AppKit is imported @preconcurrency (it is a constant badge).

@preconcurrency import AppKit

@MainActor
enum ItemBadges {
    /// A dot without text: something is under way.
    static var indicator: NSItemBadge { NSItemBadge.indicator }
}
#endif
