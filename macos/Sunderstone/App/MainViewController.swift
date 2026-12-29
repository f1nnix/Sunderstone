// The window: folders on its background, then one card with the list and
// the note. On a phone the three are screens, one after another.

import SunderstoneBlockEditor
import SunderstoneBlocks
import SwiftUI
import UIKit

final class MainViewController: UIViewController, StoreObserver, UINavigationControllerDelegate {
    enum Pane { case folders, list, note }

    private let store = Store.shared!
    let folders = FoldersViewController()
    let list = ListViewController()
    let note = NoteViewController()
    private let panel = InspectorModel()
    private lazy var inspector = UIHostingController(rootView: InspectorView(model: panel))
    private let card = UIView()
    private let clip = UIView()
    private let listLine = Splitter(visible: true)
    private let sideLine = Splitter(visible: false)
    private let panelLine = UIView()
    private let toast = ToastView()
    private let welcome = WelcomeView()
    private var nav: UINavigationController?
    private weak var palette: Palette?
    private let panelWidth: CGFloat = 264
    /// The list, dragged or in a narrow window.
    private static let narrowest: CGFloat = 180

    override func viewDidLoad() {
        super.viewDidLoad()
        Commands.main = self
        panel.note = note
        note.onText = { [weak self] in self?.panel.later() }
        note.onPlace = { [weak self] in self?.panel.moved() }
        if Kit.phone { setUpPhone() } else { setUpPanes() }
        view.addSubview(welcome)
        view.addSubview(toast)
        welcome.onChoose = { [weak self] in if let self { store.vault.choose(over: self) } }
        store.onRename = { [weak self] in self?.note.startRenaming() }
        store.observe(self)
        storeChanged([.look, .vault, .window, .notices])
    }

