#if os(iOS)
// The iOS app's vault: which one, opened, scanned, kept up to date.

public import Foundation
public import Observation
public import KonijnCore

@MainActor @Observable
public final class MobileVault {
    public private(set) var vault: Vault?
    public private(set) var index: VaultIndex? {
        didSet { generation += 1 }
    }
    /// Bumped whenever `index` changes (views can tell without comparing).
    public private(set) var generation = 0
    public private(set) var error: String?
    /// Something a file operation couldn't do, for an alert.
    public struct Notice: Equatable {
        public var title: String
        public var message: String
    }
    public var notice: Notice?
    public private(set) var opening = false
    private var access: VaultAccess?
    private var monitor: (any VaultMonitor)?
    /// A vault opened (its root) or closed (nil): plugins follow.
    @ObservationIgnored public var onOpen: ((URL?) -> Void)?
    /// The vault was looked at again (files may have changed).
    @ObservationIgnored public var onRescan: (() -> Void)?

    static let locationKey = "vaultLocation"

    public init() {}

    /// The vault opened last time, if any.
    public func reopen() async {
        guard vault == nil, !opening,
              let data = UserDefaults.standard.data(forKey: Self.locationKey),
              let location = try? JSONDecoder().decode(VaultLocation.self, from: data) else { return }
        await open(location)
    }

    /// Open the vault at `location` and remember it.
    public func open(_ location: VaultLocation) async {
        opening = true
        defer { opening = false }
        do {
            let opened = try await Task.detached(priority: .userInitiated) { () throws -> (VaultAccess, Vault, VaultIndex) in
                let access = try location.open()
                let (vault, index) = try Vault.open(access.folder)
                return (access, vault, index)
            }.value
            access = opened.0
            vault = opened.1
            index = opened.2
            error = nil
            if let data = try? JSONEncoder().encode(opened.0.location) {
                UserDefaults.standard.set(data, forKey: Self.locationKey)
            }
            monitor = VaultMonitors.start(root: opened.1.root) { [weak self] signals in
                if signals.contains(where: { $0 != .changed(structure: false) }) { Task { await self?.rescan() } }
            }
            onOpen?(opened.1.root)
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// A folder picked in Files.
    public func open(folder url: URL) async {
        do {
            await open(try VaultLocation.remember(url))
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// A small vault of examples in the app's own folder (On My iPhone ▸
    /// Konijn), made the first time.
    public func openSample() async {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let root = documents.appending(path: "Sample", directoryHint: .isDirectory)
        if !FileManager.default.fileExists(atPath: root.path(percentEncoded: false)) {
            try? FileManager.default.createDirectory(at: root.appending(path: "Projects"), withIntermediateDirectories: true)
            for (name, text) in SampleVault.notes {
                try? Data(text.utf8).write(to: root.appending(path: name))
            }
        }
        await open(.path(root.path(percentEncoded: false)))
    }

    /// Rename a note (`name` without the extension), rewriting `[[links]]`
    /// to it; the new URL, or nil with `error` set.
    public func rename(_ url: URL, to name: String) -> URL? {
        guard let vault, let index else { return nil }
        let isFile = !url.hasDirectoryPath && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
        let oldStem = url.deletingPathExtension().lastPathComponent
        do {
            let target = try vault.rename(url, to: name)
            let newStem = target.deletingPathExtension().lastPathComponent
            if isFile, newStem != oldStem { _ = vault.updateLinks(index, from: oldStem, to: newStem) }
            Task { await rescan() }
            return target
        } catch Vault.RenameError.exists {
            notice = Notice(title: "Couldn’t Rename", message: "“\(name)” is already in this folder.")
        } catch Vault.RenameError.emptyName {
        } catch {
            notice = Notice(title: "Couldn’t Rename", message: error.localizedDescription)
        }
        return nil
    }

    /// A new empty note in `dir`, "Untitled" (numbered when taken).
    public func createNote(in dir: URL) -> URL? {
        guard let vault else { return nil }
        do {
            let url = try vault.createNote(in: dir, base: "Untitled")
            Task { await rescan() }
            return url
        } catch {
            notice = Notice(title: "Couldn’t Make a Note", message: error.localizedDescription)
            return nil
        }
    }

    /// A new folder in `dir`, "Untitled folder" (numbered when taken).
    public func createFolder(in dir: URL) -> URL? {
        guard let vault else { return nil }
        do {
            let url = try vault.createFolder(in: dir)
            Task { await rescan() }
            return url
        } catch {
            notice = Notice(title: "Couldn’t Make a Folder", message: error.localizedDescription)
            return nil
        }
    }

    /// Move a note or folder to the Trash (Recently Deleted in Files).
    public func trash(_ url: URL) -> Bool {
        guard let vault else { return false }
        do {
            try vault.trash(url)
            Task { await rescan() }
            return true
        } catch {
            notice = Notice(title: "Couldn’t Move to the Trash", message: error.localizedDescription)
            return false
        }
    }

    /// Forget the vault (back to the picker).
    public func close() {
        monitor = nil
        vault = nil
        index = nil
        access = nil
        UserDefaults.standard.removeObject(forKey: Self.locationKey)
        onOpen?(nil)
    }

    /// Look at the folder again (a change on disk, the app returning to the
    /// foreground).
    public func rescan() async {
        guard let root = vault?.root else { return }
        if let (tree, index) = try? await Task.detached(priority: .utility, operation: { try Vault.scan(root) }).value {
            vault?.tree = tree
            self.index = index
            onRescan?()
        }
    }
}

enum SampleVault {
    static let notes: [(String, String)] = [
        ("Welcome.md", """
        # Welcome to Konijn

        Notes are plain **Markdown** files in a folder: this one is in *On My iPhone ▸ Konijn ▸ Sample*.

        ## Tasks

        - [ ] Try the editor 📅 2026-11-20
        - [x] Open the sample vault

        ## A table

        | Day | Plan |
        | --- | --- |
        | Mon | Write |
        | Tue | Read |

        See [[Projects/Garden]] and `inline code`.
        """),
        ("Projects/Garden.md", """
        # Garden

        > [!NOTE]
        > A callout, as in Obsidian.

        1. Dig
        2. Plant
        3. Water
        """),
    ]
}
#endif
