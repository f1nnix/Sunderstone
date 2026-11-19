#if os(iOS)
// The iOS app's vault: which one, opened, scanned, kept up to date. And the
// picker's side of it: the vaults opened before, the ones in iCloud Drive ▸
// Konijn, new ones there or On My iPhone, and folders from Files, checked
// before they become vaults.

public import Foundation
public import Observation
public import KonijnCore
import KonijnPlugins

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
    /// The vaults opened on this device, newest first.
    public private(set) var recents: RecentVaults {
        didSet { if let data = try? JSONEncoder().encode(recents) { UserDefaults.standard.set(data, forKey: Self.recentsKey) } }
    }
    /// iCloud Drive ▸ Konijn: nil until looked at.
    public struct ICloud: Equatable, Sendable {
        public var available: Bool
        public var vaults: [String]
    }
    public private(set) var iCloud: ICloud?
    /// The folder from Files being checked (its name).
    public private(set) var checking: String?
    /// A folder from Files that didn't pass the check, for the user to
    /// open anyway or not.
    public struct Checked: Identifiable {
        public let id = UUID()
        public let url: URL
        public let problem: FolderCheck.Problem
        public var name: String { url.lastPathComponent }
    }
    public var checked: Checked?
    /// Notes still on their way from iCloud (or a provider) to this device.
    public private(set) var downloading = 0
    private var downloads: Task<Void, Never>?
    private var access: VaultAccess?
    private var monitor: (any VaultMonitor)?
    /// A vault opened (its root) or closed (nil): plugins follow.
    @ObservationIgnored public var onOpen: ((URL?) -> Void)?
    /// The vault was looked at again (files may have changed).
    @ObservationIgnored public var onRescan: (() -> Void)?

    static let locationKey = "vaultLocation"
    static let recentsKey = "recentVaults"

    public init() {
        recents = UserDefaults.standard.data(forKey: Self.recentsKey)
            .flatMap { try? JSONDecoder().decode(RecentVaults.self, from: $0) } ?? RecentVaults()
    }

    /// The vault opened last time, if any.
    public func reopen() async {
        guard vault == nil, !opening,
              let data = UserDefaults.standard.data(forKey: Self.locationKey),
              var location = try? JSONDecoder().decode(VaultLocation.self, from: data) else { return }
        // Remembered by path by an older build: by name from now on.
        if case .path(let path) = location, let name = VaultFolders.localName(ofPath: path) { location = .local(name) }
        await open(location, recent: location != Self.sample)
    }

    /// The sample vault (never among the recent ones: the picker offers it).
    static let sample = VaultLocation.local("Sample")

    /// Open the vault at `location` and remember it (for the next launch,
    /// and among the recent ones if `recent`).
    public func open(_ location: VaultLocation, recent: Bool = true) async {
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
            if recent {
                recents.opened(RecentVault(location: opened.0.location, name: opened.1.name, path: opened.1.root.path(percentEncoded: false)))
            }
            monitor = VaultMonitors.start(root: opened.1.root) { [weak self] signals in
                if signals.contains(where: { $0 != .changed(structure: false) }) { Task { await self?.rescan() } }
            }
            onOpen?(opened.1.root)
            fetchMissing(restart: true)
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// A folder picked in Files: checked, then opened (or held in `checked`
    /// for the user's word when the check finds a problem).
    public func pick(_ url: URL) async {
        error = nil
        checking = url.lastPathComponent
        let problem = await Task.detached(priority: .userInitiated) { () -> FolderCheck.Problem? in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return FolderCheck.run(url)
        }.value
        checking = nil
        if let problem {
            checked = Checked(url: url, problem: problem)
        } else {
            await open(folder: url)
        }
    }

    /// A folder from Files, as it is.
    public func open(folder url: URL) async {
        do {
            await open(try VaultLocation.remember(url))
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// A vault opened before (the list keeps it if it can't be opened now:
    /// the error says why).
    public func open(_ recent: RecentVault) async {
        error = nil
        await open(recent.location)
        // Found elsewhere (a renewed bookmark, the app's folder moved by an
        // install): the new entry stands for it.
        if let root = vault?.root.path(percentEncoded: false), root != recent.path { recents.remove(recent.id) }
    }

    /// Off the recent list.
    public func forget(_ recent: RecentVault) {
        recents.remove(recent.id)
    }

    /// Look in iCloud Drive ▸ Konijn (iCloud may have been turned on or off,
    /// another device may have made a vault).
    public func lookInICloud() async {
        iCloud = await Task.detached(priority: .userInitiated) { () -> ICloud in
            guard let documents = VaultFolders.iCloud() else { return ICloud(available: false, vaults: []) }
            return ICloud(available: true, vaults: VaultFolders.vaults(in: documents))
        }.value
    }

    /// A new, empty vault named `name`, in iCloud Drive ▸ Konijn or On My
    /// iPhone ▸ Konijn, opened: nil, or why it can't be made.
    public func create(_ name: String, inICloud: Bool) async -> String? {
        let made = await Task.detached(priority: .userInitiated) { () -> Result<String, any Error> in
            Result {
                guard let parent = inICloud ? VaultFolders.iCloud() : VaultFolders.local else { throw VaultLocationError.iCloudUnavailable }
                return try VaultFolders.create(name, in: parent)
            }
        }.value
        switch made {
        case .success(let folder):
            await open(inICloud ? .iCloud(folder) : .local(folder))
            if inICloud { await lookInICloud() }
            return vault == nil ? error : nil
        case .failure(let failure):
            return failure.localizedDescription
        }
    }

    /// A small vault of examples in the app's own folder (On My iPhone ▸
    /// Konijn), made the first time. Not one of the recent vaults: the
    /// picker always offers it.
    public func openSample() async {
        let root = VaultFolders.local.appending(path: "Sample", directoryHint: .isDirectory)
        if !FileManager.default.fileExists(atPath: root.path(percentEncoded: false)) {
            try? FileManager.default.createDirectory(at: root.appending(path: "Projects"), withIntermediateDirectories: true)
            for (name, text) in SampleVault.notes {
                try? Data(text.utf8).write(to: root.appending(path: name))
            }
        }
        await open(Self.sample, recent: false)
    }

    /// Ask iCloud (or the folder's provider) for the vault's notes that are
    /// only in the cloud, and look again as they arrive, until all have.
    /// Again when the app comes back to the foreground (`restart`: for
    /// another vault).
    public func fetchMissing(restart: Bool = false) {
        if restart {
            downloads?.cancel()
            downloads = nil
            downloading = 0
        }
        guard let root = vault?.root, downloads == nil || downloading == 0 else { return }
        downloads = Task { [weak self] in
            var wait = 1.0
            while !Task.isCancelled {
                let missing = await Task.detached(priority: .utility) { CloudFiles.downloadMissing(in: root) }.value
                guard let self, !Task.isCancelled, self.vault?.root == root else { return }
                let arrived = missing < self.downloading
                self.downloading = missing
                if arrived { await self.rescan() }
                if missing == 0 { return }
                try? await Task.sleep(for: .seconds(wait))
                wait = min(wait * 1.5, 10)
            }
        }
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
        do {
            try moveToTrash(url)
            return true
        } catch {
            notice = Notice(title: "Couldn’t Move to the Trash", message: error.localizedDescription)
            return false
        }
    }

    /// `trash`, failing with the error instead of telling the user.
    func moveToTrash(_ url: URL) throws {
        guard let vault else { throw PluginAppError("no vault is open") }
        try vault.trash(url)
        Task { await rescan() }
    }

    /// Forget the vault (back to the picker; it stays among the recent ones).
    public func close() {
        downloads?.cancel()
        downloads = nil
        downloading = 0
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
