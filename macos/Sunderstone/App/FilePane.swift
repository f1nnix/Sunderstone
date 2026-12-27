// A file by itself: a base, or the same view its block in a note has, over
// the whole pane on the Mac and as a screen on the phone.

import SunderstoneBlockEditor
import SunderstoneBlocks
import UIKit

final class FilePane: UIView, StoreObserver {
    private let store = Store.shared!
    private(set) var path: String?
    private(set) var file: FileBlockView?
    private let none = Kit.label(.row, Store.shared.style.dim)

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        none.textAlignment = .center
        none.numberOfLines = 0
        addSubview(none)
        store.observe(self)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// `part`: what stood after `#` in the link, `page=3`.
    func open(_ path: String, part: String? = nil) {
        guard path != self.path || part != nil || file?.facts.isFresh != true else { return }
        self.path = path
        show(part)
    }

    func close() {
        file?.sleep()
        file?.removeFromSuperview()
        file = nil
        path = nil
    }

    private func show(_ part: String?) {
        file?.sleep()
        file?.removeFromSuperview()
        file = nil
        guard let path, let root = store.root else { return }
        let ref = FileReference(path + (part.map { "#" + $0 } ?? "")), url = URL(filePath: root).appending(path: path)
        backgroundColor = store.style.host
        guard let facts = FileFacts(url, ref.kind) else {
            none.text = tr("Такого файла уже нет")
            return
        }
        none.text = ""
        let f = FileBlockView(ref, facts, store.style, store.images(near: url), full: true)
        f.frame = bounds
        addSubview(f)
        file = f
        setNeedsLayout()
    }

    func storeChanged(_ what: Store.Change) {
        if what.contains(.look) {
            backgroundColor = store.style.host
            none.textColor = store.style.dim
            file?.colors(store.style)
        }
        if what.contains(.files), path != nil, file?.facts.isFresh != true { show(nil) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        file?.frame = bounds
        if bounds.width > 40, let file { DispatchQueue.main.async { file.wake() } }
        none.frame = CGRect(x: 24, y: bounds.height * 0.4, width: bounds.width - 48, height: max(44, Kit.sized(44)))
    }
}

/// A file on a phone: a screen over the list or a note.
final class FileScreen: UIViewController {
    let path: String
    private let part: String?
    private(set) var base: BaseView?
    private(set) var pane: FilePane?

    init(_ path: String, part: String?) {
        self.path = path
        self.part = part
        super.init(nibName: nil, bundle: nil)
        let name = (path as NSString).lastPathComponent
        title = Store.isBase(path) ? (name as NSString).deletingPathExtension : name
        navigationItem.largeTitleDisplayMode = .never
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Store.shared.style.host
        if Store.isBase(path) {
            let b = BaseView()
            view.addSubview(b)
            b.onOpen = { path, _ in
                Store.shared.open(path)
                Commands.main?.showNote()
            }
            b.open(path, view: part)
            base = b
        } else {
            let p = FilePane()
            view.addSubview(p)
            p.open(path, part: part)
            pane = p
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let top = view.safeAreaInsets.top, f = CGRect(x: 0, y: top, width: view.bounds.width, height: view.bounds.height - top)
        base?.frame = f
        pane?.frame = f
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if navigationController == nil { pane?.close() }
    }
}

extension Store {
    /// The pictures and files a note or a file at `url` speaks of.
    func images(near url: URL) -> ImageStore {
        let core = core, dir = url.deletingLastPathComponent(), root = root.map { URL(filePath: $0) }
        @Sendable func plain(_ s: String) -> String { s.split(separator: "#", maxSplits: 1).first.map(String.init) ?? s }
        return ImageStore(
            note: { target in core.notePath(plain(target)).flatMap { core.noteStart(path: $0, limit: 200) } },
            locate: { target in
                guard !target.contains("://") else { return nil }
                let t = plain(target.removingPercentEncoding ?? target)
                if let p = core.resolveFile(target: t) { return URL(filePath: p) }
                // A file so new that the core hasn't it yet.
                for base in [dir, root].compactMap(\.self) {
                    let u = base.appending(path: t)
                    if !t.isEmpty, FileManager.default.fileExists(atPath: u.path(percentEncoded: false)) { return u }
                }
                return nil
            })
    }

    /// What the blocks of files ask of the app.
    func setUpFiles() {
        FileHost.options = prefs.files
        FileHost.onOptions = { [prefs] in prefs.files = $0 }
        FileHost.open = { [weak self] url in self?.openFile(at: url) }
        FileHost.reveal = { Files.reveal($0) }
        #if targetEnvironment(macCatalyst)
            FileHost.openElsewhere = { UIApplication.shared.open($0) }
        #endif
        FileHost.link = { [weak self] url in
            guard let self, let path = relative(url) else { return url.lastPathComponent }
            // Its name is enough while there's no other file of that name.
            return core.resolveFile(target: url.lastPathComponent).map { URL(filePath: $0).standardizedFileURL == url.standardizedFileURL } == true ? url.lastPathComponent : path
        }
        FileHost.base = { [weak self] url, view in
            let b = BaseView()
            b.isInNote = true
            b.onOpen = { path, newTab in
                Store.shared.open(path, newTab: newTab)
                Commands.main?.showNote()
            }
            if let path = self?.relative(url) { b.open(path, view: view) }
            return b
        }
    }

    /// The path of a file of the folder, in it.
    func relative(_ url: URL) -> String? {
        guard let root else { return nil }
        let path = url.path(percentEncoded: false)
        return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : nil
    }

    /// Here, when there's something to look at; else as the system does.
    func openFile(at url: URL, part: String? = nil) {
        guard let path = relative(url), FileKind(path).isShown else { return Files.open(url) }
        openFile(path, part: part)
    }
}
