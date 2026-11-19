#if os(macOS)
public import AppKit
import KonijnCore
import KonijnSync
import KonijnEditor
import KonijnIntents

/// Starts the app: the delegate owns windows, menus and services.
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

/// Command-line arguments (for scripted runs and development).
struct LaunchArguments {
    var vault: URL?
    /// A note path, relative to the vault or absolute.
    var open: String?
    var size: NSSize?
    var appearance: String?
    var script: String?
    /// `--reminders-selftest LOG`: no window, just the sync self-test.
    var selftest: URL?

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
            case "--reminders-selftest": selftest = it.next().map { URL(filePath: $0) }
            case "--dark": appearance = "dark"
            case "--light": appearance = "light"
            default:
                if !a.hasPrefix("-") { vault = URL(filePath: a) }
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, AppActions {
    var main: MainWindowController!
    var settingsWindow: SettingsWindowController?
    var keyMonitor: Any?
    /// The first stroke of a multi-stroke shortcut, waiting for the second.
    var pendingChord: (first: String, at: Date)?
    let args = LaunchArguments()

    func applicationWillFinishLaunching(_ notification: Notification) {
        if args.script != nil {
            // Scripted runs (scenarios, CI) start from the defaults: none of
            // the user's settings, shortcuts or state, and nothing is saved.
            SupportFolder.ephemeral = true
            SupportFolder.root = FileManager.default.temporaryDirectory
                .appending(path: "konijn-script-\(ProcessInfo.processInfo.processIdentifier)", directoryHint: .isDirectory)
        }
        SupportFolder.adoptLegacyFolder()
        SupportFolder.adoptLegacyDefaults()
        // PROTOTYPE: how was Konijn launched (by the user, a link, an intent)?
        let event = NSAppleEventManager.shared().currentAppleEvent
        KonijnIntents.note("launch: will finish, apple event \(Self.fourCC(event?.eventClass))/\(Self.fourCC(event?.eventID)), args \(CommandLine.arguments.dropFirst())")
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    static func fourCC(_ code: UInt32?) -> String {
        guard let code else { return "none" }
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        return String(decoding: bytes, as: UTF8.self)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let isDefault = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool
        let event = NSAppleEventManager.shared().currentAppleEvent
        KonijnIntents.note("launch: did finish, default launch \(isDefault.map(String.init) ?? "nil"), apple event \(Self.fourCC(event?.eventClass))/\(Self.fourCC(event?.eventID))")
        if let log = args.selftest {
            // No window, no vault: the test against the real Reminders (a
            // throwaway list it deletes), then quit.
            Task {
                await RemindersSelfTest.runInBackground(log: log)
                NSApp.terminate(nil)
            }
            return
        }
        let services = AppServices.shared
        if let a = args.appearance { services.settings.theme = a }
        services.startSync()
        URLRouter.shared.taskHandler = { id in services.showTask(blockID: id) }
        services.applyTheme()
        let registry = CommandRegistry.shared
        registry.onChange = { services.refreshMenus() }
        services.refreshMenus()

        main = MainWindowController()
        services.main = main
        main.setEditorSettings(services.settings)
        if let size = args.size { main.window?.setContentSize(size) }
        main.showWindow(nil)
        installKeyMonitor()
        services.startPlugins(main: main)

        // A scripted run opens only the vault it is given, never the user's.
        let vaultURL = args.vault ?? (args.script == nil ? services.settings.vault.map { URL(filePath: $0) } : nil)
        var isDir: ObjCBool = false
        if let vaultURL, FileManager.default.fileExists(atPath: vaultURL.path(percentEncoded: false), isDirectory: &isDir), isDir.boolValue {
            let note = args.open.map { $0.hasPrefix("/") ? URL(filePath: $0) : vaultURL.appending(path: $0) }
            main.openVault(vaultURL, note: note.flatMap { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) ? $0 : nil })
        } else {
            main.content.updateEmptyState(hasVault: false, hasNote: false)
        }
        NSApp.activate()
        KonijnIntents.note("launch: vault open, \(CommandRegistry.shared.commands.count) commands")
        if let script = args.script { ScriptRunner.run(script, main: main) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        main?.saveAll()
        AppServices.shared.plugins?.shutdown()
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // MARK: - URLs

    @objc func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let s = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue, let url = URL(string: s) else { return }
        main?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
        URLRouter.shared.handle(url)
    }

    // MARK: - Keys

    /// Shortcuts that aren't a menu item's key equivalent: second shortcuts,
    /// plugin commands, and text commands the user moved.
    func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let handled = MainActor.assumeIsolated { self.handleKey(event) }
            return handled ? nil : event
        }
    }