    /// The arrows go to the list until something is clicked.
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !Kit.phone, presentedViewController == nil, !note.isFocused { list.focus() }
    }

    private func setUpPanes() {
        for c in [folders, list, note, inspector] as [UIViewController] { addChild(c) }
        view.addSubview(folders.view)
        view.addSubview(card)
        card.addSubview(clip)
        clip.clipsToBounds = true
        clip.layer.round(Corner.host)
        clip.layer.borderWidth = 1
        inspector.view.backgroundColor = .clear
        inspector.safeAreaRegions = []
        for v in [note.view, list.view, inspector.view, panelLine, listLine] as [UIView] { clip.addSubview(v) }
        view.addSubview(sideLine)
        for c in [folders, list, note, inspector] as [UIViewController] { c.didMove(toParent: self) }
        #if targetEnvironment(macCatalyst)
            let grip = WindowGrip()
            grip.isFree = { [weak self] in self?.isFree($0) ?? false }
            view.addGestureRecognizer(grip)
        #endif
        let prefs = store.prefs
        folders.onPick = { [weak self] in self?.list.focus() }
        list.onRight = { [weak self] in self?.note.takeFocus() }
        list.onLeft = { [weak self] in if self?.store.prefs.showsFolders == true { self?.folders.focus() } }
        sideLine.width = { [weak self] in self?.folders.view.frame.width ?? prefs.foldersWidth }
        sideLine.drag = { [weak self] w in
            prefs.foldersWidth = min(max(w, 150), 400)
            self?.view.setNeedsLayout()
        }
        listLine.width = { [weak self] in self?.list.view.frame.width ?? prefs.listWidth }
        listLine.drag = { [weak self] w in
            prefs.listWidth = min(max(w, Self.narrowest), 460)
            self?.view.setNeedsLayout()
        }
    }

    // MARK: Layout

    /// The window's own buttons take this much of the first bar.
    private var lights: CGFloat { Kit.mac && !isFull ? 86 : 0 }
    private var isFull: Bool { view.window?.windowScene?.isFullScreen ?? false }

    #if targetEnvironment(macCatalyst)
        private var buttons: WindowButtons?
    #endif

    /// A place of the bars with nothing to press: the window is dragged by it.
    private func isFree(_ p: CGPoint) -> Bool {
        guard p.y < card.frame.minY + Kit.bar, palette == nil, presentedViewController == nil else { return false }
        // The panel's buttons aren't views of their own.
        if panel.isShown, inspector.view.convert(p, from: view).x > 0, inspector.view.convert(p, from: view).x < InspectorView.tabs { return false }
        var v = view.hitTest(p, with: nil)
        while let now = v, now !== view {
            if now is UIControl || now is UIScrollView || now is UITextInput { return false }
            v = now.superview
        }
        return true
    }

    private func placeButtons() {
        #if targetEnvironment(macCatalyst)
            guard let scene = view.window?.windowScene else { return }
            if buttons == nil { buttons = WindowButtons(scene) }
            buttons?.place()
        #endif
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let b = view.bounds, safe = Kit.phone ? view.safeAreaInsets : .zero
        placeButtons()
        welcome.frame = b
        toast.place(in: b.inset(by: safe))
        if let palette { palette.frame = b }
        guard !Kit.phone else {
            nav?.view.frame = b
            return
        }
        let p = store.prefs, pad: CGFloat = 8
        // A narrow window has room for less.
        let wide = b.width > 860, middling = b.width > 560
        var foldersOn = p.showsFolders && wide, listOn = p.showsList && middling
        let panelOn = p.showsInspector && b.width > 700 && store.note != nil
        var fw = p.foldersWidth.rounded(), lw = p.listWidth.rounded()
        // The note keeps enough: the list gives room first, then the
        // folders, and what still doesn't fit goes.
        func short() -> CGFloat { 340 - (b.width - pad - (foldersOn ? 2 * pad + fw : pad) - (listOn ? lw + 1 : 0) - (panelOn ? panelWidth : 0)) }
        if short() > 0, listOn { lw = max(min(lw, Self.narrowest), lw - short()) }
        if short() > 0, foldersOn { fw = max(min(fw, 150), fw - short()) }
        if short() > 0, foldersOn {
            foldersOn = false
            lw = min(p.listWidth.rounded(), max(Self.narrowest, lw - short()))
        }
        if short() > 0, panelOn { listOn = false }
        folders.view.frame = CGRect(x: foldersOn ? pad : -fw - pad, y: pad, width: fw, height: b.height - 2 * pad)
        folders.view.alpha = foldersOn ? 1 : 0
        let x = foldersOn ? pad + fw + pad : pad
        card.frame = CGRect(x: x, y: pad, width: b.width - x - pad, height: b.height - 2 * pad)
        clip.frame = card.bounds
        let c = card.bounds
        list.view.frame = CGRect(x: listOn ? 0 : -lw, y: 0, width: lw, height: c.height)
        let nx = listOn ? lw + 1 : 0
        let nw = c.width - nx - (panelOn ? panelWidth : 0)
        note.view.frame = CGRect(x: nx, y: 0, width: nw, height: c.height)
        inspector.view.frame = CGRect(x: nx + nw + 1, y: 0, width: panelWidth - 1, height: c.height)
        panelLine.frame = CGRect(x: nx + nw, y: 0, width: 1, height: c.height)
        listLine.frame = CGRect(x: nx - 5, y: 0, width: 9, height: c.height)
        listLine.isHidden = !listOn
        sideLine.frame = CGRect(x: x - 8, y: pad, width: 8, height: b.height - 2 * pad)
        sideLine.isHidden = !foldersOn
        list.leading = foldersOn ? 0 : lights - pad
        note.leading = foldersOn || listOn ? 0 : lights - pad
        note.showsSide = !listOn
        panel.isShown = panelOn
    }

    private func relayout() {
        Kit.move {
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
            self.list.view.layoutIfNeeded()
            self.note.view.layoutIfNeeded()
        }
    }

    // MARK: State

    func storeChanged(_ what: Store.Change) {
        if what.contains(.look) || what.contains(.settings) {
            let s = store.style
            view.window?.overrideUserInterfaceStyle = store.look
            view.backgroundColor = Kit.phone ? s.host : s.background
            clip.backgroundColor = s.host
            clip.layer.borderColor = s.line.resolvedColor(with: traitCollection).cgColor
            for d in [listLine, sideLine] { d.colors(s) }
            panelLine.backgroundColor = s.line
            panel.style = s
            welcome.colors(s)
            toast.colors(s)
            nav?.navigationBar.tintColor = s.accent
            nav?.navigationBar.titleTextAttributes = Kit.scale == 1 ? nil : [.font: UIFont.bar]
            nav?.toolbar.tintColor = s.accent
        }
        if what.contains(.vault) {
            let none = store.root == nil
            welcome.show(store.vault)
            if welcome.isHidden == none { welcome.isHidden = !none }
            for v in [folders.view, card, nav?.view] as [UIView?] { v?.isHidden = none }
        }
        if what.contains(.window) {
            view.setNeedsLayout()
            view.window?.windowScene?.title = store.file.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension } ?? store.note?.title ?? store.root.map { ($0 as NSString).lastPathComponent } ?? "Sunderstone"
            panel.refresh()
        }
        if what.contains(.files), panel.tab == .links { panel.later() }
        if what.contains(.notices) { toast.show(store.notices.last.map { ($0.id, Strings.notice($0.text)) }) }
    }

    override func traitCollectionDidChange(_ old: UITraitCollection?) {
        super.traitCollectionDidChange(old)
        clip.layer.borderColor = store.style.line.resolvedColor(with: traitCollection).cgColor
    }

    // MARK: Panes

    func toggleFolders() {
        store.prefs.showsFolders.toggle()
        relayout()
    }

    func toggleList() {
        // The list takes the folders with it, and brings them back.
        store.prefs.showsList.toggle()
        relayout()
    }

    func toggleInspector() {
        if Kit.phone { return show(inspector: Commands.Inspector(rawValue: store.prefs.inspectorTab) ?? .outline) }
        store.prefs.showsInspector.toggle()
        note.storeChanged(.window)
        relayout()
    }

    func show(inspector tab: Commands.Inspector) {
        panel.tab = tab
        if Kit.phone {
            panel.isShown = true
            let h = UIHostingController(rootView: InspectorView(model: panel))
            h.view.backgroundColor = store.style.host
            h.sheetPresentationController?.detents = [.medium(), .large()]
            h.sheetPresentationController?.prefersGrabberVisible = true
            panel.onGo = { [weak h] in h?.dismiss(animated: true) }
            present(h, animated: true)
        } else if !store.prefs.showsInspector {
            toggleInspector()
        }
    }

    func focus(_ p: Pane) {
        switch p {
        case .folders:
            if !store.prefs.showsFolders { toggleFolders() }
            folders.focus()
        case .list:
            if !store.prefs.showsList { toggleList() }
            list.focus()
        case .note: note.takeFocus()
        }
    }

    func newFolder() {
        if !Kit.phone, !store.prefs.showsFolders { toggleFolders() }
        if Kit.phone { nav?.popToRootViewController(animated: true) }
        folders.newFolder()
    }

    func revealNote() {
        guard let path = store.note?.path else { return }
        let dir = path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
        store.prefs.local.source = .folder(dir)
        if !store.prefs.showsList { toggleList() }
        store.tell(.list)
        list.reveal(path)
    }

    // MARK: Over the panes

    func palette(_ mode: Palette.Mode) {
        guard store.root != nil || mode == .commands else { return }
        if let old = palette { old.removeFromSuperview() }
        let p = Palette(mode)
        // The keyboard goes back to where it was.
        let before: Pane = note.isFocused ? .note : folders.isFocused ? .folders : .list
        p.frame = view.bounds
        p.onClose = { [weak self] in
            guard let self, !Kit.phone else { return }
            switch before {
            case .folders: folders.focus()
            case .list: list.focus()
            case .note: note.takeFocus()
            }
        }
        view.addSubview(p)
        palette = p
        p.appear()
    }

    func closePalette() { palette?.close() }
    func say(_ text: String) { toast.say(text) }
    func back() { nav?.popViewController(animated: true) }

    func showSettings(_ page: SettingsView.Page? = nil) {
        guard presentedViewController == nil else { return }
        let h = UIHostingController(rootView: SettingsView(page: page ?? .folder, path: page.map { [$0] } ?? [], close: { Commands.main?.dismiss(animated: true) }, choose: {
            guard let main = Commands.main else { return }
            main.store.vault.choose(over: main.presentedViewController ?? main)
        }))
        if !Kit.phone {
            h.modalPresentationStyle = .formSheet
            h.preferredContentSize = CGSize(width: 620, height: 560)
        }
        h.overrideUserInterfaceStyle = store.look
        present(h, animated: true)
    }

    /// What the last such window asked, while it's there.
    private(set) weak var asked: LockModel?

    /// The window that asks how to lock a note.
    func askHow(toLock path: String) {
        guard presentedViewController == nil else { return }
        let model = LockModel(path) { [weak self] in self?.dismiss(animated: true) }
        asked = model
        let h = UIHostingController(rootView: LockSheet(model: model))
        h.overrideUserInterfaceStyle = store.look
        h.view.backgroundColor = store.style.host
        if Kit.phone {
            model.onHeight = { [weak h] height in
                guard let s = h?.sheetPresentationController else { return }
                let set = { s.detents = [.custom { min(height, $0.maximumDetentValue) }] }
                if h?.view.window == nil { set() } else { s.animateChanges(set) }
            }
            h.sheetPresentationController?.detents = [.medium()]
        } else {
            h.modalPresentationStyle = .formSheet
            h.sizingOptions = .preferredContentSize
        }
        present(h, animated: true)
    }

    /// The screens made anew, in another language; the settings stay open
    /// over them.
    func renew() {
        guard let window = view.window else { return }
        let next = MainViewController(), sheet = presentedViewController, depth = nav?.viewControllers.count
        let before = window.snapshotView(afterScreenUpdates: false)
        if let before { window.addSubview(before) }
        func change() {
            window.rootViewController = next
            if let depth, let n = next.nav, depth < n.viewControllers.count { n.popToViewController(n.viewControllers[depth - 1], animated: false) }
            next.view.frame = window.bounds
            next.view.layoutIfNeeded()
            if let sheet { next.present(sheet, animated: false) }
            guard let before else { return }
            window.bringSubviewToFront(before)
            // The settings draw their new texts first.
            DispatchQueue.main.async { Kit.fade(Motion.leave) { before.alpha = 0 } done: { before.removeFromSuperview() } }
        }
        if sheet == nil { change() } else { dismiss(animated: false, completion: change) }
    }

    func closeWindow() {
        #if targetEnvironment(macCatalyst)
            guard let app = (NSClassFromString("NSApplication") as? NSObject.Type)?.value(forKey: "sharedApplication") as? NSObject, let w = app.value(forKey: "keyWindow") as? NSObject else { return }
            w.perform(NSSelectorFromString("performClose:"), with: nil)
        #endif
    }

    // MARK: A phone

    private func setUpPhone() {
        let n = UINavigationController(rootViewController: folders)
        n.delegate = self
        n.pushViewController(list, animated: false)
        addChild(n)
        view.addSubview(n.view)
        n.didMove(toParent: self)
        nav = n
        folders.onPick = { [weak self] in self?.showList() }
        list.onOpen = { [weak self] in self?.showNote() }
        // It's behind the list, ready before it's asked for.
        note.loadViewIfNeeded()
        note.view.frame = UIScreen.main.bounds
        NotificationCenter.default.addObserver(self, selector: #selector(keyboard(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    }

    func navigationController(_ n: UINavigationController, willShow c: UIViewController, animated: Bool) {
        n.setToolbarHidden(c !== list, animated: animated)
        if c !== note { note.flush() }
    }

    var isShowingNote: Bool { nav?.topViewController === note }

    func showNote() {
        guard let nav, nav.topViewController !== note else { return }
        if !nav.viewControllers.contains(list) { nav.pushViewController(list, animated: false) }
        // From a note to a file by a link, and from it to a note: the one
        // screen of notes goes over the file.
        if nav.viewControllers.contains(note) { nav.setViewControllers(nav.viewControllers.filter { $0 !== note }, animated: false) }
        nav.pushViewController(note, animated: true)
    }

    var screens: [String] { nav?.viewControllers.map { "\(type(of: $0))" } ?? [] }

    /// The base on screen.
    var shownBase: BaseView? {
        if let nav { return (nav.topViewController as? FileScreen)?.base }
        return store.file.map(Store.isBase) == true ? note.base : nil
    }

    /// Any other file on screen.
    var shownFile: FilePane? {
        if let nav { return (nav.topViewController as? FileScreen)?.pane }
        return store.file.map { !Store.isBase($0) } == true ? note.file : nil
    }

    func showFile(_ path: String, part: String?) {
        guard let nav else { return }
        if !nav.viewControllers.contains(list) { nav.pushViewController(list, animated: false) }
        if nav.viewControllers.contains(where: { $0 is FileScreen }) { nav.setViewControllers(nav.viewControllers.filter { !($0 is FileScreen) }, animated: false) }
        let screen = FileScreen(path, part: part)
        screen.loadViewIfNeeded()
        nav.pushViewController(screen, animated: true)
    }

    func showList() {
        guard let nav else {
            if !store.prefs.showsList { toggleList() }
            return
        }
        if nav.viewControllers.contains(list) { nav.popToViewController(list, animated: true) } else { nav.pushViewController(list, animated: true) }
    }

    @objc private func keyboard(_ n: Notification) {
        guard let end = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        palette?.bottom = max(0, view.bounds.maxY - view.convert(end, from: nil).minY)
    }
}

/// A word from the core at the bottom, for a few seconds.
final class ToastView: UIView {
    private let text = Kit.label(.rowSmall, .label)
    private var now: UInt64?
    private var area = CGRect.zero
    /// How many messages the app itself had: the core's ones have numbers
    /// from the other end.
    private var said: UInt64 = 0
    private var isSaying = false
    private var line = UIColor.clear

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        alpha = 0
        layer.float()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (v: ToastView, _) in v.edge() }
        text.numberOfLines = 3
        addSubview(text)
    }

    required init?(coder: NSCoder) { fatalError() }

    func colors(_ s: EditorStyle) {
        backgroundColor = s.floating
        text.textColor = s.text
        line = s.line
        edge()
    }

    private func edge() { layer.borderColor = line.resolvedColor(with: traitCollection).cgColor }

    func place(in area: CGRect) {
        self.area = area
        let s = text.sizeThatFits(CGSize(width: min(420, area.width - 60), height: Kit.sized(100)))
        bounds = CGRect(x: 0, y: 0, width: s.width + 28, height: s.height + 18)
        center = CGPoint(x: area.midX, y: area.maxY - bounds.height / 2 - 22)
        text.frame = bounds.insetBy(dx: 14, dy: 9)
    }

    /// The app's own message; it goes by itself.
    func say(_ s: String) {
        said += 1
        let id = UInt64.max - said
        show((id, s))
        isSaying = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, now == id else { return }
            isSaying = false
            show(nil)
        }
    }

    func show(_ n: (UInt64, String)?) {
        // The core has nothing to say, the app still does.
        if n == nil, isSaying { return }
        guard n?.0 != now else { return }
        isSaying = false
        now = n?.0
        guard let n else { return Kit.fade(Motion.leave) { self.alpha = 0 } }
        if alpha > 0 {
            // One message after another, in the same place.
            Kit.fade(Motion.fade, text) { self.text.text = n.1 }
            Kit.move { self.place(in: self.area) }
        } else {
            text.text = n.1
            place(in: area)
        }
        superview?.bringSubviewToFront(self)
        UIAccessibility.post(notification: .announcement, argument: n.1)
        Kit.fade(Motion.appear) { self.alpha = 1 }
    }
}

