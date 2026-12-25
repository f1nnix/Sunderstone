// Which folder of notes is open, the app's right to read it, and the ones
// opened before.

import KonijnCore
import KonijnFiles
import KonijnRust
import UIKit
import UniformTypeIdentifiers

@MainActor final class Vault: NSObject, UIDocumentPickerDelegate {
    weak var store: Store?
    var files: CoordinatedFiles?
    private(set) var recents: RecentVaults
    private(set) var opening = false
    private(set) var error: String?
    /// Notes still on their way from iCloud.
    private(set) var missing = 0
    var folder: URL? { access?.folder }
    private var access: VaultAccess?
    /// The folder before: its notes may still be saving.
    private var before: VaultAccess?
    private var fetching: Task<Void, Never>?
    private let defaults = Keeps.defaults

    override init() {
        recents = Keeps.defaults.data(forKey: "recents").flatMap { try? JSONDecoder().decode(RecentVaults.self, from: $0) } ?? RecentVaults()
        super.init()
    }

    /// The folder of the last time; false: there was none.
    func reopen() async -> Bool {
        if let path = Keeps.path("KONIJN_VAULT") { return await open(.path(path), remember: false) }
        guard let data = defaults.data(forKey: "folder"), let location = try? JSONDecoder().decode(VaultLocation.self, from: data) else { return false }
        return await open(location)
    }

    @discardableResult
    func open(_ location: VaultLocation, remember: Bool = true) async -> Bool {
        guard let store, !opening else { return false }
        opening = true
        error = nil
        defer {
            opening = false
            store.tell(.vault)
        }
        let new: VaultAccess
        do {
            new = try await Task.detached(priority: .userInitiated) { try location.open() }.value
        } catch {
            self.error = "Папка недоступна: \(error.localizedDescription)"
            return false
        }
        let root = Self.path(new.folder)
        store.flush()
        store.send(.openVault(path: root, note: nil))
        guard await store.wait(for: root) else {
            error = "Папку «\(new.folder.lastPathComponent)» не удалось прочитать. Проверьте, что у Astrolith есть к ней доступ."
            return false
        }
        before = access
        access = new
        files?.root = root
        if remember {
            if let data = try? JSONEncoder().encode(new.location) { defaults.set(data, forKey: "folder") }
            recents.opened(RecentVault(location: new.location, name: new.folder.lastPathComponent, path: root))
            if let data = try? JSONEncoder().encode(recents) { defaults.set(data, forKey: "recents") }
        }
        fetch(again: true)
        return true
    }

    func open(url: URL) async {
        do {
            #if targetEnvironment(macCatalyst)
                await open(.path(Self.path(url)))
            #else
                await open(try VaultLocation.remember(url))
            #endif
        } catch {
            self.error = "Папка недоступна: \(error.localizedDescription)"
            store?.tell(.vault)
        }
    }

    func forget(_ r: RecentVault) {
        recents.remove(r.id)
        if let data = try? JSONEncoder().encode(recents) { defaults.set(data, forKey: "recents") }
        store?.tell(.vault)
    }

    static func path(_ url: URL) -> String {
        var p = url.standardizedFileURL.path(percentEncoded: false)
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }

    func moved() { store?.prefs.folder(root: store?.root) }

    // MARK: Choosing

    func choose(over view: UIViewController) {
        let p = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        p.delegate = self
        p.directoryURL = folder?.deletingLastPathComponent()
        view.present(p, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        Task { await open(url: url) }
    }

    /// A folder with a few notes in the app's own place, to look around.
    func openSample() async {
        #if targetEnvironment(macCatalyst)
            let dir = URL.documentsDirectory.appending(path: "Заметки Astrolith")
        #else
            let dir = URL.documentsDirectory.appending(path: "Заметки")
        #endif
        if !FileManager.default.fileExists(atPath: dir.path(percentEncoded: false)) {
            for (name, text) in Sample.notes {
                let u = dir.appending(path: name)
                try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(text.utf8).write(to: u)
            }
        }
        #if targetEnvironment(macCatalyst)
            await open(.path(Self.path(dir)))
        #else
            await open(.local("Заметки"))
        #endif
    }

    // MARK: iCloud

    /// Asks for the notes that are only in the cloud, until all are here.
    func fetch(again: Bool = false) {
        if again {
            fetching?.cancel()
            fetching = nil
            missing = 0
        }
        guard let root = folder, fetching == nil || missing == 0 else { return }
        fetching = Task { [weak self] in
            var pause = 1.0
            while !Task.isCancelled {
                let left = await Task.detached(priority: .utility) { CloudFiles.downloadMissing(in: root) }.value
                guard let self, !Task.isCancelled, folder == root else { return }
                let came = left < missing
                if left != missing {
                    missing = left
                    store?.tell(.notices)
                }
                if came { store?.send(.activated) }
                if left == 0 { return }
                try? await Task.sleep(for: .seconds(pause))
                pause = min(pause * 1.5, 10)
            }
        }
    }
}

enum Sample {
    static let notes: [(String, String)] = [
        ("Начало.md", """
        # Начало

        Каждая заметка здесь — обычный файл Markdown в папке. Их можно открывать и в Obsidian, и в любом редакторе.

        ## Два режима

        - Клик по тексту ставит курсор, **Esc** выделяет блок целиком
        - Стрелки ходят по блокам, Return или любая буква возвращает к правке
        - Tab вкладывает пункт, ⌥⌘↑ и ⌥⌘↓ перемещают

        ## Попробуйте

        - [ ] Набрать `/` в пустой строке
        - [ ] Перетащить блок за ручку слева
        - [ ] Открыть [[Поездка]]
        """),
        ("Проекты/Поездка.md", """
        ---
        tags:
          - поездки
        когда: 2026-12-27
        билеты: true
        ---
        # Поездка

        Выезжаем в пятницу после работы, возвращаемся в воскресенье вечером.

        | Что | Сколько | Кто |
        | --- | ---: | --- |
        | Хлеб | 2 | Аня |
        | Сыр | 400 г | Олег |

        > [!tip] Не забыть
        > Написать хозяйке за час до приезда.

        Назад: [[Начало]]
        """),
    ]
}
