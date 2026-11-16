// Safire ▸ Settings… (⌘,): General, Appearance, Editor, Tasks, Keyboard,
// Plugins (docs/spec-app.md §4.4).

public import AppKit

@MainActor
final class SettingsWindowController: NSWindowController {
    init() {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        let window = NSWindow(contentViewController: tabs)
        window.title = "Settings"
        window.styleMask = [.titled, .closable]
        super.init(window: window)
        for page in SettingsPages.all() {
            let item = NSTabViewItem(viewController: page.controller)
            item.label = page.title
            item.image = NSImage(systemSymbolName: page.symbol, accessibilityDescription: page.title)
            tabs.addTabViewItem(item)
        }
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("not used") }
}