/// No folder yet: choose one.
final class WelcomeView: UIView {
    var onChoose: () -> Void = {}
    private let stack = UIStackView()
    private let recents = UIStackView()
    private let name = Kit.label(Kit.font(26, .semibold), .label, "Sunderstone")
    private let about = Kit.label(Kit.font(Kit.phone ? 16 : 14), .label, tr("Выберите папку с заметками Markdown. Подойдёт и та, что уже есть."))
    private let error = Kit.label(.row, .label)
    private let wait = UIActivityIndicatorView(style: .medium)
    private var choose = UIButton(), sample = UIButton(type: .system)
    private var style = Store.shared.style

    override init(frame: CGRect) {
        super.init(frame: frame)
        about.numberOfLines = 0
        about.textAlignment = .center
        error.numberOfLines = 0
        error.textAlignment = .center
        choose.preferredBehavioralStyle = .pad
        choose.addAction(UIAction { [weak self] _ in self?.onChoose() }, for: .touchUpInside)
        sample.preferredBehavioralStyle = .pad
        sample.setTitle(tr("Посмотреть на примере"), for: .normal)
        sample.addAction(UIAction { _ in Task { await Store.shared.vault.openSample() } }, for: .touchUpInside)
        recents.axis = .vertical
        recents.spacing = 2
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 14
        for v in [name, about, choose, sample, wait, error, recents] as [UIView] { stack.addArrangedSubview(v) }
        stack.setCustomSpacing(22, after: about)
        stack.setCustomSpacing(26, after: error)
        addSubview(stack)
    }

