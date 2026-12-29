// Sunderstone: notes in a folder of Markdown files (docs/tz-v1.md). One window
// on the Mac, the same code on the iPhone.

import SunderstoneBlockEditor
import SunderstoneBlocks
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    static let started = CACurrentMediaTime()

    func application(_ app: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        _ = Self.started
        Language.now = Keeps.language ?? Keeps.systemLanguage
        Keeps.begun = Language.now
        return true
    }

    func applicationWillTerminate(_ app: UIApplication) { Store.shared?.quit() }

    // MARK: The menu bar

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .main, Store.shared != nil else { return }
        func items(_ m: AppCommand.Menu) -> [UIMenuElement] {
            let list = Commands.all.filter { $0.menu == m && !$0.isHidden }
            return Dictionary(grouping: list, by: \.part).sorted { $0.key < $1.key }.map { UIMenu(options: .displayInline, children: $0.value.map(item)) }
        }
        builder.remove(menu: .format)
        builder.remove(menu: .toolbar)
        builder.remove(menu: .openRecent)
        builder.replace(menu: .preferences, with: UIMenu(identifier: .preferences, options: .displayInline, children: Commands.all.filter { $0.menu == .app }.map(item)))
        builder.replaceChildren(ofMenu: .file) { _ in items(.file) }
        builder.replaceChildren(ofMenu: .undoRedo) { _ in ["format.undo", "format.redo"].compactMap(Commands.find).map(self.item) }
        builder.remove(menu: .find)
        builder.insertChild(UIMenu(title: tr("Поиск · меню"), image: UIImage(systemName: "magnifyingglass"), children: items(.edit)), atEndOfMenu: .edit)
        let folding = UIMenu(title: tr("Сворачивание"), image: UIImage(systemName: "chevron.down.square"), children: items(.fold))
        builder.replaceChildren(ofMenu: .view) { old in items(.view) + [UIMenu(options: .displayInline, children: [folding])] + old.filter { ($0 as? UIMenu)?.identifier == .fullscreen } }
        builder.insertSibling(UIMenu(title: tr("Формат"), identifier: UIMenu.Identifier("com.sunderstone.format"), children: items(.format)), afterMenu: .edit)
        builder.insertSibling(UIMenu(title: tr("Переход"), identifier: UIMenu.Identifier("com.sunderstone.go"), children: items(.go)), afterMenu: .view)
        builder.insertChild(UIMenu(options: .displayInline, children: items(.window)), atEndOfMenu: .window)
        // Keys without a line in a menu.
        builder.insertChild(UIMenu(options: .displayInline, children: Commands.all.filter { $0.menu == .window && $0.isHidden }.map { c in
            let i = item(c)
            i.attributes = .hidden
            return i
        }), atEndOfMenu: .window)
    }

    private func item(_ c: AppCommand) -> UICommand {
        guard !Keys.isRecording, let k = Commands.key(c) else { return UICommand(title: c.title, action: #selector(menuCommand(_:)), propertyList: c.id) }
        return UIKeyCommand(title: c.title, action: #selector(menuCommand(_:)), input: k.input, modifierFlags: k.flags, propertyList: c.id)
    }

    /// Under an open sheet nothing changes; ⌘W closes it.
    private var sheet: UIViewController? { Commands.main?.presentedViewController }

    @objc func menuCommand(_ sender: UICommand) {
        guard let id = sender.propertyList as? String else { return }
        guard let sheet else { return Commands.run(id) }
        if id == "file.close-tab" { sheet.dismiss(animated: true) }
    }

    override func validate(_ command: UICommand) {
        guard command.action == #selector(menuCommand(_:)), let id = command.propertyList as? String, let c = Commands.find(id) else { return super.validate(command) }
        command.attributes = c.isHidden && c.menu == .window ? .hidden : (sheet == nil ? c.enabled() : id == "file.close-tab") ? [] : .disabled
        command.state = c.isOn() ? .on : .off
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        #if targetEnvironment(macCatalyst)
            scene.titlebar?.titleVisibility = .hidden
            scene.titlebar?.toolbar = nil
            scene.sizeRestrictions?.minimumSize = CGSize(width: 480, height: 360)
        #endif
        let env = ProcessInfo.processInfo.environment
        let window = AppWindow(windowScene: scene)
        self.window = window
        if env["SUNDERSTONE_REPORT"] != nil {
            window.rootViewController = EditorReport()
            window.makeKeyAndVisible()
            return
        }
        // A test run keeps nothing where the user's things are.
        let support = Keeps.support.appending(path: "Core", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let store = Store.shared ?? Store(support: support)
        UIMenuSystem.main.setNeedsRebuild()
        Commands.applyKeys()
        window.overrideUserInterfaceStyle = store.look
        // The window comes with the note in it, not empty first.
        Task {
            _ = await store.vault.reopen()
            window.rootViewController = MainViewController()
            window.makeKeyAndVisible()
            store.incoming.take()
            if let path = Keeps.path("SUNDERSTONE_APP_REPORT") { await AppScenario(path).run() }
            if let path = env["SUNDERSTONE_SHOTS"] { await AppTour(path).run() }
        }
        open(options.urlContexts)
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) { open(contexts) }

    private func open(_ contexts: Set<UIOpenURLContext>) {
        let files = contexts.map(\.url).filter(\.isFileURL).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        if !files.isEmpty { Store.shared?.incoming.open(files) }
        for c in contexts where !c.url.isFileURL { open(c.url) }
    }

    private func open(_ url: URL) {
        guard let store = Store.shared else { return }
        // The share extension: something is in the box.
        if url.scheme == Bundle.main.bundleIdentifier { return store.incoming.take() }
        guard url.scheme == "sunderstone" else { return }
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        c?.scheme = "sunderstone"
        if let s = c?.string {
            store.flush()
            store.send(.openUrl(url: s))
        }
    }

    func sceneWillResignActive(_ scene: UIScene) { Store.shared?.flush() }
    func sceneDidEnterBackground(_ scene: UIScene) {
        Store.shared?.leave()
        #if !targetEnvironment(macCatalyst)
            left = .now
            cover()
        #endif
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        Store.shared?.comeBack()
        #if !targetEnvironment(macCatalyst)
            uncover()
        #endif
    }

    func sceneDidBecomeActive(_ scene: UIScene) { Store.shared?.comeBack() }

    #if !targetEnvironment(macCatalyst)
        /// When the app went away; after a minute private notes are locked.
        var left: ContinuousClock.Instant?
        private(set) var covering: UIView?

        /// The system keeps a picture of the window on the disk while the app
        /// is away: an open private note and a recovery code stay out of it.
        private func cover() {
            guard covering == nil, let window, let store = Store.shared, store.note?.private?.open == true || Commands.main?.presentedViewController != nil else { return }
            let v = UIView(frame: window.bounds)
            v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            v.backgroundColor = store.style.host
            window.addSubview(v)
            covering = v
        }

        private func uncover() {
            let long = left.map { $0.duration(to: .now) > .seconds(60) } ?? false
            left = nil
            if long { Store.shared?.lock(.closeAll) }
            guard let v = covering else { return }
            covering = nil
            Task {
                // Not before the text is gone.
                if long { for _ in 0..<100 where Store.shared?.note?.private?.open == true { try? await Task.sleep(for: .milliseconds(20)) } }
                Kit.fade(Motion.fade, { v.alpha = 0 }, done: { v.removeFromSuperview() })
            }
        }
    #endif

    func sceneDidDisconnect(_ scene: UIScene) {
        Store.shared?.leave()
        // The one window is the app.
        #if targetEnvironment(macCatalyst)
            Store.shared?.quit()
            exit(0)
        #endif
    }
}
