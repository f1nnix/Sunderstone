#if os(macOS)
// Konijn ▸ Settings… (⌘,): General, Appearance, Editor, Daily Notes,
// Agents, Keyboard (docs/spec-app.md §4.4), all the core's settings.
//
// A toolbar of panes, as in Apple's own apps: the window takes the selected
// pane's name as its title, every pane has the same width, and the window's
// height follows the pane's preferredContentSize (which SwiftUI keeps in step
// with the content), animated.

public import AppKit

@MainActor
final class SettingsWindowController: NSWindowController {
    init(store: AppStore) {
        let tabs = SettingsTabViewController()
        tabs.tabStyle = .toolbar
        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        super.init(window: window)
        for page in SettingsPages.all(store) {
            // The tab view controller hands the selected pane's title to the window.
            page.controller.title = page.title
            let item = NSTabViewItem(viewController: page.controller)
            item.label = page.title
            item.image = NSImage(systemSymbolName: page.symbol, accessibilityDescription: page.title)
            tabs.addTabViewItem(item)
        }
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        window?.makeFirstResponder(nil)
    }
}

/// Fits the window to the selected pane, animated and keeping its top edge
/// where it is, as Apple's settings windows do; and opens each pane with
/// nothing focused (AppKit would put its first text field in focus, the text
/// selected).
@MainActor
final class SettingsTabViewController: NSTabViewController {
    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        fitWindow()
        view.window?.makeFirstResponder(nil)
    }

    /// The pane's content changed (a row came or went).
    override func preferredContentSizeDidChange(for viewController: NSViewController) {
        guard viewController == tabViewItems[safe: selectedTabViewItemIndex]?.viewController else { return }
        fitWindow()
    }

    /// Animated unless the window is not on screen yet (and AppKit leaves the
    /// animation out when Reduce Motion is on).
    func fitWindow() {
        guard let window = view.window,
              let size = tabViewItems[safe: selectedTabViewItemIndex]?.viewController?.preferredContentSize,
              size.width > 0, size.height > 0 else { return }
        let content = NSSize(width: size.width.rounded(.up), height: size.height.rounded(.up))
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        guard frame.size != window.frame.size else { return }
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        // Growing past the bottom of the screen: move up just enough.
        if let visible = window.screen?.visibleFrame, frame.minY < visible.minY {
            frame.origin.y = min(visible.minY, visible.maxY - frame.height)
        }
        window.setFrame(frame, display: true, animate: window.isVisible)
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
#endif