    required init?(coder: NSCoder) { fatalError() }

    func colors(_ s: EditorStyle) {
        style = s
        backgroundColor = s.host
        name.textColor = s.text
        about.textColor = s.dim
        error.textColor = s.error
        sample.tintColor = s.dim
        sample.titleLabel?.font = .row
        var c = UIButton.Configuration.filled()
        c.title = tr("Выбрать папку…")
        c.baseBackgroundColor = s.accent
        c.baseForegroundColor = s.host
        c.cornerStyle = .fixed
        c.background.cornerRadius = Corner.floating
        c.contentInsets = NSDirectionalEdgeInsets(top: 9, leading: 18, bottom: 9, trailing: 18)
        let font = Kit.font(Kit.phone ? 17 : 14, .medium)
        c.titleTextAttributesTransformer = .init { var a = $0; a.font = font; return a }
        choose.configuration = c
        show(Store.shared.vault)
    }

    func show(_ v: Vault) {
        v.opening ? wait.startAnimating() : wait.stopAnimating()
        error.text = v.error
        error.isHidden = v.error == nil
        recents.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for r in v.recents.vaults.prefix(5) {
            let b = UIButton(type: .system, primaryAction: UIAction(title: r.name) { _ in Task { await Store.shared.vault.open(r.location) } })
            b.preferredBehavioralStyle = .pad
            b.titleLabel?.font = .row
            b.tintColor = style.accent
            recents.addArrangedSubview(b)
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = min(360, bounds.width - 48)
        about.preferredMaxLayoutWidth = w
        error.preferredMaxLayoutWidth = w
        let s = stack.systemLayoutSizeFitting(CGSize(width: w, height: 0), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        stack.frame = CGRect(x: (bounds.width - w) / 2, y: max(40, (bounds.height - s.height) * 0.42), width: w, height: s.height)
    }
}
