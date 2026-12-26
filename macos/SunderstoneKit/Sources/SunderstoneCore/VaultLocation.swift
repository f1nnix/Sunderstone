// Where a vault is, as the app remembers it between launches.
//
// macOS opens any folder by its path. iOS can't: a folder outside the app
// comes from the Files picker (iCloud Drive, On My iPhone, a File Provider
// such as OpenCloud) and is remembered as a bookmark, which survives renames
// and relaunches and carries the permission to open it. The vaults the app
// makes itself, in its own folder (On My iPhone ▸ Sunderstone) or its iCloud
// container (iCloud Drive ▸ Sunderstone, a plain folder on a Mac too), are
// remembered by name: those folders' paths change between installs.

public import Foundation

public enum VaultLocation: Codable, Hashable, Sendable {
    /// A folder by path (macOS).
    case path(String)
    /// A folder picked in Files: its bookmark.
    case bookmark(Data)
    /// A vault (its folder's name) in the app's own folder, On My iPhone ▸
    /// Sunderstone.
    case local(String)
    /// A vault (its folder's name) in the app's iCloud container, iCloud
    /// Drive ▸ Sunderstone.
    case iCloud(String)

    /// How to remember the folder at `url`: its path on macOS, a bookmark
    /// elsewhere (`url` comes from the Files picker, with access granted).
    public static func remember(_ url: URL) throws -> VaultLocation {
        #if os(macOS)
        .path(url.standardizedFileURL.path(percentEncoded: false))
        #else
        try bookmark(url)
        #endif
    }

    /// A bookmark of the folder at `url`.
    public static func bookmark(_ url: URL) throws -> VaultLocation {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return .bookmark(try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil))
    }

    /// Open the vault: its folder, accessible for as long as the result
    /// lives. Blocks (bookmark resolution, iCloud): call it off the main
    /// thread.
    public func open() throws -> VaultAccess {
        switch self {
        case .path(let path):
            return try VaultAccess(folder: URL(filePath: path, directoryHint: .isDirectory), location: self, scoped: false)
        case .bookmark(let data):
            var stale = false
            let url: URL
            do {
                url = try URL(resolvingBookmarkData: data, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
            } catch {
                throw VaultLocationError.bookmarkUnresolved(error.localizedDescription)
            }
            let scoped = url.startAccessingSecurityScopedResource()
            // A stale bookmark still resolved: remember the folder afresh.
            let location = stale ? ((try? VaultLocation.bookmark(url)) ?? self) : self
            do {
                return try VaultAccess(folder: url, location: location, scoped: scoped)
            } catch {
                if scoped { url.stopAccessingSecurityScopedResource() }
                throw error
            }
        case .local(let name):
            return try VaultAccess(folder: VaultFolders.local.appending(path: name, directoryHint: .isDirectory), location: self, scoped: false)
        case .iCloud(let name):
            guard let documents = VaultFolders.iCloud() else { throw VaultLocationError.iCloudUnavailable }
            return try VaultAccess(folder: documents.appending(path: name, directoryHint: .isDirectory), location: self, scoped: false)
        }
    }
}

public enum VaultLocationError: Error, Equatable, Sendable, LocalizedError {
    /// iCloud is off, or the user isn't signed in.
    case iCloudUnavailable
    /// The remembered folder is gone, or its provider can't be reached.
    case bookmarkUnresolved(String)
    /// The location isn't a folder (any more).
    case notAFolder(String)

    public var errorDescription: String? {
        switch self {
        case .iCloudUnavailable: "iCloud Drive isn’t available. Turn it on in Settings ▸ your name ▸ iCloud."
        case .bookmarkUnresolved(let why): "The vault’s folder can’t be found (\(why))."
        case .notAFolder(let path): "\(path) isn’t a folder."
        }
    }
}

/// An opened vault: its folder, accessible until this is released.
public final class VaultAccess: @unchecked Sendable {
    public let folder: URL
    /// The location to remember from now on (a stale bookmark is renewed).
    public let location: VaultLocation
    private let scoped: Bool

    init(folder: URL, location: VaultLocation, scoped: Bool) throws {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false), isDirectory: &isDir), isDir.boolValue else {
            var path = folder.path(percentEncoded: false)
            while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
            throw VaultLocationError.notAFolder(path)
        }
        self.folder = folder
        self.location = location
        self.scoped = scoped
    }

    deinit {
        if scoped { folder.stopAccessingSecurityScopedResource() }
    }
}
