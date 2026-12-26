// What other apps give: files opened with Sunderstone, and what the share
// extension left for it (../Share). All of it goes into the folder of notes;
// a note that is already there just opens.

import SunderstoneBlockEditor
import SunderstoneBlocks
import SunderstoneRust
import SunderstoneShare
import UIKit

@MainActor final class Incoming {
    private unowned let store: Store
    private var files: [URL] = []
    private var isBusy = false

    init(_ store: Store) { self.store = store }

    /// Where the extension leaves things. On the Mac there is none, and a
    /// test run has a box of its own.
    static let box: ShareBox? = {
        if Keeps.isTest { return ShareBox(folder: Keeps.support.appending(path: "Shared", directoryHint: .isDirectory)) }
        #if targetEnvironment(macCatalyst)
            return nil
        #else
            return ShareBox.common
        #endif
    }()

    func open(_ files: [URL]) {
        self.files += files
        take()
    }

    /// Takes what waits, once there are a folder to put it in and a screen
    /// to show it on.
    func take() {
        guard !isBusy, let root = store.root, Commands.main != nil else { return }
        isBusy = true
        Task {
            var made: [String] = [], failed: [String] = [], isNew = false
            func add(_ r: ShareDelivery.Result) {
                made += r.made.map { String(Vault.path($0).dropFirst(root.count + 1)) }
                failed += r.failed
                isNew = isNew || r.isNew
            }
            let into = folder, delivery = ShareDelivery(folder: into.isEmpty ? URL(filePath: root) : URL(filePath: root).appending(path: into), untitled: tr("Без названия"))
            while !files.isEmpty {
                let file = files.removeFirst()
                if let own = Self.inside(file, root) {
                    made.append(own)
                } else {
                    add(await Task.detached(priority: .userInitiated) { Self.deliver(file, by: delivery) }.value)
                }
            }
            if let box = Self.box { add(await Task.detached(priority: .userInitiated) { Self.empty(box, by: delivery) }.value) }
            isBusy = false
            await show(made, failed, isNew)
            if !files.isEmpty { take() }
        }
    }

    /// The picked folder, else the top.
    private var folder: String {
        guard case .folder(let p) = store.prefs.local.source, Folder.find(p, in: store.tree) != nil else { return "" }
        return p
    }

    /// A note that is in the folder already, by its path there.
    private static func inside(_ file: URL, _ root: String) -> String? {
        let path = Vault.path(file.resolvingSymlinksInPath()), root = Vault.path(URL(filePath: root).resolvingSymlinksInPath())
        guard path.hasPrefix(root + "/"), !path.hasPrefix(inbox) else { return nil }
        let own = String(path.dropFirst(root.count + 1))
        return Store.isNote(own) && !own.split(separator: "/").contains { $0.hasPrefix(".") } ? own : nil
    }

    /// Where the system puts files other apps give.
    private nonisolated static let inbox = URL.documentsDirectory.appending(path: "Inbox").resolvingSymlinksInPath().path(percentEncoded: false) + "/"

    private nonisolated static func deliver(_ file: URL, by delivery: ShareDelivery) -> ShareDelivery.Result {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let r = delivery.deliver(file)
        if r.failed.isEmpty, file.resolvingSymlinksInPath().path(percentEncoded: false).hasPrefix(inbox) { try? FileManager.default.removeItem(at: file) }
        return r
    }

    /// What couldn't be put into the folder stays for the next time.
    private nonisolated static func empty(_ box: ShareBox, by delivery: ShareDelivery) -> ShareDelivery.Result {
        var all = ShareDelivery.Result()
        for p in box.waiting() {
            let r = delivery.deliver(p.parts, from: p.folder)
            all.made += r.made
            all.failed += r.failed
            all.isNew = all.isNew || r.isNew
            if r.failed.isEmpty { try? FileManager.default.removeItem(at: p.folder) }
        }
        return all
    }

    private func show(_ made: [String], _ failed: [String], _ isNew: Bool) async {
        guard let main = Commands.main, !(made.isEmpty && failed.isEmpty) else { return }
        main.closePalette()
        if main.presentedViewController != nil { main.dismiss(animated: true) }
        if let name = failed.first { main.say(tr("Не удалось добавить «\(name)»")) }
        guard let last = made.last(where: Store.isNote) ?? made.last else { return }
        let dir = (last as NSString).deletingLastPathComponent
        if Store.isNote(last) {
            await Commands.openMade(last)
            main.showNote()
        } else {
            store.send(.activated)
            if case .folder(let p) = store.prefs.local.source, p == dir {} else {
                store.prefs.local.source = .folder(dir)
                store.tell(.list)
            }
            if Kit.phone { main.showList() }
            for _ in 0..<40 where !main.list.rows.contains(where: { $0.path == last }) { try? await Task.sleep(for: .milliseconds(50)) }
            main.list.reveal(last)
        }
        guard failed.isEmpty, isNew else { return }
        main.say(tr("Добавлено в «\(dir.isEmpty ? ((store.root ?? "") as NSString).lastPathComponent : (dir as NSString).lastPathComponent)»"))
    }
}