    func handleKey(_ event: NSEvent) -> Bool {
        guard let window = event.window else { return false }
        let responder = window.firstResponder
        if let tv = responder as? NSTextView, tv.hasMarkedText() { return false }
        var contexts: Set<String> = []
        if window === main?.window { contexts.insert("Workspace") }
        if responder is any KonijnEditorResponder { contexts.insert("Editor") }
        if let tv = responder as? NSTextView, tv.isFieldEditor, window === main?.window,
           (tv.delegate as? NSView)?.enclosingScrollView?.findBarView?.isDescendant(of: window.contentView!) == true {
            contexts.insert("FindBar")
        }
        if responder is any PlannerResponder { contexts.insert("PlannerList") }
        // Text fields keep their editing keys: only commands with modifiers.
        if let tv = responder as? NSTextView, tv.isFieldEditor, event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            return false
        }
        let keys = KeyStroke.candidates(event)
        let registry = CommandRegistry.shared
        // The second stroke of a multi-stroke shortcut (`cmd-k cmd-d`):
        // its command, or nothing (the stroke is used up either way).
        if let chord = pendingChord {
            pendingChord = nil
            if Date().timeIntervalSince(chord.at) < 2 {
                if let c = registry.command(for: keys.map { "\(chord.first) \($0)" }, contexts: contexts) {
                    return registry.run(c.id, source: .hotkey)
                }
                NSSound.beep()
                return true
            }
        }
        let found = registry.command(for: keys, contexts: contexts)
        // The first stroke of one, when no shortcut of its own takes it.
        if found == nil, let first = registry.chordStart(keys, contexts: contexts) {
            pendingChord = (first, Date())
            return true
        }
        if ProcessInfo.processInfo.environment["KONIJN_KEY_DEBUG"] != nil {
            print("KEY \(keys) contexts=\(contexts.sorted()) -> \(found?.id ?? "none") active=\(keys.map { k in CommandRegistry.shared.bindings.filter { b in b.keys == k }.map { b in "\(b.command):\(b.active)" } })")
        }
        guard let c = found else { return false }
        return registry.run(c.id, source: .hotkey)
    }

    // MARK: - Actions

    @objc func showSettings(_ sender: Any?) {
        if settingsWindow == nil { settingsWindow = SettingsWindowController() }
        settingsWindow?.showWindow(nil)
        settingsWindow?.window?.makeKeyAndOrderFront(nil)
    }

    @objc func showKonijnHelp(_ sender: Any?) {
        if let url = Bundle.main.url(forResource: "README", withExtension: "md") {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open(URL(string: "https://github.com")!)
        }
    }

    @objc func runPluginCommand(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        CommandRegistry.shared.run(id, source: .menu)
    }

    @objc func openFolder(_ sender: Any?) {
        main?.openFolder(sender)
    }

    /// Plugin commands grey out while they can't run (disabled, or their
    /// `when` doesn't hold) and show their checkmark.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.action == #selector(runPluginCommand(_:)), let id = item.representedObject as? String else { return true }
        let registry = CommandRegistry.shared
        guard let c = registry.command(id) else { return false }
        item.state = c.checked ? .on : .off
        return c.enabled && registry.whenHolds(c.when)
    }
}

/// Marks the editor's text view for key contexts.
@MainActor public protocol KonijnEditorResponder {}
/// Marks the planner's lists for key contexts.
@MainActor public protocol PlannerResponder {}

extension EditorTextView: KonijnEditorResponder {}
#endif
