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
/// `Konijn [VAULT] [--open NOTE] [--size WxH] [--light|--dark] [--script CMDS|@FILE] [--background-launch]`
/// (a value may also come as `--open=NOTE`).
///
/// Anything else is left alone: an argument `-Name value` is a user
/// default for this run (Foundation's argument domain: Xcode passes
/// `-NSDocumentRevisionsDebugMode YES`, and `-AppleLanguages (en)` is
/// another), skipped with its value; `-psn_…` (a process serial number, from
/// old launchers) and unknown `--flags` are skipped alone. A bare argument
/// (not starting with `-`) is the vault, the last one if there are several.
public struct LaunchArguments: Sendable {
    /// A vault folder to open instead of the settings' one.
    var vault: String?
    /// A note path, relative to the vault or absolute.
    var open: String?
    var size: NSSize?
    /// "light" or "dark", over the settings' theme.
    var appearance: String?
    var script: String?
    /// Start as macOS starts Konijn for a Shortcuts action in the
    /// background: no window until one is needed (BackgroundLaunch.swift).
    var backgroundLaunch = false
    /// Any argument was given (a launch from a shell or Xcode, not by macOS).
    var any = false

    init(_ args: [String] = CommandLine.arguments) {
        any = args.count > 1
        var rest = args.dropFirst()[...]
        while let a = rest.popFirst() {
            // `--name=value`, or the value in the next argument.
            var name = a, inline: String?
            if a.hasPrefix("--"), let eq = a.firstIndex(of: "=") {
                name = String(a[..<eq])
                inline = String(a[a.index(after: eq)...])
            }
            func value() -> String? { inline ?? rest.popFirst() }
            switch name {
            case "--open": open = value()
            case "--script": script = value()
            case "--size": size = value().flatMap(Self.size)
            case "--background-launch": backgroundLaunch = true
            case "--dark": appearance = "dark"
            case "--light": appearance = "light"
            case _ where a.hasPrefix("--") || a.hasPrefix("-psn_") || a == "-":
                break
            case _ where a.hasPrefix("-"):
                // A user default for this run: its value goes with it.
                _ = rest.popFirst()
            default:
                var path = URL(filePath: a).standardizedFileURL.path(percentEncoded: false)
                while path.count > 1, path.hasSuffix("/") { path.removeLast() }
                vault = path
            }
        }
    }

    /// `1180x780`.
    static func size(_ s: String) -> NSSize? {
        let p = s.split(separator: "x").compactMap { Double($0) }
        return p.count == 2 ? NSSize(width: p[0], height: p[1]) : nil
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
    /// `konijn://` links that came before the store (a launch to open one).
    private var pendingURLs: [String] = []

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
        // Tabs come from the core (File ▸ New Tab); the system's own window
        // tabbing stays on for the tab bar and its menu items.
        NSWindow.allowsAutomaticWindowTabbing = true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        KonijnIntents.isScripted = args.script != nil
        // macOS launched Konijn only for an action in the background: not a
        // default launch and no Apple event (a normal launch, one for an
        // action in the foreground and one from a shell are default, with
        // `oapp`), no link, no action that shows Konijn already, and as
        // launchd starts apps: no arguments (Xcode gives some).
        let isDefault = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool
        let event = NSAppleEventManager.shared().currentAppleEvent
        let background = args.backgroundLaunch
            || (isDefault == false && event == nil && pendingURLs.isEmpty && !AppIntentHost.foregroundBegun
                && !args.any && getppid() == 1)
        KonijnIntents.note("launch: default \(isDefault.map(String.init) ?? "nil"), apple event \(Self.fourCC(event?.eventClass))/\(Self.fourCC(event?.eventID)), background \(background)")
        store = AppStore.start(args, headless: background)
        keys.install()
        if !background { NSApp.activate() }
        KonijnIntents.note("launch: core \(coreVersion()) started")
        for url in pendingURLs { openLink(url) }
        pendingURLs.removeAll()
        if let script = args.script { ScriptRunner.run(script, store: store) }
    }

    private static func fourCC(_ code: UInt32?) -> String {
        guard let code else { return "-" }
        return String(decoding: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }, as: UTF8.self)
    }

    /// The core decides: closing the last window quits through it.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidBecomeActive(_ notification: Notification) {
        // The user brought a Konijn launched in the background forward.
        store?.leaveHeadless()
        store?.send(.activated)
    }

    /// The Dock icon clicked: the windows (if Konijn was launched in the background).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        store?.leaveHeadless()
        return true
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
        // A launch to open a link gets it before the store is made.
        guard store != nil else {
            pendingURLs.append(s)
            return
        }
        openLink(s)
    }

    private func openLink(_ url: String) {
        store?.leaveHeadless()
        NSApp.activate()
        store?.activeWindow?.window?.makeKeyAndOrderFront(nil)
        store?.flushEditors()
        store?.send(.openUrl(url: url))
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
