#if os(macOS)
public import AppKit
import KonijnRust
import KonijnIntents

/// Starts the app: the delegate starts the Rust core and its shell.
public enum KonijnApp {
    @MainActor public static func run() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        KonijnIntents.host = AppIntentHost()
        KonijnIntents.note("launch: main")
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

/// Command-line arguments (for scripted runs and development):
/// `Konijn [VAULT] [--open NOTE] [--size WxH] [--light|--dark] [--script CMDS|@FILE]`.
public struct LaunchArguments: Sendable {
    /// A vault folder to open instead of the settings' one.
    var vault: String?
    /// A note path, relative to the vault or absolute.
    var open: String?
    var size: NSSize?
    /// "light" or "dark", over the settings' theme.
    var appearance: String?
    var script: String?

    init(_ args: [String] = CommandLine.arguments) {
        var it = args.dropFirst().makeIterator()
        while let a = it.next() {
            switch a {
            case "--open": open = it.next()
            case "--script": script = it.next()
            case "--size":
                if let s = it.next() {
                    let p = s.split(separator: "x").compactMap { Double($0) }
                    if p.count == 2 { size = NSSize(width: p[0], height: p[1]) }
                }
            case "--dark": appearance = "dark"
            case "--light": appearance = "light"
            default:
                if !a.hasPrefix("-") {
                    vault = URL(filePath: a).standardizedFileURL.path(percentEncoded: false)
                    while let v = vault, v.count > 1, v.hasSuffix("/") { vault = String(v.dropLast()) }
                }
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, AppActions {
    var store: AppStore!
    let keys = KeyMonitor()
    var settingsWindow: SettingsWindowController?
    let args = LaunchArguments()
    /// Quitting: the core is saving; `Host.quit` says it is done.
    private var terminating = false
    private var coreDone = false
    private var finished = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
        // Tabs come from the core (File ▸ New Tab); the system's own window
        // tabbing stays on for the tab bar and its menu items.
        NSWindow.allowsAutomaticWindowTabbing = true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        store = AppStore.start(args)
        keys.install()
        NSApp.activate()
        KonijnIntents.note("launch: core \(coreVersion()) started")
        if let script = args.script { ScriptRunner.run(script, store: store) }
    }

    /// The core decides: closing the last window quits through it.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidBecomeActive(_ notification: Notification) {
        store?.send(.activated)
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // MARK: - Quitting

    /// Quit, ⌘Q, logging out: the editors hand their text over, the core
    /// writes what is pending and says so (`Host.quit`); then the runtime
    /// stops, off the main thread, and the app ends.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store else { return .terminateNow }
        if finished { return .terminateNow }
        if !terminating {
            terminating = true
            // An agent's question on screen goes: nothing more is asked
            // (its agent is told no once the app is gone).
            store.approvals.quitting()
            store.flushEditors()
            store.send(.quitting)
            // However long the saves take, the app ends (the runtime's own
            // shutdown waits ~20 s for them).
            DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in
                MainActor.assumeIsolated { self?.finish() }
            }
        }
        if coreDone { finish() }
        return .terminateLater
    }

    /// `Host.quit`: the core saved everything (Quit, or the last window closed).
    func coreSaidQuit() {
        coreDone = true
        if terminating {
            finish()
        } else {
            Self.terminateSoon()
        }
    }

    /// `NSApp.terminate` from the run loop, not from a main-queue block (a
    /// Task, a snapshot): while it waits for the core (`.terminateLater`),
    /// the main queue must drain, and it can't inside one of its blocks.
    static func terminateSoon() {
        // AppKit doesn't end the app while a sheet is up: an agent's
        // question on screen goes first.
        AppStore.shared?.approvals.quitting()
        RunLoop.main.perform(inModes: [.default, .modalPanel]) {
            MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
    }

    private func finish() {
        guard !finished, let store else { return }
        finished = true
        store.shutdown {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }

    // MARK: - URLs

    @objc func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let s = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue else { return }
        NSApp.activate()
        store?.activeWindow?.window?.makeKeyAndOrderFront(nil)
        store?.flushEditors()
        store?.send(.openUrl(url: s))
    }

    // MARK: - Actions

    /// A core command's menu item.
    @objc func runCoreCommand(_ sender: Any?) {
        guard let id = (sender as? NSMenuItem)?.representedObject as? String else { return }
        store?.run(id)
    }

    @objc func showSettings(_ sender: Any?) {
        if settingsWindow == nil { settingsWindow = SettingsWindowController(store: store) }
        settingsWindow?.showWindow(nil)
        settingsWindow?.window?.makeKeyAndOrderFront(nil)
    }

    @objc func showKonijnHelp(_ sender: Any?) {
        if let url = Bundle.main.url(forResource: "README", withExtension: "md") {
            NSWorkspace.shared.open(url)
        }
    }

    /// File ▸ Open Folder…: a folder to use as the vault.
    @objc func openFolder(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open Vault"
        let open: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.store.flushEditors()
            self?.store.send(.openVault(path: url.path(percentEncoded: false), note: nil))
        }
        if let window = store?.activeWindow?.window {
            panel.beginSheetModal(for: window) { r in MainActor.assumeIsolated { open(r) } }
        } else {
            open(panel.runModal())
        }
    }

    /// Core commands: the title, checkmark and state the core gives them.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.action == #selector(runCoreCommand(_:)), let id = item.representedObject as? String else { return true }
        guard let c = store?.commandsByID[id] else { return false }
        if item.title != c.title { item.title = c.title }
        item.state = c.checked ? .on : .off
        return c.enabled
    }
}
#endif
