#if os(iOS)
// Which vault the iOS app opens, and its folder's access: the vaults opened
// before, the ones in iCloud Drive ▸ Konijn, new ones there or On My
// iPhone, and folders from Files, checked before they become vaults.
//
// The core opens the vault (`Input.openVault`), but only the app can reach
// its folder: a folder picked in Files is a security-scoped bookmark, so
// the app resolves it and starts accessing it first (`VaultLocation.open`
// → `VaultAccess`), keeps that access while the vault is open (and the one
// before, whose notes may still be saving, until the next switch), and
// only then tells the core the folder's path. The core doesn't reopen the
// settings' vault by itself on iOS (`StartOptions.restoreVault`): this
// does, from the location it remembered.
//
// Some notes are only in the cloud: `.Name.md.icloud` placeholders, or
// files with no data yet. The app asks for them when a vault opens and when
// the app returns (`CloudFiles.downloadMissing`), keeps looking, less often
// each time, until all have arrived, and has the core look again as they
// come; the notes list shows how many are still on their way.

public import Foundation
public import Observation
public import KonijnCore

@MainActor @Observable
public final class MobileVault {
    @ObservationIgnored weak var store: MobileStore?
    public private(set) var error: String?
    public private(set) var opening = false
    /// The picker shows (no vault yet, or Open Another Vault…).
    public internal(set) var choosing = true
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
    @ObservationIgnored private var downloads: Task<Void, Never>?
    /// The open vault's folder access, and the one before.
    @ObservationIgnored private var access: VaultAccess?
    @ObservationIgnored private var previous: VaultAccess?
    /// Where the open vault is (its folder, for Settings).
    public private(set) var folder: URL?

    static let locationKey = "vaultLocation"
    static let recentsKey = "recentVaults"
    /// How long the core may take to open a vault (its first scan).
    static let openTimeout: Duration = .seconds(20)

    public init() {
        recents = UserDefaults.standard.data(forKey: Self.recentsKey)
            .flatMap { try? JSONDecoder().decode(RecentVaults.self, from: $0) } ?? RecentVaults()
    }

    /// The vault opened last time, if any.
    public func reopen() async {
        guard !opening,
              let data = UserDefaults.standard.data(forKey: Self.locationKey),
              var location = try? JSONDecoder().decode(VaultLocation.self, from: data) else { return }
        // Remembered by path by an older build: by name from now on.
        if case .path(let path) = location, let name = VaultFolders.localName(ofPath: path) { location = .local(name) }
        await open(location, recent: location != Self.sample)
    }

    /// The sample vault (never among the recent ones: the picker offers it).
    static let sample = VaultLocation.local("Sample")

    /// The folder's path as the core gets it (no trailing slash).
    static func path(of url: URL) -> String {
        var p = url.standardizedFileURL.path(percentEncoded: false)
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// Open the vault at `location` and remember it (for the next launch,
    /// and among the recent ones if `recent`): its folder's access first,
    /// then the core opens it (its first scan).
    public func open(_ location: VaultLocation, recent: Bool = true, note: String? = nil) async {
        guard let store else { return }
        opening = true
        defer { opening = false }
        error = nil
        let access: VaultAccess
        do {
            access = try await Task.detached(priority: .userInitiated) { try location.open() }.value
        } catch {
            self.error = error.localizedDescription
            return
        }
        let root = Self.path(of: access.folder)
        let switching = Self.path(of: self.access?.folder ?? URL(filePath: "/")) != root
        // The vault before keeps its access: its notes may still be saving.
        let before = (access: self.access, previous: previous)
        if switching {
            previous = self.access
            self.access = access
        }
        store.flush()
        store.send(.openVault(path: root, note: note))
        guard await store.waitForVault(root, timeout: Self.openTimeout) else {
            if switching { (self.access, previous) = before }
            error = "Konijn couldn’t open “\(access.folder.lastPathComponent)”: the folder can’t be read now."
            return
        }
        folder = access.folder
        if let data = try? JSONEncoder().encode(access.location) {
            UserDefaults.standard.set(data, forKey: Self.locationKey)
        }
        if recent {
            recents.opened(RecentVault(location: access.location, name: access.folder.lastPathComponent, path: root))
        }
        choosing = false
        fetchMissing(restart: true)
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
        if let folder, Self.path(of: folder) != recent.path, !choosing { recents.remove(recent.id) }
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
            return choosing ? error : nil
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
    /// only in the cloud, and have the core look again as they arrive,
    /// until all have. Again when the app comes back to the foreground
    /// (`restart`: for another vault).
    public func fetchMissing(restart: Bool = false) {
        if restart {
            downloads?.cancel()
            downloads = nil
            downloading = 0
        }
        guard let root = folder, downloads == nil || downloading == 0 else { return }
        downloads = Task { [weak self] in
            var wait = 1.0
            while !Task.isCancelled {
                let missing = await Task.detached(priority: .utility) { CloudFiles.downloadMissing(in: root) }.value
                guard let self, !Task.isCancelled, self.folder == root else { return }
                let arrived = missing < self.downloading
                self.downloading = missing
                if arrived { self.store?.send(.activated) }
                if missing == 0 { return }
                try? await Task.sleep(for: .seconds(wait))
                wait = min(wait * 1.5, 10)
            }
        }
    }

    /// Back to the open vault from the picker.
    public func stopChoosing() {
        guard store?.snapshot.vault != nil else { return }
        error = nil
        choosing = false
    }

    /// Open Another Vault…: the picker (the open vault stays open until
    /// another is chosen, and among the recent ones).
    public func choose() {
        error = nil
        choosing = true
        Task { await lookInICloud() }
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
